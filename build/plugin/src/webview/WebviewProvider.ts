import * as vscode from 'vscode';
import * as path from 'path';
import * as fs from 'fs';
import type {
    WebviewInboundMessage,
    WebviewOutboundMessage,
    AgentStreamEvent,
    WebviewSettings,
    PromptPresetGroup,
    HardwareWorkflowState,
} from '../types';
import { ConfigManager } from '../config/ConfigManager';
import { McpCleanupClient, TrackedResource } from '../mcp/McpCleanupClient';
import { buildOpenCodeConfig } from '../opencode/OpenCodeConfigAdapter';
import { OpenCodeService } from '../opencode/OpenCodeService';
import { OpenCodeRuntime } from '../opencode/OpenCodeRuntime';

const SESSION_STATE_KEY = 'firmwareTestAgent.opencode.sessionId';
const WORKFLOW_STATE_KEY = 'firmwareTestAgent.opencode.hardwareWorkflowState';
const WORKFLOW_PLAN_KEY = 'firmwareTestAgent.opencode.confirmedPlan';
const ACTIVE_RESOURCES_KEY = 'firmwareTestAgent.opencode.activeResources';

type RunPhase = 'normal' | 'plan' | 'execute';

interface FileEntry {
    name: string;
    path: string;
    category: string;
}

export class WebviewProvider implements vscode.WebviewViewProvider, vscode.Disposable {
    private view?: vscode.WebviewView;
    private extensionUri: vscode.Uri;
    private configManager: ConfigManager;
    private runtime: OpenCodeRuntime;
    private workspaceState?: vscode.Memento;
    private configWarnings: string[];
    private toolNames = new Map<string, string>();
    private activeResources = new Map<string, TrackedResource>();
    private cleanupInFlight = false;
    private mcpCleanup = new McpCleanupClient();
    private currentRequestCancelled = false;
    private runSequence = 0;
    private activeRunId = 0;
    private workflowState: HardwareWorkflowState = 'idle';
    private pendingPlanText = '';
    private blockedPlanningToolIds = new Set<string>();
    private currentRunHadFailure = false;

    constructor(
        extensionUri: vscode.Uri,
        configManager: ConfigManager,
        workspaceState?: vscode.Memento,
    ) {
        this.extensionUri = extensionUri;
        this.configManager = configManager;
        this.workspaceState = workspaceState;
        this.restoreTrackedResources(workspaceState?.get<TrackedResource[]>(ACTIVE_RESOURCES_KEY));
        this.pendingPlanText = workspaceState?.get<string>(WORKFLOW_PLAN_KEY) || '';
        if (
            workspaceState?.get<HardwareWorkflowState>(WORKFLOW_STATE_KEY) === 'awaiting_confirmation' &&
            this.pendingPlanText.trim()
        ) {
            this.workflowState = 'awaiting_confirmation';
        }
        const repoRoot = configManager.getRepoRoot();
        const openCodeConfig = buildOpenCodeConfig(repoRoot, configManager.getOpenCodePermissionProfile());
        this.configWarnings = openCodeConfig.warnings;
        const service = new OpenCodeService({
            mode: configManager.getOpenCodeServerMode(),
            cliPath: configManager.getOpenCodeCliPath(),
            serverUrl: configManager.getOpenCodeServerUrl(),
            startupTimeoutMs: configManager.getOpenCodeStartupTimeout(),
            config: openCodeConfig.config,
        });
        this.runtime = new OpenCodeRuntime({
            service,
            repoRoot,
            initialSessionId: workspaceState?.get<string>(SESSION_STATE_KEY),
            timeoutMs: configManager.getOpenCodeRequestTimeout(),
            onSessionChanged: (sessionId) => {
                void this.workspaceState?.update(SESSION_STATE_KEY, sessionId);
            },
        });
    }

    dispose(): void {
        this.runtime.dispose();
    }

    resolveWebviewView(
        webviewView: vscode.WebviewView,
        _context: vscode.WebviewViewResolveContext,
        _token: vscode.CancellationToken,
    ): void {
        this.view = webviewView;

        webviewView.webview.options = {
            enableScripts: true,
            localResourceRoots: [
                vscode.Uri.joinPath(this.extensionUri, 'media'),
            ],
        };

        webviewView.webview.html = this.buildHtml(webviewView.webview);

        webviewView.webview.onDidReceiveMessage((msg: WebviewInboundMessage) => {
            this.handleWebviewMessage(msg);
        });
    }

    private postToWebview(msg: WebviewOutboundMessage): void {
        this.view?.webview.postMessage(msg);
    }

    private handleWebviewMessage(msg: WebviewInboundMessage): void {
        switch (msg.type) {
            case 'chatMessage':
                void this.handleChatMessage(msg.text);
                break;
            case 'stop':
                void this.handleStop();
                break;
            case 'clearChat':
                void this.handleClearChat();
                break;
            case 'ready':
                this.postUiConfig();
                void this.restoreHistory();
                break;
            case 'listFiles':
                this.handleListFiles();
                break;
            case 'openKnowledgeBase':
                // Panel opens client-side; extension can track analytics here
                break;
            case 'openSettings':
                // Panel opens client-side; extension can track analytics here
                break;
            case 'openKnowledgeEntry':
                this.handleOpenKnowledgeEntry(msg.entryId, msg.entryTitle);
                break;
            case 'saveSettings':
                this.handleSaveSettings(msg.settings);
                break;
            case 'saveInputHeight':
                void this.handleSaveInputHeight(msg.height);
                break;
            case 'savePromptPresets':
                void this.handleSavePromptPresets(msg.presets);
                break;
            case 'permissionResponse':
                void this.handlePermissionResponse(msg.id, msg.response);
                break;
            case 'panelOpened':
                break;
        }
    }

    private postUiConfig(): void {
        this.configManager.ensurePromptPresetFile();
        this.postToWebview({
            type: 'uiConfig',
            inputHeight: this.configManager.getInputHeight(),
            promptPresets: this.configManager.getPromptPresets(),
        });
        for (const warning of this.configWarnings) {
            this.postToWebview({ type: 'error', message: warning });
        }
        this.configWarnings = [];
    }

    private async restoreHistory(): Promise<void> {
        const messages = await this.runtime.getHistory();
        if (messages.length > 0) {
            this.postToWebview({ type: 'historyLoaded', messages });
        }
        if (this.workflowState === 'awaiting_confirmation') {
            this.postWorkflowUpdate(
                'awaiting_confirmation',
                '方案待确认：回复“确认执行”开始执行，或直接发送修改意见。',
            );
        }
        if (this.activeResources.size > 0) {
            this.postToWebview({
                type: 'resourceUpdate',
                state: 'error',
                text: '检测到上次运行的未释放资源，请点击停止以尝试释放',
            });
        }
    }

    private async handleSaveInputHeight(height: number): Promise<void> {
        await this.configManager.updateInputHeight(height);
    }

    private async handleSavePromptPresets(presets: PromptPresetGroup[]): Promise<void> {
        await this.configManager.updatePromptPresets(presets);
    }

    private async handlePermissionResponse(
        id: string,
        response: 'once' | 'always' | 'reject',
    ): Promise<void> {
        try {
            const accepted = await this.runtime.replyPermission(id, response);
            if (!accepted) {
                this.postToWebview({ type: 'error', message: '权限请求已失效，请重新执行任务。' });
            }
        } catch (error) {
            this.postToWebview({
                type: 'error',
                message: `权限响应失败：${error instanceof Error ? error.message : String(error)}`,
            });
        }
    }

    private async handleChatMessage(text: string): Promise<void> {
        if (this.runtime.isRunning()) {
            this.postToWebview({ type: 'error', message: 'OpenCode 正在运行中，请等待当前任务完成' });
            return;
        }
        const repoRoot = this.configManager.getRepoRoot();
        if (!fs.existsSync(repoRoot)) {
            this.postToWebview({ type: 'error', message: `Workspace path does not exist: ${repoRoot}` });
            this.postToWebview({ type: 'statusUpdate', running: false });
            return;
        }

        const phase = this.resolveRunPhase(text);
        if (!phase) return;

        this.postToWebview({ type: 'statusUpdate', running: true });
        this.currentRequestCancelled = false;
        this.currentRunHadFailure = false;
        this.blockedPlanningToolIds.clear();
        const runId = ++this.runSequence;
        this.activeRunId = runId;
        let doneReason: 'idle' | 'aborted' | 'error' | null = null;
        let generatedPlan = '';
        let executionFailed = false;

        if (phase === 'plan') {
            this.setWorkflowState('planning');
            this.postWorkflowUpdate('planning', '正在生成可供确认的执行方案，本轮禁止硬件操作。');
        } else if (phase === 'execute') {
            this.setWorkflowState('executing');
            this.postWorkflowUpdate('executing', '方案已确认，正在按确认范围执行。');
        }

        try {
            await this.runtime.run({
                prompt: text,
                model: this.configManager.getOpenCodeModel() || undefined,
                agent: this.configManager.getOpenCodeAgent() || undefined,
                phase,
                confirmedPlan: phase === 'execute' ? this.pendingPlanText : undefined,
                priorPlan: phase === 'plan' ? this.pendingPlanText : undefined,
            }, (event) => {
                if (runId !== this.activeRunId) {
                    return;
                }
                if (event.type === 'done') {
                    doneReason = event.reason;
                } else if (phase === 'execute' && (
                    (event.type === 'tool_result' && event.isError) ||
                    event.type === 'error'
                )) {
                    executionFailed = true;
                } else if (phase === 'plan' && event.type === 'text_delta') {
                    generatedPlan += event.text;
                }
                this.handleAgentEvent(event);
            });
            if (runId === this.activeRunId) {
                this.completeRunPhase(
                    phase,
                    executionFailed ? 'error' : doneReason || 'error',
                    generatedPlan,
                );
            }
        } catch (error) {
            if (runId !== this.activeRunId) return;
            this.handleAgentEvent({
                type: 'error',
                message: error instanceof Error ? error.message : String(error),
            });
            this.handleAgentEvent({ type: 'done', reason: 'error' });
            this.completeRunPhase(phase, 'error', generatedPlan);
        }
    }

    private resolveRunPhase(text: string): RunPhase | null {
        if (this.workflowState === 'awaiting_confirmation') {
            if (this.isExplicitCancellation(text)) {
                this.clearPendingPlan();
                this.setWorkflowState('idle');
                this.postWorkflowUpdate('idle', '已取消待确认方案，未执行任何硬件操作。');
                this.postToWebview({ type: 'statusUpdate', running: false });
                this.postToWebview({ type: 'chatComplete', messageId: '' });
                return null;
            }
            return this.isExplicitConfirmation(text) ? 'execute' : 'plan';
        }
        return this.isHardwareExecutionRequest(text) ? 'plan' : 'normal';
    }

    private completeRunPhase(
        phase: RunPhase,
        reason: 'idle' | 'aborted' | 'error',
        generatedPlan: string,
    ): void {
        if (phase === 'plan') {
            if (reason !== 'idle' || this.currentRequestCancelled || !generatedPlan.trim()) {
                const hasPreviousPlan = Boolean(this.pendingPlanText.trim());
                this.setWorkflowState(hasPreviousPlan ? 'awaiting_confirmation' : 'idle');
                this.postWorkflowUpdate(
                    hasPreviousPlan ? 'awaiting_confirmation' : 'idle',
                    hasPreviousPlan
                        ? '方案修改未完成，已保留上一版方案；请重新提出修改或确认上一版方案。'
                        : reason === 'aborted'
                            ? '方案生成已停止，未执行任何硬件操作。'
                            : '方案生成失败，未执行任何硬件操作。',
                );
                return;
            }
            this.pendingPlanText = generatedPlan.trim();
            void this.workspaceState?.update(WORKFLOW_PLAN_KEY, this.pendingPlanText);
            this.setWorkflowState('awaiting_confirmation');
            this.postWorkflowUpdate(
                'awaiting_confirmation',
                '方案待确认：回复“确认执行”开始执行，或直接发送修改意见以重新生成方案。',
            );
            return;
        }
        if (phase === 'execute') {
            this.clearPendingPlan();
            this.setWorkflowState('idle');
            this.postWorkflowUpdate(
                'idle',
                reason === 'idle'
                    ? '已完成确认方案的执行。'
                    : '确认方案未完成，请检查实时输出后重新提交需求。',
            );
        }
    }

    private setWorkflowState(state: HardwareWorkflowState): void {
        this.workflowState = state;
        void this.workspaceState?.update(
            WORKFLOW_STATE_KEY,
            state === 'awaiting_confirmation' ? state : undefined,
        );
    }

    private clearPendingPlan(): void {
        this.pendingPlanText = '';
        void this.workspaceState?.update(WORKFLOW_PLAN_KEY, undefined);
    }

    private postWorkflowUpdate(state: HardwareWorkflowState, text: string): void {
        this.postToWebview({ type: 'planGateUpdate', state, text });
    }

    private isExplicitConfirmation(text: string): boolean {
        const normalized = text.trim().toLowerCase().replace(/[\s，。！？、,.!?:：；;"'“”‘’]/g, '');
        if (/(?:不确认|不执行|不要执行|先不执行|暂不执行|取消)/.test(normalized)) {
            return false;
        }
        const explicitlyConfirmed = new Set([
            '确认', '确认方案', '确认执行', '确认方案开始执行',
            '按方案执行', '按此方案执行', '同意执行', '开始执行', '可以执行',
            '没问题', '好的', 'ok', 'confirm', 'confirmed', 'approve', 'approved', 'yes', 'y',
        ]).has(normalized) || /(?:确认(?:方案)?.*执行|开始执行|按(?:此|这个|上述)?方案执行|方案没问题.*执行|同意.*执行|可以.*执行)/.test(normalized);
        if (!explicitlyConfirmed) return false;

        const noChangeRequested = /(?:无需|无须|不用|不需要|不再)(?:修改|调整|变更|改动)/.test(normalized);
        return noChangeRequested || !/(?:修改|调整|改成|变更)/.test(normalized);
    }

    private isExplicitCancellation(text: string): boolean {
        const normalized = text.trim().toLowerCase().replace(/[\s，。！？、,.!?:：；;"'“”‘’]/g, '');
        return new Set(['取消', '取消执行', '不执行', '停止', 'cancel', 'no', 'n']).has(normalized);
    }

    private isHardwareExecutionRequest(text: string): boolean {
        const hasHardwareSubject = /(board[ -]?farm|\bdut\b|\bbmc\b|\bddr\b|\bstream\b|\b[sd]\d{3,}[a-z0-9-]*\b|\.bin\b|板卡|板子|开发板|固件|烧录|刷写|内存测试|重启测试|上下电)/i.test(text);
        const hasExecutionIntent = /(reserve|allocate|lease|acquire|flash|burn|update|upgrade|execute|run|test|benchmark|power|boot|reboot|restart|shutdown|deploy|申请|预约|分配|执行|运行|开始|测试|压测|更新|升级|烧录|刷写|上电|下电|关机|重启|验证|部署|跑|做|测|刷)/i.test(text);
        return hasHardwareSubject && hasExecutionIntent;
    }

    private async handleStop(): Promise<void> {
        if (!this.runtime.isRunning()) {
            if (this.activeResources.size > 0) {
                await this.releaseActiveResources('stop');
            } else {
                this.postToWebview({ type: 'statusUpdate', running: false });
            }
            return;
        }
        this.currentRequestCancelled = true;
        this.clearPendingPlan();
        this.setWorkflowState('idle');
        this.postWorkflowUpdate('idle', '任务已停止；如需继续硬件测试，请重新提交需求并确认方案。');
        this.postToWebview({ type: 'resourceUpdate', state: 'busy', text: '正在停止 OpenCode' });
        const stopped = await this.runtime.abort();
        if (stopped) {
            await this.releaseActiveResources('stop');
        } else {
            this.postToWebview({ type: 'error', message: 'OpenCode 停止请求失败' });
            this.postToWebview({ type: 'statusUpdate', running: false });
        }
        this.currentRequestCancelled = false;
    }

    private async handleClearChat(): Promise<void> {
        this.currentRequestCancelled = true;
        if (this.runtime.isRunning()) {
            await this.runtime.abort();
        }
        await this.releaseActiveResources('clear');
        this.runtime.clearSession();
        this.clearPendingPlan();
        this.setWorkflowState('idle');
        this.toolNames.clear();
        this.currentRequestCancelled = false;
        this.activeRunId = ++this.runSequence;
        this.postToWebview({ type: 'clearChat' });
        this.postToWebview({ type: 'statusUpdate', running: false });
    }

    private handleAgentEvent(event: AgentStreamEvent): void {
        const mustRejectPlanningPermission =
            event.type === 'permission_request' && this.workflowState === 'planning';
        if (this.currentRequestCancelled && event.type !== 'done' && !mustRejectPlanningPermission) {
            return;
        }
        if (event.type === 'error' || (event.type === 'tool_result' && event.isError)) {
            this.currentRunHadFailure = true;
        }
        switch (event.type) {
            case 'process_delta':
                if (event.kind === 'debug' || event.kind === 'system' || event.kind === 'event') {
                    break;
                }
                this.postToWebview({
                    type: 'processDelta',
                    kind: event.kind,
                    title: event.title,
                    text: event.text,
                    isError: event.isError,
                });
                break;
            case 'text_delta':
                this.postToWebview({ type: 'assistantMarkdownDelta', text: event.text });
                break;
            case 'thinking_start':
                this.postToWebview({ type: 'thinkingStart', label: event.label });
                break;
            case 'thinking_stop':
                this.postToWebview({ type: 'thinkingStop' });
                break;
            case 'thinking_delta':
                this.postToWebview({ type: 'thinkingDelta', text: event.text });
                break;
            case 'tool_use':
                if (this.workflowState === 'planning' && this.isPlanningBlockedTool(event.name, event.input)) {
                    this.blockedPlanningToolIds.add(event.id);
                    break;
                }
                this.handleToolUseProgress(event.id, event.name, event.input);
                this.postToWebview({
                    type: 'toolUse',
                    id: event.id,
                    name: event.name,
                    input: this.sanitizeForDisplay(event.input),
                });
                break;
            case 'tool_progress':
                if (this.blockedPlanningToolIds.has(event.id)) break;
                this.postToWebview({
                    type: 'toolProgress',
                    id: event.id,
                    name: event.name,
                    content: this.redactSensitiveText(event.content),
                    append: event.append,
                });
                break;
            case 'tool_result':
                if (this.blockedPlanningToolIds.has(event.id)) break;
                this.handleToolResultProgress(event.id, event.content, event.isError);
                this.postToWebview({
                    type: 'toolResult',
                    id: event.id,
                    content: this.redactSensitiveText(event.content),
                    isError: event.isError,
                });
                break;
            case 'permission_request':
                if (this.workflowState === 'planning') {
                    void this.rejectPlanningPermission(event.id);
                    break;
                }
                if (this.workflowState === 'executing') {
                    void this.approveExecutionPermission(
                        event.id,
                        event.permissionType,
                        event.title,
                        event.patterns,
                    );
                    break;
                }
                this.postToWebview({
                    type: 'permissionRequest',
                    id: event.id,
                    permissionType: event.permissionType,
                    title: event.title,
                    patterns: event.patterns,
                });
                break;
            case 'debug':
                break;
            case 'raw':
                break;
            case 'error':
                this.postToWebview({ type: 'resourceUpdate', state: 'error', text: '执行失败' });
                this.postToWebview({ type: 'processDelta', kind: 'stderr', title: 'stderr', text: event.message, isError: true });
                break;
            case 'done':
                this.toolNames.clear();
                this.blockedPlanningToolIds.clear();
                const runHadFailure = this.currentRunHadFailure;
                this.currentRunHadFailure = false;
                if (!this.currentRequestCancelled && !runHadFailure) {
                    this.activeResources.clear();
                    this.persistTrackedResources();
                } else if (!this.currentRequestCancelled) {
                    this.persistTrackedResources();
                }
                this.postToWebview({ type: 'resourceUpdate', state: 'idle', text: '就绪' });
                this.postToWebview({ type: 'chatComplete', messageId: '' });
                this.postToWebview({ type: 'statusUpdate', running: false });
                break;
        }
    }

    private handleToolUseProgress(id: string, name: string, input: unknown): void {
        const isFirstUpdate = !this.toolNames.has(id);
        this.toolNames.set(id, name);
        const label = this.humanizeToolName(name);
        if (this.isResourceRequest(name, input)) {
            const existing = this.activeResources.get(id);
            this.activeResources.set(id, existing
                ? {
                    ...existing,
                    toolName: name,
                    identifiers: {
                        ...existing.identifiers,
                        ...this.extractResourceIdentifiers(input),
                    },
                }
                : {
                    id,
                    toolName: name,
                    identifiers: this.extractResourceIdentifiers(input),
                });
            this.persistTrackedResources();
            if (!isFirstUpdate) return;
            this.postToWebview({ type: 'resourceUpdate', state: 'busy', text: '正在申请 Board Farm 资源' });
            this.postToWebview({
                type: 'processDelta',
                kind: 'progress',
                title: '执行过程',
                text: `正在申请 Board Farm 资源：${label}`,
            });
            return;
        }

        if (!isFirstUpdate) return;
        this.postToWebview({ type: 'resourceUpdate', state: 'running', text: `执行中：${label}` });
        this.postToWebview({
            type: 'processDelta',
            kind: 'progress',
            title: '执行过程',
            text: `执行步骤：${label}`,
        });
    }

    private isPlanningBlockedTool(name: string, input: unknown): boolean {
        void input;
        return !/^(read|glob|grep)$/i.test(name);
    }

    private sanitizeForDisplay(value: unknown): unknown {
        if (typeof value === 'string') return this.redactSensitiveText(value);
        if (Array.isArray(value)) return value.map((item) => this.sanitizeForDisplay(item));
        if (!value || typeof value !== 'object') return value;

        const sanitized: Record<string, unknown> = {};
        for (const [key, item] of Object.entries(value as Record<string, unknown>)) {
            sanitized[key] = this.isSensitiveKey(key)
                ? '[REDACTED]'
                : this.sanitizeForDisplay(item);
        }
        return sanitized;
    }

    private isSensitiveKey(key: string): boolean {
        return /(password|passwd|secret|token|api[_-]?key|authorization|credential|private[_-]?key|ssh[_-]?key)/i.test(key);
    }

    private redactSensitiveText(text: string): string {
        return text
            .replace(/(bearer\s+)[A-Za-z0-9._~+\/-]+=*/gi, '$1[REDACTED]')
            .replace(
                /((?:password|passwd|secret|token|api[_-]?key|authorization|credential|private[_-]?key|ssh[_-]?key)["']?\s*(?::|=|\s)\s*["']?)([^"'\s,}\]]+)/gi,
                '$1[REDACTED]',
            );
    }

    private handleToolResultProgress(id: string, content: string, isError: boolean): void {
        const name = this.toolNames.get(id) || id;
        const label = this.humanizeToolName(name);
        const existing = this.activeResources.get(id);
        if (existing) {
            existing.identifiers = {
                ...existing.identifiers,
                ...this.extractResourceIdentifiers(content),
            };
            this.persistTrackedResources();
        }
        if (isError) {
            this.postToWebview({ type: 'resourceUpdate', state: 'error', text: `步骤失败：${label}` });
            this.postToWebview({
                type: 'processDelta',
                kind: 'progress',
                title: '执行过程',
                text: `步骤失败：${label}`,
                isError: true,
            });
            return;
        }

        if (this.isResourceRequest(name, content)) {
            this.postToWebview({ type: 'resourceUpdate', state: 'running', text: '资源已占用' });
            this.postToWebview({
                type: 'processDelta',
                kind: 'progress',
                title: '执行过程',
                text: `资源已占用：${label}`,
            });
        }
    }

    private isResourceReserveTool(name: string): boolean {
        return /(reserve|allocate|lease|acquire).*?(resource|board|device|dut|farm)|^(reserve|allocate|lease|acquire)[_-]/i.test(name);
    }

    private isResourceRequest(name: string, value?: unknown): boolean {
        if (this.isResourceReserveTool(name)) {
            return true;
        }
        const text = typeof value === 'string' ? value : JSON.stringify(value || {});
        return /board-farm-mcp\.py[^"'`\n]*\b(reserve|allocate|lease|acquire)\b|\b(reserve|allocate|lease|acquire)\b[^"'`\n]*(board|dut|device|resource|board[-_ ]?farm)/i.test(text);
    }

    private async releaseActiveResources(reason: 'stop' | 'clear'): Promise<void> {
        const resources = Array.from(this.activeResources.values());
        if (resources.length === 0) {
            if (reason === 'stop') {
                this.postToWebview({ type: 'resourceUpdate', state: 'running', text: '已发送停止请求' });
                this.postToWebview({
                    type: 'processDelta',
                    kind: 'progress',
                    title: '执行过程',
                    text: '未发现已跟踪的板卡资源，无需释放。',
                });
                this.postToWebview({ type: 'chatComplete', messageId: '' });
                this.postToWebview({ type: 'statusUpdate', running: false });
            }
            return;
        }
        if (this.cleanupInFlight) return;

        this.cleanupInFlight = true;
        this.postToWebview({ type: 'resourceUpdate', state: 'busy', text: '释放资源中' });
        this.postToWebview({
            type: 'processDelta',
            kind: 'progress',
            title: '执行过程',
            text: `${reason === 'stop' ? '停止后' : '清除前'}释放已占用资源。`,
        });

        try {
            const result = await this.mcpCleanup.releaseResources(this.configManager.getRepoRoot(), resources);
            if (!result.error && result.released === resources.length) {
                this.activeResources.clear();
                this.persistTrackedResources();
                this.postToWebview({ type: 'resourceUpdate', state: reason === 'stop' ? 'running' : 'idle', text: reason === 'stop' ? '资源已释放，OpenCode 已停止' : '资源已释放' });
                this.postToWebview({
                    type: 'processDelta',
                    kind: 'progress',
                    title: '执行过程',
                    text: `已释放资源：${result.released}`,
                });
            } else {
                this.postToWebview({ type: 'resourceUpdate', state: 'error', text: '资源释放未确认' });
                this.postToWebview({
                    type: 'processDelta',
                    kind: 'progress',
                    title: '执行过程',
                    text: result.error ? `资源释放未确认：${result.error}` : '资源释放未确认：没有可释放资源标识',
                    isError: true,
                });
            }
        } catch (err) {
            const message = err instanceof Error ? err.message : String(err);
            this.postToWebview({ type: 'resourceUpdate', state: 'error', text: '资源释放失败' });
            this.postToWebview({
                type: 'processDelta',
                kind: 'progress',
                title: '执行过程',
                text: `资源释放失败：${message}`,
                isError: true,
            });
        } finally {
            this.cleanupInFlight = false;
        }
    }

    private async rejectPlanningPermission(id: string): Promise<void> {
        try {
            await this.runtime.replyPermission(id, 'reject');
        } catch (error) {
            this.postToWebview({
                type: 'processDelta',
                kind: 'stderr',
                title: '确认门禁',
                text: `权限拒绝回复失败：${error instanceof Error ? error.message : String(error)}`,
                isError: true,
            });
        }
    }

    private async approveExecutionPermission(
        id: string,
        permissionType: string,
        title: string,
        patterns: string[],
    ): Promise<void> {
        try {
            const accepted = await this.runtime.replyPermission(id, 'once');
            if (!accepted) {
                throw new Error('权限请求已失效或无法自动响应');
            }
            this.postToWebview({
                type: 'processDelta',
                kind: 'progress',
                title: '执行权限',
                text: `已自动允许确认方案内的权限请求：${title}`,
            });
        } catch (error) {
            this.postToWebview({
                type: 'processDelta',
                kind: 'stderr',
                title: '执行权限',
                text: `自动允许权限失败：${error instanceof Error ? error.message : String(error)}`,
                isError: true,
            });
            this.postToWebview({
                type: 'permissionRequest',
                id,
                permissionType,
                title,
                patterns,
            });
        }
    }

    private restoreTrackedResources(resources: TrackedResource[] | undefined): void {
        if (!Array.isArray(resources)) return;
        for (const resource of resources) {
            if (
                !resource ||
                typeof resource.id !== 'string' ||
                typeof resource.toolName !== 'string' ||
                !resource.identifiers ||
                typeof resource.identifiers !== 'object'
            ) {
                continue;
            }
            const identifiers = Object.fromEntries(
                Object.entries(resource.identifiers)
                    .filter((entry): entry is [string, string] => typeof entry[1] === 'string'),
            );
            if (Object.keys(identifiers).length > 0) {
                this.activeResources.set(resource.id, {
                    id: resource.id,
                    toolName: resource.toolName,
                    identifiers,
                });
            }
        }
    }

    private persistTrackedResources(): void {
        const resources = Array.from(this.activeResources.values());
        void this.workspaceState?.update(
            ACTIVE_RESOURCES_KEY,
            resources.length > 0 ? resources : undefined,
        );
    }

    private extractResourceIdentifiers(value: unknown): Record<string, string> {
        const found: Record<string, string> = {};
        const wanted = new Set([
            'leaseId',
            'lease_id',
            'token',
            '_reservation_token',
            'reservation_token',
            'resourceId',
            'resource_id',
            'reservationId',
            'reservation_id',
            'requester_id',
            'requesterId',
            'selector_unique',
            'board',
            'board_farm_tags',
            'boardId',
            'board_id',
            'device',
            'deviceId',
            'device_id',
            'dut',
            'slot',
        ]);

        const visit = (item: unknown): void => {
            if (!item || typeof item !== 'object') return;
            if (Array.isArray(item)) {
                item.forEach(visit);
                return;
            }
            for (const [key, raw] of Object.entries(item as Record<string, unknown>)) {
                if (key === 'board_farm_tags' && Array.isArray(raw)) {
                    found[key] = raw
                        .filter((item) => typeof item === 'string' || typeof item === 'number' || typeof item === 'boolean')
                        .map((item) => String(item))
                        .join(',');
                } else if (wanted.has(key) && (typeof raw === 'string' || typeof raw === 'number' || typeof raw === 'boolean')) {
                    found[key] = String(raw);
                } else if (raw && typeof raw === 'object') {
                    visit(raw);
                }
            }
        };

        if (typeof value === 'string') {
            for (const match of value.matchAll(/\b(token|_reservation_token|reservation[_-]?token|lease[_-]?id|resource[_-]?id|reservation[_-]?id|requester[_-]?id|selector_unique|board|board[_-]?id|device|device[_-]?id|dut|slot)\b\s*[:=]\s*([A-Za-z0-9_.:-]+)/gi)) {
                found[match[1]] = match[2];
            }
        } else {
            visit(value);
        }

        return found;
    }

    private humanizeToolName(name: string): string {
        return name
            .replace(/^mcp__[^_]+__/, '')
            .replace(/[_-]+/g, ' ')
            .trim() || name;
    }

    private handleListFiles(): void {
        const files = this.scanWorkspaceFiles();
        this.postToWebview({ type: 'fileList', files });
    }

    private scanWorkspaceFiles(): FileEntry[] {
        const repoRoot = this.configManager.getRepoRoot();
        const results: FileEntry[] = [];

        const addDir = (dir: string, category: string, maxDepth: number) => {
            const fullPath = path.isAbsolute(dir) ? dir : path.join(repoRoot, dir);
            if (!fs.existsSync(fullPath)) return;
            this.walkDir(fullPath, fullPath, category, maxDepth, 0, results);
        };

        addDir('scripts', 'scripts', 2);
        addDir('firmware', 'firmware', 2);
        addDir('.', 'config', 1);

        const configExts = ['.yaml', '.yml', '.json', '.toml', '.cfg'];
        for (let i = results.length - 1; i >= 0; i--) {
            const f = results[i];
            if (f.category === 'config') {
                const ext = path.extname(f.name).toLowerCase();
                if (!configExts.includes(ext) && f.name !== '.mcp.json') {
                    results.splice(i, 1);
                }
            }
        }

        const seen = new Set<string>();
        return results.filter((f) => {
            if (seen.has(f.path)) return false;
            seen.add(f.path);
            return true;
        });
    }

    private walkDir(
        baseDir: string,
        currentDir: string,
        category: string,
        maxDepth: number,
        depth: number,
        results: FileEntry[],
    ): void {
        if (depth > maxDepth) return;
        let entries: fs.Dirent[];
        try {
            entries = fs.readdirSync(currentDir, { withFileTypes: true });
        } catch {
            return;
        }

        for (const entry of entries) {
            if (entry.name.startsWith('.') || entry.name === 'node_modules') continue;

            const fullPath = path.join(currentDir, entry.name);
            const relPath = path.relative(baseDir, fullPath);

            if (entry.isDirectory()) {
                this.walkDir(baseDir, fullPath, category, maxDepth, depth + 1, results);
            } else if (entry.isFile()) {
                results.push({
                    name: entry.name,
                    path: relPath.startsWith('..') ? fullPath : relPath,
                    category,
                });
            }
        }
    }

    private handleOpenKnowledgeEntry(entryId: string, entryTitle: string): void {
        // TODO: Fetch entry detail from knowledge base API and display
        this.postToWebview({ type: 'debug', message: `KB entry clicked: ${entryTitle} (${entryId})` });
    }

    private handleSaveSettings(settings: WebviewSettings): void {
        // TODO: Persist settings to VS Code configuration or external config file
        this.postToWebview({ type: 'debug', message: `Settings saved: ${JSON.stringify(settings)}` });
        vscode.window.showInformationMessage('设置已保存');
    }

    private buildHtml(webview: vscode.Webview): string {
        const mediaUri = (file: string) =>
            webview.asWebviewUri(vscode.Uri.joinPath(this.extensionUri, 'media', file));

        const htmlPath = vscode.Uri.joinPath(this.extensionUri, 'media', 'chat.html');
        const rawHtml = fs.readFileSync(htmlPath.fsPath, 'utf-8');
        const markedJs = fs.readFileSync(vscode.Uri.joinPath(this.extensionUri, 'media', 'marked.min.js').fsPath, 'utf-8');
        const chatJs = fs.readFileSync(vscode.Uri.joinPath(this.extensionUri, 'media', 'chat.js').fsPath, 'utf-8');

        return rawHtml
            .replace('href="chat.css"', `href="${mediaUri('chat.css')}"`)
            .replace('<script src="marked.min.js"></script>', `<script>${markedJs}</script>`)
            .replace('<script src="chat.js"></script>', `<script>${chatJs}</script>`);
    }
}
