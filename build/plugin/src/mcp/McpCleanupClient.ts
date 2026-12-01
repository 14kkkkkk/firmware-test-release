import { spawn, ChildProcessWithoutNullStreams } from 'child_process';
import * as fs from 'fs';
import * as http from 'http';
import * as https from 'https';
import * as path from 'path';
import { URL } from 'url';

export interface TrackedResource {
    id: string;
    toolName: string;
    identifiers: Record<string, string>;
}

export interface CleanupResult {
    attempted: boolean;
    released: number;
    error?: string;
}

function assertToolCallSucceeded(result: unknown): void {
    const response = result && typeof result === 'object'
        ? result as { isError?: unknown; content?: unknown; structuredContent?: unknown }
        : {};
    const texts = Array.isArray(response.content)
        ? response.content.flatMap((item) =>
            item && typeof item === 'object' && typeof (item as { text?: unknown }).text === 'string'
                ? [(item as { text: string }).text]
                : [],
        )
        : [];
    if (response.isError === true) {
        throw new Error(`MCP tool returned isError=true${texts.length ? `: ${texts.join('\n')}` : ''}`);
    }

    const payloads = [response.structuredContent, ...texts.map((text) => {
        try {
            return JSON.parse(text) as unknown;
        } catch {
            return undefined;
        }
    })];

    const failure = payloads.find((payload): payload is Record<string, unknown> =>
        Boolean(payload) && typeof payload === 'object' && !Array.isArray(payload) &&
        (payload as Record<string, unknown>).success === false,
    );
    if (failure) {
        const message = failure.message || failure.error;
        throw new Error(typeof message === 'string' && message ? message : 'MCP tool returned success=false');
    }
}

interface McpServerConfig {
    type?: string;
    url?: string;
    command?: string;
    args?: string[];
    env?: Record<string, string>;
    cwd?: string;
}

interface PendingRequest {
    resolve: (value: unknown) => void;
    reject: (error: Error) => void;
    timer: NodeJS.Timeout;
}

export class McpCleanupClient {
    async releaseResources(repoRoot: string, resources: TrackedResource[]): Promise<CleanupResult> {
        const pending = resources.filter((resource) => Object.keys(resource.identifiers).length > 0);
        if (pending.length === 0) {
            return { attempted: false, released: 0 };
        }

        const configPath = path.join(repoRoot, '.mcp.json');
        if (!fs.existsSync(configPath)) {
            return { attempted: false, released: 0, error: '.mcp.json not found' };
        }

        const servers = this.readServers(configPath);
        if (servers.length === 0) {
            return { attempted: false, released: 0, error: 'No MCP servers configured' };
        }

        let lastError = '';
        for (const server of servers) {
            try {
                const released = server.url
                    ? await this.releaseWithSseServer(server, pending)
                    : await this.releaseWithStdioServer(repoRoot, server, pending);
                if (released > 0) {
                    return { attempted: true, released };
                }
            } catch (err) {
                lastError = err instanceof Error ? err.message : String(err);
            }
        }

        return { attempted: true, released: 0, error: lastError || 'No release-capable MCP tool found' };
    }

    private readServers(configPath: string): McpServerConfig[] {
        const parsed = JSON.parse(fs.readFileSync(configPath, 'utf-8')) as { mcpServers?: Record<string, McpServerConfig> };
        return Object.values(parsed.mcpServers || {}).filter((server) => Boolean(server.url || server.command));
    }

    private async releaseWithSseServer(server: McpServerConfig, resources: TrackedResource[]): Promise<number> {
        const rpc = new SseMcpRpc(server.url || '');
        try {
            await rpc.connect();
            await rpc.request('initialize', {
                protocolVersion: '2024-11-05',
                capabilities: {},
                clientInfo: { name: 'firmware-test-agent-vscode', version: '2.0.0' },
            });
            await rpc.notify('notifications/initialized', {});

            let released = 0;
            for (const resource of resources) {
                assertToolCallSucceeded(await rpc.request('tools/call', {
                    name: 'release_board_farm_resource',
                    arguments: this.releaseArguments(resource),
                }));
                released++;
            }
            return released;
        } finally {
            rpc.close();
        }
    }

    private async releaseWithStdioServer(repoRoot: string, server: McpServerConfig, resources: TrackedResource[]): Promise<number> {
        const proc = spawn(server.command || '', server.args || [], {
            cwd: server.cwd ? path.resolve(repoRoot, server.cwd) : repoRoot,
            env: { ...process.env, ...(server.env || {}) },
        });
        const rpc = new StdioMcpRpc(proc);

        try {
            await rpc.request('initialize', {
                protocolVersion: '2024-11-05',
                capabilities: {},
                clientInfo: { name: 'firmware-test-agent-vscode', version: '2.0.0' },
            });
            rpc.notify('notifications/initialized', {});

            const listed = await rpc.request('tools/list', {});
            const tools = ((listed as { tools?: Array<{ name: string }> }).tools || []);
            const releaseTool = tools.find((tool) => /(release|cleanup|free|unreserve|return).*?(resource|lease|board|device|dut)|^(release|cleanup|free|unreserve|return)/i.test(tool.name));
            if (!releaseTool) return 0;

            let released = 0;
            for (const resource of resources) {
                assertToolCallSucceeded(await rpc.request('tools/call', {
                    name: releaseTool.name,
                    arguments: this.releaseArguments(resource),
                }));
                released++;
            }
            return released;
        } finally {
            rpc.close();
        }
    }

    private releaseArguments(resource: TrackedResource): Record<string, unknown> {
        const identifiers = resource.identifiers;
        const token = identifiers.reservation_token || identifiers.token || identifiers._reservation_token || identifiers.leaseId || identifiers.lease_id;
        if (token) return { token };

        const requesterId = identifiers.requester_id || identifiers.requesterId;
        const tagValue = identifiers.board_farm_tags || identifiers.board || identifiers.dut || identifiers.device || identifiers.deviceId || identifiers.device_id || identifiers.boardId || identifiers.board_id;
        if (requesterId && tagValue && String(identifiers.selector_unique || '').toLowerCase() !== 'false') {
            return { requester_id: requesterId, selector: { tags: String(tagValue).split(',').filter(Boolean) } };
        }

        return { ...identifiers, toolName: resource.toolName };
    }
}

class SseMcpRpc {
    private endpointUrl = '';
    private nextId = 1;
    private pending = new Map<number, PendingRequest>();
    private sseRequest?: http.ClientRequest;
    private timeoutMs = 5000;

    constructor(private sseUrl: string) {}

    connect(): Promise<void> {
        return new Promise((resolve, reject) => {
            const url = new URL(this.sseUrl);
            const client = url.protocol === 'https:' ? https : http;
            let eventType = 'message';
            let dataLines: string[] = [];
            let buffer = '';

            const timer = setTimeout(() => {
                reject(new Error('MCP SSE endpoint timed out'));
                this.close();
            }, this.timeoutMs);

            this.sseRequest = client.request(url, {
                method: 'GET',
                headers: {
                    Accept: 'text/event-stream',
                    'Cache-Control': 'no-cache',
                },
            }, (res) => {
                res.setEncoding('utf-8');
                res.on('data', (chunk: string) => {
                    buffer += chunk;
                    const lines = buffer.split(/\r?\n/);
                    buffer = lines.pop() || '';
                    for (const line of lines) {
                        if (!line) {
                            if (eventType === 'endpoint' && dataLines.length > 0) {
                                clearTimeout(timer);
                                this.endpointUrl = new URL(dataLines.join('\n'), this.sseUrl).toString();
                                resolve();
                            } else if (dataLines.length > 0) {
                                this.handleSseMessage(dataLines.join('\n'));
                            }
                            eventType = 'message';
                            dataLines = [];
                            continue;
                        }
                        if (line.startsWith(':')) continue;
                        const idx = line.indexOf(':');
                        const field = idx >= 0 ? line.slice(0, idx) : line;
                        const value = idx >= 0 ? line.slice(idx + 1).trimStart() : '';
                        if (field === 'event') eventType = value || 'message';
                        if (field === 'data') dataLines.push(value);
                    }
                });
                res.on('error', reject);
            });
            this.sseRequest.on('error', reject);
            this.sseRequest.end();
        });
    }

    request(method: string, params: unknown): Promise<unknown> {
        const id = this.nextId++;
        return new Promise((resolve, reject) => {
            const timer = setTimeout(() => {
                this.pending.delete(id);
                reject(new Error(`MCP request timed out: ${method}`));
            }, this.timeoutMs);
            this.pending.set(id, { resolve, reject, timer });
            void this.postJson({ jsonrpc: '2.0', id, method, params }).catch((err) => {
                clearTimeout(timer);
                this.pending.delete(id);
                reject(err);
            });
        });
    }

    async notify(method: string, params: unknown): Promise<void> {
        await this.postJson({ jsonrpc: '2.0', method, params });
    }

    close(): void {
        this.sseRequest?.destroy();
        this.rejectAll(new Error('MCP SSE client closed'));
    }

    private postJson(payload: unknown): Promise<void> {
        if (!this.endpointUrl) return Promise.reject(new Error('MCP endpoint not initialized'));
        return new Promise((resolve, reject) => {
            const body = Buffer.from(JSON.stringify(payload), 'utf-8');
            const url = new URL(this.endpointUrl);
            const client = url.protocol === 'https:' ? https : http;
            const req = client.request(url, {
                method: 'POST',
                headers: {
                    'Content-Type': 'application/json',
                    Accept: 'application/json',
                    'Content-Length': body.length,
                },
            }, (res) => {
                res.resume();
                res.on('end', () => {
                    if ((res.statusCode || 500) >= 400) {
                        reject(new Error(`MCP POST failed: HTTP ${res.statusCode}`));
                    } else {
                        resolve();
                    }
                });
            });
            req.on('error', reject);
            req.write(body);
            req.end();
        });
    }

    private handleSseMessage(data: string): void {
        let message: { id?: number; result?: unknown; error?: { message?: string } };
        try {
            message = JSON.parse(data);
        } catch {
            return;
        }
        if (typeof message.id !== 'number') return;
        const pending = this.pending.get(message.id);
        if (!pending) return;
        clearTimeout(pending.timer);
        this.pending.delete(message.id);
        if (message.error) {
            pending.reject(new Error(message.error.message || 'MCP request failed'));
        } else {
            pending.resolve(message.result);
        }
    }

    private rejectAll(error: Error): void {
        for (const [id, pending] of this.pending) {
            clearTimeout(pending.timer);
            pending.reject(error);
            this.pending.delete(id);
        }
    }
}

class StdioMcpRpc {
    private nextId = 1;
    private buffer = Buffer.alloc(0);
    private pending = new Map<number, PendingRequest>();

    constructor(private proc: ChildProcessWithoutNullStreams) {
        this.proc.stdout.on('data', (chunk: Buffer) => this.onData(chunk));
        this.proc.on('error', (err) => this.rejectAll(err));
        this.proc.on('close', () => this.rejectAll(new Error('MCP server closed')));
    }

    request(method: string, params: unknown): Promise<unknown> {
        const id = this.nextId++;
        this.send({ jsonrpc: '2.0', id, method, params });
        return new Promise((resolve, reject) => {
            const timer = setTimeout(() => {
                this.pending.delete(id);
                reject(new Error(`MCP request timed out: ${method}`));
            }, 5000);
            this.pending.set(id, { resolve, reject, timer });
        });
    }

    notify(method: string, params: unknown): void {
        this.send({ jsonrpc: '2.0', method, params });
    }

    close(): void {
        this.proc.kill('SIGTERM');
        this.rejectAll(new Error('MCP client closed'));
    }

    private send(message: unknown): void {
        const body = Buffer.from(JSON.stringify(message), 'utf-8');
        this.proc.stdin.write(`Content-Length: ${body.length}\r\n\r\n`);
        this.proc.stdin.write(body);
    }

    private onData(chunk: Buffer): void {
        this.buffer = Buffer.concat([this.buffer, chunk]);
        while (true) {
            const headerEnd = this.buffer.indexOf('\r\n\r\n');
            if (headerEnd < 0) return;

            const header = this.buffer.slice(0, headerEnd).toString('utf-8');
            const match = header.match(/Content-Length:\s*(\d+)/i);
            if (!match) {
                this.buffer = Buffer.alloc(0);
                return;
            }

            const length = Number(match[1]);
            const bodyStart = headerEnd + 4;
            const bodyEnd = bodyStart + length;
            if (this.buffer.length < bodyEnd) return;

            const body = this.buffer.slice(bodyStart, bodyEnd).toString('utf-8');
            this.buffer = this.buffer.slice(bodyEnd);
            this.handleMessage(JSON.parse(body));
        }
    }

    private handleMessage(message: { id?: number; result?: unknown; error?: { message?: string } }): void {
        if (typeof message.id !== 'number') return;
        const pending = this.pending.get(message.id);
        if (!pending) return;
        clearTimeout(pending.timer);
        this.pending.delete(message.id);
        if (message.error) {
            pending.reject(new Error(message.error.message || 'MCP request failed'));
        } else {
            pending.resolve(message.result);
        }
    }

    private rejectAll(error: Error): void {
        for (const [id, pending] of this.pending) {
            clearTimeout(pending.timer);
            pending.reject(error);
            this.pending.delete(id);
        }
    }
}
