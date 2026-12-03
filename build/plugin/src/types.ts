// ─── Agent runtime ─────────────────────────────────────────

export type AgentStreamEvent =
    | { type: 'process_delta'; kind: string; title: string; text: string; isError?: boolean }
    | { type: 'text_delta'; text: string }
    | { type: 'thinking_start'; label?: string }
    | { type: 'thinking_stop' }
    | { type: 'thinking_delta'; text: string }
    | { type: 'tool_use'; id: string; name: string; input: unknown }
    | { type: 'tool_progress'; id: string; name: string; content: string; append?: boolean }
    | { type: 'tool_result'; id: string; content: string; isError: boolean }
    | { type: 'debug'; message: string }
    | { type: 'raw'; line: string }
    | {
        type: 'permission_request';
        id: string;
        sessionId: string;
        permissionType: string;
        title: string;
        patterns: string[];
    }
    | { type: 'error'; message: string }
    | { type: 'done'; reason: 'idle' | 'aborted' | 'error' };

export interface ChatMessage {
    role: 'user' | 'assistant' | 'system';
    content: string;
    timestamp: number;
}

export interface ConversationHistoryMessage {
    id: string;
    role: 'user' | 'assistant';
    content: string;
}

export type HardwareWorkflowState =
    | 'idle'
    | 'planning'
    | 'awaiting_confirmation'
    | 'executing';

export interface PromptTemplate {
    id: string;
    title: string;
    prompt: string;
}

export interface PromptPresetGroup {
    type: string;
    title: string;
    parentType?: string;
    templates: PromptTemplate[];
}

// ─── Webview Messages ─────────────────────────────────────

export type WebviewOutboundMessage =
    | { type: 'versionInfo'; skill: string; plugin: string; status: string; canRollback: boolean; busy: boolean; root: string }
    | { type: 'assistantMarkdownDelta'; text: string }
    | { type: 'processDelta'; kind: string; title: string; text: string; isError?: boolean }
    | { type: 'chatDelta'; text: string }
    | { type: 'chatComplete'; messageId: string }
    | { type: 'thinkingStart'; label?: string }
    | { type: 'thinkingStop' }
    | { type: 'thinkingDelta'; text: string }
    | { type: 'toolUse'; id: string; name: string; input: unknown }
    | { type: 'toolProgress'; id: string; name: string; content: string; append?: boolean }
    | { type: 'toolResult'; id: string; content: string; isError: boolean }
    | { type: 'statusUpdate'; running: boolean }
    | { type: 'historyLoaded'; messages: ConversationHistoryMessage[] }
    | {
        type: 'permissionRequest';
        id: string;
        permissionType: string;
        title: string;
        patterns: string[];
    }
    | { type: 'resourceUpdate'; state: 'idle' | 'busy' | 'running' | 'error'; text: string }
    | { type: 'planGateUpdate'; state: HardwareWorkflowState; text: string }
    | { type: 'error'; message: string }
    | { type: 'debug'; message: string }
    | { type: 'raw'; line: string }
    | { type: 'clearChat' }
    | { type: 'uiConfig'; inputHeight: number; promptPresets: PromptPresetGroup[] }
    | { type: 'fileList'; files: Array<{ name: string; path: string; category: string }> };

export type WebviewInboundMessage =
    | { type: 'selectSkill' | 'rollbackSkill' | 'checkPluginUpdate' | 'openSkillFolder' }
    | { type: 'chatMessage'; text: string }
    | { type: 'stop' }
    | { type: 'clearChat' }
    | { type: 'ready' }
    | { type: 'listFiles' }
    | { type: 'openKnowledgeBase' }
    | { type: 'openSettings' }
    | { type: 'openKnowledgeEntry'; entryId: string; entryTitle: string }
    | { type: 'saveSettings'; settings: WebviewSettings }
    | { type: 'saveInputHeight'; height: number }
    | { type: 'savePromptPresets'; presets: PromptPresetGroup[] }
    | { type: 'permissionResponse'; id: string; response: 'once' | 'always' | 'reject' }
    | { type: 'panelOpened'; panel: string };

export interface WebviewSettings {
    coordinatorHost: string;
    coordinatorPort: string;
    sshKey: string;
    sshUser: string;
    autoRelease: boolean;
    leaseTtl: string;
    logLevel: string;
}
