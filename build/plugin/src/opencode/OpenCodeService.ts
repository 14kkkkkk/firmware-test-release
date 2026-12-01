import { spawn, ChildProcess } from 'child_process';
import * as fs from 'fs';

export interface OpenCodeClient {
    session: {
        create(options: unknown): Promise<unknown>;
        get(options: unknown): Promise<unknown>;
        promptAsync(options: unknown): Promise<unknown>;
        abort(options: unknown): Promise<unknown>;
        messages(options: unknown): Promise<unknown>;
    };
    event: {
        subscribe(options: unknown): Promise<{ stream: AsyncIterable<unknown> }>;
    };
    postSessionIdPermissionsPermissionId(options: unknown): Promise<unknown>;
}

interface OpenCodeSdk {
    createOpencode(options: unknown): Promise<{
        server: { url: string; close(): void };
    }>;
    createOpencodeClient(options: unknown): OpenCodeClient;
}

export interface OpenCodeServiceLike {
    getClient(): Promise<OpenCodeClient>;
    dispose(): void;
}

export interface OpenCodeServiceOptions {
    mode: 'managed' | 'external';
    cliPath: string;
    serverUrl: string;
    hostname?: string;
    port?: number;
    startupTimeoutMs?: number;
    config?: Record<string, unknown>;
}

export class OpenCodeService implements OpenCodeServiceLike {
    private client: OpenCodeClient | null = null;
    private startup: Promise<OpenCodeClient> | null = null;
    private ownedServer: { close(): void } | null = null;
    private customProcess: ChildProcess | null = null;
    private disposed = false;

    constructor(
        private readonly options: OpenCodeServiceOptions,
        private readonly loadSdk: () => Promise<OpenCodeSdk> = async () => {
            return await import('@opencode-ai/sdk') as unknown as OpenCodeSdk;
        },
    ) {}

    getClient(): Promise<OpenCodeClient> {
        if (this.disposed) {
            return Promise.reject(new Error('OpenCode service has been disposed'));
        }
        if (this.client) {
            return Promise.resolve(this.client);
        }
        if (!this.startup) {
            this.startup = this.start().catch((error) => {
                this.startup = null;
                throw error;
            });
        }
        return this.startup;
    }

    dispose(): void {
        this.disposed = true;
        this.closeOwnedResources();
        this.client = null;
        this.startup = null;
    }

    private async start(): Promise<OpenCodeClient> {
        const sdk = await this.loadSdk();
        let baseUrl: string;

        try {
            if (this.options.mode === 'external') {
                baseUrl = this.validateServerUrl(this.options.serverUrl);
            } else if (this.options.cliPath === 'opencode') {
                const instance = await sdk.createOpencode({
                    hostname: this.options.hostname || '127.0.0.1',
                    port: this.options.port ?? 0,
                    timeout: this.options.startupTimeoutMs ?? 15_000,
                    config: this.options.config || {},
                });
                this.ownedServer = instance.server;
                baseUrl = instance.server.url;
            } else {
                baseUrl = await this.startConfiguredExecutable();
            }

            const client = sdk.createOpencodeClient({
                baseUrl,
                throwOnError: true,
            });
            const response = await fetch(`${baseUrl}/global/health`);
            if (!response.ok) {
                throw new Error(`OpenCode server health check failed with HTTP ${response.status}`);
            }
            const data = await response.json() as { healthy: boolean; version: string };
            if (!data.healthy) {
                throw new Error('OpenCode server health check failed');
            }
            if (this.disposed) {
                throw new Error('OpenCode service was disposed during startup');
            }
            this.client = client;
            return client;
        } catch (error) {
            this.closeOwnedResources();
            throw error;
        }
    }

    private closeOwnedResources(): void {
        const server = this.ownedServer;
        this.ownedServer = null;
        try {
            server?.close();
        } catch {
            // Cleanup remains best-effort during shutdown and startup failure.
        }
        if (this.customProcess) {
            this.customProcess.kill('SIGTERM');
            this.customProcess = null;
        }
    }

    private startConfiguredExecutable(): Promise<string> {
        const cliPath = this.options.cliPath.trim();
        if (!cliPath) {
            return Promise.reject(new Error('OpenCode CLI path is empty'));
        }
        if (this.isAbsolutePath(cliPath) && !fs.existsSync(cliPath)) {
            return Promise.reject(new Error(`OpenCode CLI not found: ${cliPath}`));
        }

        const hostname = this.options.hostname || '127.0.0.1';
        const port = this.options.port ?? 0;
        const timeoutMs = this.options.startupTimeoutMs ?? 15_000;
        const proc = spawn(cliPath, ['serve', `--hostname=${hostname}`, `--port=${port}`], {
            env: {
                ...process.env,
                OPENCODE_CONFIG_CONTENT: JSON.stringify(this.options.config || {}),
            },
            stdio: ['ignore', 'pipe', 'pipe'],
        });
        this.customProcess = proc;

        return new Promise((resolve, reject) => {
            let output = '';
            let settled = false;
            const finishWithError = (error: Error) => {
                if (settled) return;
                settled = true;
                clearTimeout(timeout);
                proc.kill('SIGTERM');
                this.customProcess = null;
                reject(error);
            };
            const inspect = (chunk: Buffer) => {
                if (settled) return;
                output = (output + chunk.toString()).slice(-8_192);
                const match = output.match(/opencode server listening[^\n]*\bon\s+(https?:\/\/[^\s]+)/);
                if (!match) return;
                settled = true;
                clearTimeout(timeout);
                resolve(match[1]);
            };
            const timeout = setTimeout(() => {
                finishWithError(new Error(`Timed out waiting for OpenCode server after ${timeoutMs}ms`));
            }, timeoutMs);

            proc.stdout?.on('data', inspect);
            proc.stderr?.on('data', inspect);
            proc.once('error', (error) => finishWithError(error));
            proc.once('exit', (code) => {
                if (!settled) {
                    finishWithError(new Error(`OpenCode server exited before startup (code ${code ?? 'unknown'})`));
                }
            });
        });
    }

    private validateServerUrl(value: string): string {
        let url: URL;
        try {
            url = new URL(value);
        } catch {
            throw new Error(`Invalid OpenCode server URL: ${value}`);
        }
        if (url.protocol !== 'http:' && url.protocol !== 'https:') {
            throw new Error('OpenCode server URL must use HTTP or HTTPS');
        }
        return url.toString().replace(/\/$/, '');
    }

    private isAbsolutePath(value: string): boolean {
        return /^(?:[A-Za-z]:[\\/]|\/)/.test(value);
    }
}
