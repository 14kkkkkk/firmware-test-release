import * as vscode from 'vscode';
import * as path from 'path';
import * as fs from 'fs';
import { execFile } from 'child_process';
import { promisify } from 'util';

const execute = promisify(execFile);
const SELECTION = 'firmwareTestAgent.skillSelection';

export interface SkillVersion {
    tag?: string;
    commit: string;
    root: string;
    snapshot?: string;
    date?: string;
    procedures?: string[];
    cached?: boolean;
}

export interface Selection {
    current: SkillVersion;
    previous?: SkillVersion;
    generation: string;
}

export class VersionManager {
    selection: Selection;
    readonly pluginVersion: string;
    status = '插件更新尚未检查';
    private readonly cache: string;

    constructor(private readonly context: vscode.ExtensionContext, readonly anchor: string) {
        if (!context.storageUri) throw new Error('请先打开测试工作区');
        this.cache = path.join(context.storageUri.fsPath, 'versions');
        this.pluginVersion = context.extension.packageJSON.version;
        let commit = '本地工作区';
        const receipt = path.join(path.dirname(anchor), 'RELEASE.json');
        if (fs.existsSync(receipt)) {
            const data = JSON.parse(fs.readFileSync(receipt, 'utf8'));
            commit = data.sources?.['skills/firmware-test-skill'] || data.original_source_commits?.['skills/firmware-test-skill'] || commit;
        }
        this.selection = context.workspaceState.get<Selection>(SELECTION) || {
            current: { root: anchor, commit }, generation: '',
        };
        this.status = context.workspaceState.get<string>('firmwareTestAgent.pluginCheck') || this.status;
    }

    private async helper<T>(name: string, args: string[]): Promise<T> {
        const result = await execute('python3', [path.join(this.context.extensionUri.fsPath, 'media', name), ...args],
            { timeout: 150_000, maxBuffer: 2 * 1024 * 1024, env: { ...process.env, PYTHONDONTWRITEBYTECODE: '1' } });
        return JSON.parse(result.stdout) as T;
    }

    async list(): Promise<{ versions: SkillVersion[]; error?: string; checkedAt?: string }> {
        return this.helper('skill_channel.py', ['list', '--cache', this.cache]);
    }

    async prepare(entry: SkillVersion): Promise<SkillVersion> {
        if (!entry.tag) {
            if (!fs.existsSync(entry.root)) throw new Error('原工作区已不存在');
            return entry;
        }
        const prepared = await this.helper<SkillVersion>('skill_channel.py',
            ['prepare', '--cache', this.cache, '--anchor', this.anchor, '--tag', entry.tag]);
        if (entry.snapshot && prepared.snapshot !== entry.snapshot) throw new Error('Skill tag 的提交发生变化');
        return prepared;
    }

    async commit(next: Selection): Promise<void> {
        await this.context.workspaceState.update(SELECTION, next);
        this.selection = next;
    }

    label(entry = this.selection.current): string {
        return `${entry.tag || '现有版本'} · ${entry.commit.slice(0, 7)}`;
    }

    async checkPlugin(): Promise<{ update: boolean; path?: string; version: string }> {
        try {
            const info = await this.helper<{ update: boolean; path?: string; version: string; tag: string; checkedAt: string }>(
                'release_channel.py', ['--json', '--cache', path.join(this.cache, 'plugin'), '--installed', this.pluginVersion]);
            this.status = `稳定插件 ${info.tag} · 检查于 ${new Date(info.checkedAt).toLocaleString()}`;
            await this.context.workspaceState.update('firmwareTestAgent.pluginCheck', this.status);
            return info;
        } catch (error) {
            this.status = `更新检查失败，可稍后重试。${this.context.workspaceState.get<string>('firmwareTestAgent.pluginCheck') || '尚无成功检查记录'}`;
            throw error;
        }
    }
}
