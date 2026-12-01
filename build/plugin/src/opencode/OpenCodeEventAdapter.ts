import type { AgentStreamEvent } from '../types';

interface OpenCodeEvent {
    type?: string;
    properties?: Record<string, unknown>;
    payload?: OpenCodeEvent;
}

interface OpenCodePart extends Record<string, unknown> {
    id?: string;
    sessionID?: string;
    messageID?: string;
    type?: string;
    text?: string;
    callID?: string;
    tool?: string;
    state?: Record<string, unknown>;
}

export class OpenCodeEventAdapter {
    private assistantMessageIds = new Set<string>();
    private pendingParts = new Map<string, Record<string, unknown>[]>();
    private partText = new Map<string, string>();
    private emittedTools = new Set<string>();
    private toolInputs = new Map<string, string>();
    private completedTools = new Set<string>();
    private toolProgress = new Map<string, string>();
    private toolOutputs = new Map<string, string>();
    private toolProcessProgress = new Map<string, string>();
    private activeReasoning = false;
    private doneEmitted = false;

    reset(): void {
        this.assistantMessageIds.clear();
        this.pendingParts.clear();
        this.partText.clear();
        this.emittedTools.clear();
        this.toolInputs.clear();
        this.completedTools.clear();
        this.toolProgress.clear();
        this.toolOutputs.clear();
        this.toolProcessProgress.clear();
        this.activeReasoning = false;
        this.doneEmitted = false;
    }

    handle(rawEvent: OpenCodeEvent, sessionId: string): AgentStreamEvent[] {
        const event = rawEvent.payload || rawEvent;
        const properties = event.properties || {};

        switch (event.type) {
            case 'message.updated':
                return this.handleMessageUpdated(properties, sessionId);
            case 'message.part.updated':
                return this.handlePartUpdated(properties, sessionId);
            case 'permission.updated':
                return this.handlePermission(properties, sessionId);
            case 'session.status':
                return this.handleSessionStatus(properties, sessionId);
            case 'todo.updated':
                return this.handleTodoUpdated(properties, sessionId);
            case 'command.executed':
                return this.handleCommandExecuted(properties, sessionId);
            case 'session.compacted':
                return String(properties.sessionID || '') === sessionId
                    ? [this.progress('上下文已整理，继续执行任务')]
                    : [];
            case 'session.idle':
                return String(properties.sessionID || '') === sessionId ? this.finish('idle') : [];
            case 'session.error':
                return this.handleSessionError(properties, sessionId);
            default:
                return this.handleUnhandledEvent(event, properties, sessionId);
        }
    }

    private handleMessageUpdated(properties: Record<string, unknown>, sessionId: string): AgentStreamEvent[] {
        const info = this.asRecord(properties.info);
        if (String(info.sessionID || '') !== sessionId || String(info.role || '') !== 'assistant') {
            return [];
        }

        const messageId = String(info.id || '');
        if (messageId) {
            this.assistantMessageIds.add(messageId);
        }

        const pending = messageId ? this.pendingParts.get(messageId) || [] : [];
        if (messageId) {
            this.pendingParts.delete(messageId);
        }

        const replayed = pending.flatMap((partProperties) => this.handlePartUpdated(partProperties, sessionId));
        const error = this.asRecord(info.error);
        if (Object.keys(error).length === 0) {
            return replayed;
        }
        return [...replayed, { type: 'error', message: this.extractErrorMessage(error) }];
    }

    private handlePartUpdated(properties: Record<string, unknown>, sessionId: string): AgentStreamEvent[] {
        const part = this.asRecord(properties.part) as OpenCodePart;
        if (String(part.sessionID || '') !== sessionId) {
            return [];
        }

        const messageId = String(part.messageID || '');
        if (!messageId) {
            return [];
        }
        if (!this.assistantMessageIds.has(messageId)) {
            const pending = this.pendingParts.get(messageId) || [];
            pending.push(properties);
            this.pendingParts.set(messageId, pending);
            return [];
        }

        switch (part.type) {
            case 'text':
                return this.handleTextPart(part, properties.delta, false);
            case 'reasoning':
                return this.handleTextPart(part, properties.delta, true);
            case 'tool':
                return this.handleToolPart(part);
            case 'retry': {
                const attempt = Number(part.attempt || 0);
                return [{
                    type: 'process_delta',
                    kind: 'progress',
                    title: '执行过程',
                    text: `模型请求正在重试${attempt > 0 ? `（第 ${attempt} 次）` : ''}`,
                }];
            }
            default:
                return [this.unhandledPart(part)];
        }
    }

    private handleUnhandledEvent(
        event: OpenCodeEvent,
        properties: Record<string, unknown>,
        sessionId: string,
    ): AgentStreamEvent[] {
        const eventSessionId = String(
            properties.sessionID ||
            this.asRecord(properties.info).sessionID ||
            '',
        );
        if (eventSessionId && eventSessionId !== sessionId) return [];
        const type = String(event.type || 'unknown');
        if (!this.isRelevantUnhandledEvent(type)) return [];
        return [{
            type: 'process_delta',
            kind: 'event',
            title: `OpenCode 事件：${type}`,
            text: this.formatUnknown(properties) || '(无详细信息)',
        }];
    }

    private isRelevantUnhandledEvent(type: string): boolean {
        return /^(message\.|permission\.|session\.|file\.|todo\.|command\.|pty\.|vcs\.)/.test(type);
    }

    private unhandledPart(part: OpenCodePart): AgentStreamEvent {
        const type = String(part.type || 'unknown');
        const details: Record<string, unknown> = {};
        for (const [key, value] of Object.entries(part)) {
            if (!['id', 'sessionID', 'messageID', 'type'].includes(key)) {
                details[key] = value;
            }
        }
        return {
            type: 'process_delta',
            kind: 'event',
            title: `OpenCode 内容：${type}`,
            text: this.formatUnknown(details) || '(无详细信息)',
        };
    }

    private handleTextPart(
        part: OpenCodePart,
        rawDelta: unknown,
        reasoning: boolean,
    ): AgentStreamEvent[] {
        const partId = String(part.id || '');
        const fullText = String(part.text || '');
        const previous = this.partText.get(partId) || '';
        const delta = typeof rawDelta === 'string'
            ? rawDelta
            : fullText.startsWith(previous)
                ? fullText.slice(previous.length)
                : fullText;

        this.partText.set(partId, fullText || previous + delta);
        if (!delta) {
            return [];
        }

        if (!reasoning) {
            return [{ type: 'text_delta', text: delta }];
        }

        const events: AgentStreamEvent[] = [];
        if (!this.activeReasoning) {
            this.activeReasoning = true;
            events.push({ type: 'thinking_start', label: 'Thinking...' });
        }
        events.push(
            { type: 'process_delta', kind: 'thinking', title: 'Thinking', text: delta },
            { type: 'thinking_delta', text: delta },
        );
        return events;
    }

    private handleToolPart(part: OpenCodePart): AgentStreamEvent[] {
        const state = this.asRecord(part.state);
        const status = String(state.status || '');
        const id = String(part.callID || part.id || '');
        const toolName = String(part.tool || 'tool');
        if (!id) {
            return [];
        }

        const events: AgentStreamEvent[] = [];
        const input = state.input || {};
        const inputSnapshot = this.formatUnknown(input);
        if (!this.emittedTools.has(id) || this.toolInputs.get(id) !== inputSnapshot) {
            this.emittedTools.add(id);
            this.toolInputs.set(id, inputSnapshot);
            events.push({
                type: 'tool_use',
                id,
                name: toolName,
                input,
            });
        }

        if (status === 'pending') {
            const raw = this.formatUnknown(state.raw);
            const detail = raw || '等待执行';
            if (this.toolProgress.get(id) !== detail) {
                this.toolProgress.set(id, detail);
                events.push({ type: 'tool_progress', id, name: toolName, content: detail });
                events.push(this.progress(`等待执行工具：${toolName}`));
            }
        }

        if (status === 'running') {
            const metadata = this.asRecord(state.metadata);
            if (typeof metadata.output === 'string') {
                events.push(...this.handleToolOutputProgress(id, toolName, metadata.output));
            } else {
                const title = String(state.title || metadata.progress || metadata.message || '').trim();
                const metadataText = Object.keys(metadata).length > 0 ? this.formatUnknown(metadata) : '';
                const detail = [title, metadataText].filter(Boolean).join('\n');
                if (detail && this.toolProgress.get(id) !== detail) {
                    this.toolProgress.set(id, detail);
                    events.push({ type: 'tool_progress', id, name: toolName, content: detail });
                    events.push(this.progress(`${toolName}：${this.truncateProgress(detail)}`));
                }
            }
        }

        if ((status === 'completed' || status === 'error') && !this.completedTools.has(id)) {
            const completedOutput = typeof state.output === 'string' ? state.output : '';
            const runningOutput = this.toolOutputs.get(id);
            if (status === 'completed' && runningOutput !== undefined && completedOutput.startsWith(runningOutput)) {
                events.push(...this.handleToolOutputProgress(id, toolName, completedOutput));
            }
            this.completedTools.add(id);
            this.toolProgress.set(id, status);
            events.push({
                type: 'tool_result',
                id,
                content: status === 'error'
                    ? this.formatUnknown(state.error || 'Tool failed')
                    : this.formatUnknown(state.output),
                isError: status === 'error',
            });
            events.push(this.progress(`${status === 'error' ? '工具失败' : '工具完成'}：${toolName}`));
        }
        return events;
    }

    private handleToolOutputProgress(id: string, toolName: string, output: string): AgentStreamEvent[] {
        const previous = this.toolOutputs.get(id);
        if (previous === output || (previous !== undefined && previous.startsWith(output))) {
            return [];
        }

        const append = previous === undefined || output.startsWith(previous);
        const content = append && previous !== undefined ? output.slice(previous.length) : output;
        this.toolOutputs.set(id, output);
        if (!content) {
            return [];
        }

        const events: AgentStreamEvent[] = [{
            type: 'tool_progress',
            id,
            name: toolName,
            content,
            append,
        }];
        const summary = this.summarizeToolOutput(content);
        if (summary && this.toolProcessProgress.get(id) !== summary) {
            this.toolProcessProgress.set(id, summary);
            events.push(this.progress(`${toolName}：${summary}`));
        }
        return events;
    }

    private summarizeToolOutput(output: string): string {
        const lines = output
            .replace(/\u001B\[[0-?]*[ -/]*[@-~]/g, '')
            .replace(/\r/g, '\n')
            .split('\n')
            .map((line) => line.trim())
            .filter(Boolean);
        if (lines.length === 0) {
            return '';
        }

        const milestones = lines.filter((line) => (
            /^\[(?:Lifecycle|Step|Preflight)\b/i.test(line) ||
            /\bround\s+(?:start|done|complete(?:d)?)\b/i.test(line) ||
            /\bVerify:\s*PASS\b/i.test(line) ||
            /\b(?:flash|firmware|power(?:-on|off)?|login|test|release)\b.*\b(?:start(?:ed)?|ready|pass|success|complete(?:d)?)\b/i.test(line)
        ));
        if (milestones.length > 0) {
            return this.truncateProgressTail(milestones.slice(-8).join('\n'), 1_000);
        }
        return this.truncateProgressTail(lines.slice(-3).join('\n'), 240);
    }

    private formatUnknown(value: unknown): string {
        if (typeof value === 'string') return value;
        if (value === undefined || value === null) return '';
        try {
            return JSON.stringify(value, null, 2);
        } catch {
            return String(value);
        }
    }

    private handlePermission(properties: Record<string, unknown>, sessionId: string): AgentStreamEvent[] {
        if (String(properties.sessionID || '') !== sessionId) {
            return [];
        }
        const pattern = properties.pattern;
        const patterns = Array.isArray(pattern)
            ? pattern.map((item) => String(item))
            : pattern
                ? [String(pattern)]
                : [];
        return [{
            type: 'permission_request',
            id: String(properties.id || ''),
            sessionId,
            permissionType: String(properties.type || 'unknown'),
            title: String(properties.title || 'OpenCode 权限请求'),
            patterns,
        }];
    }

    private handleSessionStatus(properties: Record<string, unknown>, sessionId: string): AgentStreamEvent[] {
        if (String(properties.sessionID || '') !== sessionId) {
            return [];
        }
        const status = this.asRecord(properties.status);
        const statusType = String(status.type || '');
        if (statusType === 'busy') {
            return [this.progress('OpenCode 正在处理请求，等待下一条实时事件')];
        }
        if (statusType !== 'retry') {
            return [];
        }
        const attempt = Number(status.attempt || 0);
        const message = String(status.message || '请求失败，稍后重试');
        return [{
            type: 'process_delta',
            kind: 'progress',
            title: '执行过程',
            text: `模型请求重试（第 ${attempt || '?'} 次）：${message}`,
        }];
    }

    private handleTodoUpdated(properties: Record<string, unknown>, sessionId: string): AgentStreamEvent[] {
        if (String(properties.sessionID || '') !== sessionId || !Array.isArray(properties.todos)) {
            return [];
        }
        const todos = properties.todos.map((todo) => this.asRecord(todo));
        const completed = todos.filter((todo) => String(todo.status || '') === 'completed').length;
        const active = todos.filter((todo) => String(todo.status || '') === 'in_progress').length;
        const pending = todos.filter((todo) => String(todo.status || '') === 'pending').length;
        return [this.progress(`任务进度：已完成 ${completed} 项，进行中 ${active} 项，待处理 ${pending} 项`)];
    }

    private handleCommandExecuted(properties: Record<string, unknown>, sessionId: string): AgentStreamEvent[] {
        if (String(properties.sessionID || '') !== sessionId) {
            return [];
        }
        const name = String(properties.name || '命令');
        return [this.progress(`已执行：${this.truncateProgress(name)}`)];
    }

    private progress(text: string): AgentStreamEvent {
        return {
            type: 'process_delta',
            kind: 'progress',
            title: '执行过程',
            text,
        };
    }

    private truncateProgress(value: string): string {
        const normalized = value.replace(/\s+/g, ' ').trim();
        return normalized.length > 240 ? `${normalized.slice(0, 237)}...` : normalized;
    }

    private truncateProgressTail(value: string, maxLength: number): string {
        const normalized = value.trim();
        return normalized.length > maxLength
            ? `...${normalized.slice(-(maxLength - 3))}`
            : normalized;
    }

    private handleSessionError(properties: Record<string, unknown>, sessionId: string): AgentStreamEvent[] {
        const eventSessionId = String(properties.sessionID || '');
        if (eventSessionId && eventSessionId !== sessionId) {
            return [];
        }
        const error = this.asRecord(properties.error);
        return [
            { type: 'error', message: this.extractErrorMessage(error) },
            ...this.finish('error'),
        ];
    }

    private finish(reason: 'idle' | 'error'): AgentStreamEvent[] {
        if (this.doneEmitted) {
            return [];
        }
        this.doneEmitted = true;
        const events: AgentStreamEvent[] = [];
        if (this.activeReasoning) {
            this.activeReasoning = false;
            events.push({ type: 'thinking_stop' });
        }
        events.push({ type: 'done', reason });
        return events;
    }

    private extractErrorMessage(error: Record<string, unknown>): string {
        const data = this.asRecord(error.data);
        return String(data.message || error.message || error.name || 'OpenCode 执行失败');
    }

    private asRecord(value: unknown): Record<string, unknown> {
        return value && typeof value === 'object' ? value as Record<string, unknown> : {};
    }
}
