import type { AgentStreamEvent, ConversationHistoryMessage } from '../types';
import { OpenCodeEventAdapter } from './OpenCodeEventAdapter';
import type { OpenCodeClient, OpenCodeServiceLike } from './OpenCodeService';

export type PermissionResponse = 'once' | 'always' | 'reject';

export interface OpenCodeRunOptions {
    prompt: string;
    model?: string;
    agent?: string;
    phase?: 'normal' | 'plan' | 'execute';
    confirmedPlan?: string;
    priorPlan?: string;
}

export interface OpenCodeRuntimeOptions {
    service: OpenCodeServiceLike;
    repoRoot: string;
    initialSessionId?: string | null;
    onSessionChanged?: (sessionId: string | null) => void;
    timeoutMs?: number;
}

type EventEmitter = (event: AgentStreamEvent) => void;

export class OpenCodeRuntime {
    private readonly service: OpenCodeServiceLike;
    private readonly repoRoot: string;
    private readonly onSessionChanged?: (sessionId: string | null) => void;
    private readonly timeoutMs: number;
    private readonly adapter = new OpenCodeEventAdapter();
    private sessionId: string | null;
    private sessionValidated = false;
    private running = false;
    private starting?: Promise<string>;
    private startCancelled = false;
    private activeRunId = 0;
    private streamAbort: AbortController | null = null;
    private runTimeout: NodeJS.Timeout | null = null;
    private finishRun: (() => void) | null = null;
    private currentEmit: EventEmitter | null = null;
    private pendingPermissions = new Set<string>();

    constructor(options: OpenCodeRuntimeOptions) {
        this.service = options.service;
        this.repoRoot = options.repoRoot;
        this.sessionId = options.initialSessionId || null;
        this.onSessionChanged = options.onSessionChanged;
        this.timeoutMs = options.timeoutMs ?? 45 * 60 * 1000;
    }

    async ready(): Promise<void> {
        const client = await this.service.getClient();
        await this.ensureSession(client);
    }

    isRunning(): boolean {
        return this.running;
    }

    getSessionId(): string | null {
        return this.sessionId;
    }

    async run(options: OpenCodeRunOptions, emit: EventEmitter): Promise<void> {
        if (this.running) {
            throw new Error('OpenCode session is already running');
        }

        const runId = ++this.activeRunId;
        this.running = true;
        this.startCancelled = false;
        this.currentEmit = emit;
        this.pendingPermissions.clear();
        this.adapter.reset();
        this.streamAbort = new AbortController();

        const completion = new Promise<void>((resolve) => {
            this.finishRun = resolve;
        });

        try {
            this.starting = this.service.getClient().then(client => this.ensureSession(client));
            const sessionId = await this.starting;
            this.starting = undefined;
            if (this.startCancelled || runId !== this.activeRunId) {
                emit({ type: 'done', reason: 'aborted' });
                this.complete(runId);
                return completion;
            }
            const client = await this.service.getClient();
            const subscription = await client.event.subscribe({
                query: { directory: this.repoRoot },
                signal: this.streamAbort.signal,
            });
            void this.consumeEvents(subscription.stream, sessionId, runId, emit);

            const phase = options.phase || 'normal';
            const body: Record<string, unknown> = {
                parts: [{ type: 'text', text: options.prompt }],
                system: this.systemPrompt(phase, options.confirmedPlan, options.priorPlan),
            };
            const model = this.parseModel(options.model);
            if (model) body.model = model;
            if (phase === 'plan') {
                body.agent = 'plan';
                body.tools = {
                    '*': false,
                    read: true,
                    glob: true,
                    grep: true,
                };
            } else if (phase === 'execute') {
                body.agent = options.agent || 'build';
                body.tools = { '*': true };
            } else if (options.agent) {
                body.agent = options.agent;
            }

            if (this.startCancelled || runId !== this.activeRunId) {
                this.complete(runId);
                return completion;
            }
            await this.request(client.session.promptAsync({
                path: { id: sessionId },
                query: { directory: this.repoRoot },
                body,
            }));
            if (runId === this.activeRunId && this.running) {
                this.runTimeout = setTimeout(() => {
                    void this.handleTimeout(client, sessionId, runId);
                }, this.timeoutMs);
            }
        } catch (error) {
            if (runId === this.activeRunId && this.running) {
                emit({ type: 'error', message: this.errorMessage(error) });
                emit({ type: 'done', reason: 'error' });
                this.complete(runId);
            }
        }

        return completion;
    }

    private systemPrompt(
        phase: 'normal' | 'plan' | 'execute',
        confirmedPlan?: string,
        priorPlan?: string,
    ): string {
        const language = 'Always respond in Simplified Chinese (简体中文). 当前会话的工作目录绑定了选定的 Skill 版本。始终在此目录调用 scripts/ 和 procedures/。inputs/ 指向用户原工作区，保留其配置和自定义输入；测试产物写入当前版本的 tmp/ 或 ret/。';
        if (phase === 'plan') {
            const instructions = [
                language,
                '当前是硬件测试的方案阶段。只输出可供用户确认的执行方案，不得开始执行。',
                '只能读取工作区中的文件和配置；不得预约或释放板卡、烧录固件、上下电、重启、运行测试、修改文件或访问网络。',
                '读取资料时只使用 read、glob、grep；不要请求 bash、编辑、网络或任何 MCP 工具。',
                '如果某项资料无法读取，必须把它列为待确认假设并继续输出完整方案，不得因工具不可用而放弃方案。',
                '方案应明确板卡、固件、测试范围、affinity、轮次、串并行方式、指标、产物和资源生命周期。',
                '如果用户在修改上一版方案，输出更新后的完整方案。本轮必须在等待确认处停止。',
            ];
            if (priorPlan?.trim()) {
                instructions.push(`\n<prior-plan>\n${priorPlan.trim()}\n</prior-plan>`);
            }
            return instructions.join('\n');
        }
        if (phase === 'execute') {
            const instructions = [
                language,
                '用户已通过插件的方案确认门禁，明确批准最近一版硬件测试方案。',
                '只执行已确认方案中的动作；不得自行扩大板卡、固件、测试范围、轮次或其他外部副作用。',
                '持续报告具体执行进度，并在结束、失败或停止时可靠释放已申请资源。',
            ];
            if (confirmedPlan?.trim()) {
                instructions.push(`\n<confirmed-plan>\n${confirmedPlan.trim()}\n</confirmed-plan>`);
            }
            return instructions.join('\n');
        }
        return language;
    }

    async abort(): Promise<boolean> {
        this.startCancelled = true;
        if (this.starting) {
            try { await this.starting; } catch { return !this.running; }
            if (!this.running) return true;
        }
        if (!this.running || !this.sessionId) {
            return false;
        }
        const runId = this.activeRunId;
        try {
            const client = await this.service.getClient();
            const result = await this.request<boolean>(client.session.abort({
                path: { id: this.sessionId },
                query: { directory: this.repoRoot },
            }));
            if (!result) return false;
            this.currentEmit?.({ type: 'done', reason: 'aborted' });
            this.complete(runId);
            return true;
        } catch (error) {
            this.currentEmit?.({ type: 'error', message: this.errorMessage(error) });
            return false;
        }
    }

    async replyPermission(permissionId: string, response: PermissionResponse): Promise<boolean> {
        if (!this.sessionId || !this.pendingPermissions.has(permissionId)) {
            return false;
        }
        const client = await this.service.getClient();
        const result = await this.request<boolean>(client.postSessionIdPermissionsPermissionId({
            path: { id: this.sessionId, permissionID: permissionId },
            query: { directory: this.repoRoot },
            body: { response },
        }));
        if (result) {
            this.pendingPermissions.delete(permissionId);
        }
        return result;
    }

    async getHistory(): Promise<ConversationHistoryMessage[]> {
        if (!this.sessionId) return [];
        try {
            const client = await this.service.getClient();
            await this.validateSession(client);
            if (!this.sessionId) return [];
            const messages = await this.request<Array<{
                info: { id: string; role: string };
                parts: Array<{ type: string; text?: string }>;
            }>>(client.session.messages({
                path: { id: this.sessionId },
                query: { directory: this.repoRoot },
            }));
            return messages
                .filter((message) => message.info.role === 'user' || message.info.role === 'assistant')
                .map((message) => ({
                    id: message.info.id,
                    role: message.info.role as 'user' | 'assistant',
                    content: message.parts
                        .filter((part) => part.type === 'text' && typeof part.text === 'string')
                        .map((part) => part.text || '')
                        .join(''),
                }))
                .filter((message) => message.content.length > 0);
        } catch {
            this.updateSession(null);
            return [];
        }
    }

    clearSession(): void {
        this.complete(this.activeRunId);
        this.activeRunId++;
        this.updateSession(null);
        this.sessionValidated = false;
        this.adapter.reset();
    }

    dispose(): void {
        this.activeRunId++;
        this.streamAbort?.abort();
        if (this.runTimeout) clearTimeout(this.runTimeout);
        this.runTimeout = null;
        this.running = false;
        this.finishRun?.();
        this.finishRun = null;
        this.service.dispose();
    }

    private async ensureSession(client: OpenCodeClient): Promise<string> {
        await this.validateSession(client);
        if (this.sessionId) {
            return this.sessionId;
        }
        const session = await this.request<{ id: string }>(client.session.create({
            query: { directory: this.repoRoot },
            body: { title: 'Firmware Test Agent' },
        }));
        this.updateSession(session.id);
        this.sessionValidated = true;
        return session.id;
    }

    private async validateSession(client: OpenCodeClient): Promise<void> {
        if (!this.sessionId || this.sessionValidated) return;
        try {
            await this.request(client.session.get({
                path: { id: this.sessionId },
                query: { directory: this.repoRoot },
            }));
            this.sessionValidated = true;
        } catch {
            this.updateSession(null);
            this.sessionValidated = false;
        }
    }

    private async consumeEvents(
        stream: AsyncIterable<unknown>,
        sessionId: string,
        runId: number,
        emit: EventEmitter,
    ): Promise<void> {
        try {
            for await (const rawEvent of stream) {
                if (runId !== this.activeRunId) return;
                const events = this.adapter.handle(rawEvent as Parameters<OpenCodeEventAdapter['handle']>[0], sessionId);
                for (const event of events) {
                    if (event.type === 'permission_request') {
                        this.pendingPermissions.add(event.id);
                    }
                    emit(event);
                    if (event.type === 'done') {
                        this.complete(runId);
                        return;
                    }
                }
            }
            if (runId === this.activeRunId && this.running && !this.streamAbort?.signal.aborted) {
                emit({ type: 'error', message: 'OpenCode event stream closed unexpectedly' });
                emit({ type: 'done', reason: 'error' });
                this.complete(runId);
            }
        } catch (error) {
            if (runId === this.activeRunId && !this.streamAbort?.signal.aborted) {
                emit({ type: 'error', message: this.errorMessage(error) });
                emit({ type: 'done', reason: 'error' });
                this.complete(runId);
            }
        }
    }

    private async handleTimeout(client: OpenCodeClient, sessionId: string, runId: number): Promise<void> {
        if (runId !== this.activeRunId || !this.running) return;
        try {
            await this.request(client.session.abort({
                path: { id: sessionId },
                query: { directory: this.repoRoot },
            }));
        } catch {
            // The timeout error below remains the user-facing failure.
        }
        this.currentEmit?.({ type: 'error', message: 'OpenCode request timed out' });
        this.currentEmit?.({ type: 'done', reason: 'error' });
        this.complete(runId);
    }

    private complete(runId: number): void {
        if (runId !== this.activeRunId) return;
        if (this.runTimeout) clearTimeout(this.runTimeout);
        this.runTimeout = null;
        this.streamAbort?.abort();
        this.streamAbort = null;
        this.running = false;
        this.currentEmit = null;
        this.pendingPermissions.clear();
        const resolve = this.finishRun;
        this.finishRun = null;
        resolve?.();
    }

    private updateSession(sessionId: string | null): void {
        if (this.sessionId === sessionId) return;
        this.sessionId = sessionId;
        this.onSessionChanged?.(sessionId);
    }

    private parseModel(value: string | undefined): { providerID: string; modelID: string } | undefined {
        if (!value) return undefined;
        const separator = value.indexOf('/');
        if (separator <= 0 || separator === value.length - 1) {
            throw new Error('OpenCode model must use provider/model format');
        }
        return {
            providerID: value.slice(0, separator),
            modelID: value.slice(separator + 1),
        };
    }

    private async request<T>(promise: Promise<unknown>): Promise<T> {
        const response = await promise as { data?: T; error?: unknown };
        if (response?.error) {
            throw new Error(this.errorMessage(response.error));
        }
        if (response && Object.prototype.hasOwnProperty.call(response, 'data')) {
            return response.data as T;
        }
        return response as T;
    }

    private errorMessage(error: unknown): string {
        if (error instanceof Error) return error.message;
        if (error && typeof error === 'object') {
            const record = error as Record<string, unknown>;
            const data = record.data as Record<string, unknown> | undefined;
            return String(data?.message || record.message || record.name || 'OpenCode request failed');
        }
        return String(error || 'OpenCode request failed');
    }
}
