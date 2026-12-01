import * as fs from 'fs';
import * as path from 'path';

export type PermissionProfile = 'interactive' | 'allowAll';

export interface OpenCodeConfigResult {
    config: Record<string, unknown>;
    warnings: string[];
}

export function buildOpenCodeConfig(repoRoot: string, profile: PermissionProfile): OpenCodeConfigResult {
    const config: Record<string, unknown> = {
        autoupdate: false,
        share: 'disabled',
        agent: {
            plan: {
                tools: {
                    '*': false,
                    read: true,
                    glob: true,
                    grep: true,
                },
                permission: {
                    edit: 'deny',
                    bash: 'deny',
                    webfetch: 'deny',
                    doom_loop: 'deny',
                    external_directory: 'deny',
                },
            },
        },
        permission: profile === 'allowAll' ? 'allow' : {
            read: 'allow',
            glob: 'allow',
            grep: 'allow',
            lsp: 'allow',
            skill: 'allow',
            edit: 'ask',
            bash: 'ask',
            task: 'ask',
            webfetch: 'ask',
            websearch: 'ask',
            external_directory: 'ask',
            doom_loop: 'ask',
        },
    };
    const warnings: string[] = [];

    if (hasNativeOpenCodeConfig(repoRoot)) {
        return { config, warnings };
    }

    const legacyPath = path.join(repoRoot, '.mcp.json');
    if (!fs.existsSync(legacyPath)) {
        return { config, warnings };
    }

    let legacy: unknown;
    try {
        legacy = JSON.parse(fs.readFileSync(legacyPath, 'utf-8'));
    } catch {
        warnings.push('无法解析旧 .mcp.json，已跳过 MCP 兼容配置。');
        return { config, warnings };
    }

    const root = asRecord(legacy);
    const servers = asRecord(root.mcpServers);
    const converted: Record<string, unknown> = {};
    for (const [name, rawServer] of Object.entries(servers)) {
        const server = asRecord(rawServer);
        const url = typeof server.url === 'string' ? server.url.trim() : '';
        if (url) {
            const remote: Record<string, unknown> = {
                type: 'remote',
                url,
                enabled: server.disabled !== true,
            };
            const headers = stringRecord(server.headers);
            if (Object.keys(headers).length > 0) remote.headers = headers;
            converted[name] = remote;
            continue;
        }

        const command = typeof server.command === 'string' ? server.command.trim() : '';
        if (!command) {
            warnings.push(`旧 MCP 配置 ${name} 缺少 command 或 url，已跳过。`);
            continue;
        }
        const args = Array.isArray(server.args)
            ? server.args.filter((item): item is string => typeof item === 'string')
            : [];
        const local: Record<string, unknown> = {
            type: 'local',
            command: [command, ...args],
            enabled: server.disabled !== true,
        };
        const environment = stringRecord(server.env);
        if (Object.keys(environment).length > 0) local.environment = environment;
        converted[name] = local;
    }

    if (Object.keys(converted).length > 0) {
        config.mcp = converted;
    }
    return { config, warnings };
}

function hasNativeOpenCodeConfig(repoRoot: string): boolean {
    return ['opencode.json', 'opencode.jsonc']
        .some((file) => fs.existsSync(path.join(repoRoot, file)));
}

function asRecord(value: unknown): Record<string, unknown> {
    return value && typeof value === 'object' && !Array.isArray(value)
        ? value as Record<string, unknown>
        : {};
}

function stringRecord(value: unknown): Record<string, string> {
    const record = asRecord(value);
    return Object.fromEntries(
        Object.entries(record)
            .filter((entry): entry is [string, string] => typeof entry[1] === 'string'),
    );
}
