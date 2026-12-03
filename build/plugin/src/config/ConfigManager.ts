import * as vscode from 'vscode';
import * as fs from 'fs';
import * as path from 'path';
import type { PromptPresetGroup } from '../types';
import type { PermissionProfile } from '../opencode/OpenCodeConfigAdapter';

const PROMPT_PRESET_FILE = 'firmware-test-agent-prompt-presets.json';

const DEFAULT_PROMPT_PRESETS: PromptPresetGroup[] = [
    {
        type: 'ddr',
        title: 'DDR 压测',
        templates: [
            {
                id: 'ddr-d3000-multi-board-multi-task',
                title: 'D3000多机多任务',
                prompt: [
                    '多机多任务模式DDR测试，一共需要两台板卡，一共完成三项工作。',
                    '逻辑板卡 ID 使用 board-A 和 board-B，',
                    '一台板卡tag为d3000，raspberry_pi，memory:ddr4',
                    '另一台板卡tag为d3000，raspberry_pi',
                    'board-A 分配一个任务(task-01)，board-B分配两个任务(task-02，task-03)。',
                    '分配策略使用默认值。',
                    '',
                    '在上电以后需要从板子给出的日志中获取到关键字"input dmm freq[800]:"后输入"800"，然后获取到关键字"reset tRFCmin(ps)[550000]:"后输入"550000"，然后进入登陆页面开始测试。',
                    '测试范围是全部node；Affinity方式我们接下来确定；串行执行方式；结果指标是Triad；输出产物（原始日志、JSON 汇总、图表）。',
                    '每轮测试覆盖一个node的所有核，生成报告时绘制到一张图中。测试轮数与node个数一致。',
                    '每轮测试中，affinity的绑定方式如下：依次完成该node内的前一个core、前4个core、前8个core。',
                    '每个node的测试结果绘制到独立的一张图中，而非所有测试结果汇总到一张图中。',
                    'node拓扑文件是@ddr_testfile/node-topology.json',
                    '需要更新固件：@firmware/d3000_ddr4.bin.'
                ].join('\n')
            },
            {
                id: 'ddr-d3000-stream',
                title: 'D3000 DDR Stream',
                prompt: [
                    '做ddr stream测试，测试范围是全部node；串行执行方式；',
                    '结果指标是Triad；输出产物（原始日志、JSON 汇总、图表）。',
                    '每轮测试覆盖一个node的所有核，生成报告时绘制到一张图中。',
                    'affinity的绑定方式如下：依次完成该node内的前一个core、前4个core、前8个core。',
                    '每个node的测试结果绘制到独立的一张图中，而非所有测试结果汇总到一张图中，x轴的值是OMP_NUM_THREADS。',
                    'node拓扑文件是./ddr_testfile/node-topology.json',
                    '需要更新固件：./firmware/d3000.bin'
                ].join('\n')
            },
            {
                id: 'ddr-single-board',
                title: '单机 DDR 测试',
                prompt: [
                    '申请用树莓派对一块d3000板子做DDR 测试。',
                    '测试范围是全部node；Affinity方式我们接下来确定；串行执行方式；结果指标是Triad；输出产物（原始日志、JSON 汇总、图表）。',
                    '每轮测试覆盖一个node的所有核，生成报告时绘制到一张图中。测试轮数与node个数一致。',
                    '每轮测试中，affinity的绑定方式如下：依次完成该node内的前一个core、前4个core、前8个core。',
                    '每个node的测试结果绘制到独立的一张图中，而非所有测试结果汇总到一张图中。',
                    'node拓扑文件是@ddr_testfile/node-topology.json',
                    '需要更新固件：@firmware/d3000.bin.'
                ].join('\n')
            },
            {
                id: 'single-board-multi-task-ddr',
                title: 'D3000 DDR4 参数步进',
                prompt: [
                    '申请一台板卡tag为d3000，raspberry_pi，ddr4，做ddr stream测试。',
                    '其中有一个参数值x每次步进100，x范围为[600,800]。',
                    '具体任务为在每次上电以后需要从板子给出的日志中获取到关键字"input dmm freq[800]:"后输入"x"，然后获取到关键字"reset tRFCmin(ps)[550000]:"后输入"550000"，然后进入登陆页面开始测试，单次测试结束后重启继续测试不同x。',
                    '测试范围是全部node；Affinity方式我们接下来确定；串行执行方式；结果指标是Triad；输出产物（原始日志、JSON 汇总、图表）。',
                    '每轮测试覆盖一个node的所有核，生成报告时绘制到一张图中。测试轮数与node个数一致。',
                    '每轮测试中，affinity的绑定方式如下：依次完成该node内的前一个core、前4个core、前8个core。',
                    '每个node的测试结果绘制到独立的一张图中，而非所有测试结果汇总到一张图中。',
                    'node拓扑文件是@ddr_testfile/node-topology.json',
                    '需要更新固件：@firmware/d3000_ddr4.bin.'
                ].join('\n')
            },
        ],
    },
    {
        type: 'reboot',
        title: '重启测试',
        templates: [
            {
                id: 'reboot-single-task',
                title: '单机单任务',
                prompt: '重启测试，烧录固件: @firmware/d3000.bin ，测试1轮，每轮超时时间2分钟',
            },
        ],
    },
];

export class ConfigManager {
    private config: vscode.WorkspaceConfiguration;

    constructor() {
        this.config = vscode.workspace.getConfiguration('firmwareTestAgent');
    }

    getOpenCodeCliPath(): string {
        return this.config.get('opencode.cliPath', 'opencode').trim() || 'opencode';
    }

    getOpenCodeServerMode(): 'managed' | 'external' {
        return this.config.get<'managed' | 'external'>('opencode.serverMode', 'managed');
    }

    getOpenCodeServerUrl(): string {
        return this.config.get('opencode.serverUrl', 'http://127.0.0.1:4096').trim();
    }

    getOpenCodeModel(): string {
        return this.config.get('opencode.model', '').trim();
    }

    getOpenCodeAgent(): string {
        return this.config.get('opencode.agent', 'build').trim();
    }

    getOpenCodePermissionProfile(): PermissionProfile {
        return this.config.get<PermissionProfile>('opencode.permissionProfile', 'interactive');
    }

    getOpenCodeStartupTimeout(): number {
        return this.clampNumber(this.config.get('opencode.startupTimeout', 15_000), 1_000, 120_000, 15_000);
    }

    getOpenCodeRequestTimeout(): number {
        return this.clampNumber(this.config.get('opencode.requestTimeout', 2_700_000), 10_000, 7_200_000, 2_700_000);
    }

    getRepoRoot(): string {
        const workspaceFolders = vscode.workspace.workspaceFolders;
        if (workspaceFolders?.length) {
            const workspaceRoot = workspaceFolders[0].uri.fsPath;
            return this.findAgentWorkspaceRoot(workspaceRoot) || workspaceRoot;
        }
        return process.cwd();
    }

    getWorkspaceRoot(): string {
        const workspaceFolders = vscode.workspace.workspaceFolders;
        if (workspaceFolders?.length) {
            return workspaceFolders[0].uri.fsPath;
        }
        return process.cwd();
    }

    getInputHeight(): number {
        return this.clampInputHeight(this.config.get('ui.inputHeight', 96));
    }

    async updateInputHeight(height: number): Promise<void> {
        await this.config.update('ui.inputHeight', this.clampInputHeight(height), true);
    }

    getPromptPresets(): PromptPresetGroup[] {
        const normalized = this.normalizePromptPresets(this.readPromptPresetFile());
        return normalized.length > 0 ? normalized : this.cloneDefaultPromptPresets();
    }

    ensurePromptPresetFile(): void {
        const filePath = this.getPromptPresetFilePath();
        if (fs.existsSync(filePath)) {
            return;
        }
        fs.mkdirSync(path.dirname(filePath), { recursive: true });
        fs.writeFileSync(filePath, `${JSON.stringify(this.cloneDefaultPromptPresets(), null, 2)}\n`);
    }

    async updatePromptPresets(presets: PromptPresetGroup[]): Promise<void> {
        const filePath = this.getPromptPresetFilePath();
        fs.mkdirSync(path.dirname(filePath), { recursive: true });
        fs.writeFileSync(filePath, `${JSON.stringify(this.normalizePromptPresets(presets), null, 2)}\n`);
    }

    private clampInputHeight(height: number): number {
        if (!Number.isFinite(height)) {
            return 96;
        }
        return Math.max(56, Math.min(480, Math.round(height)));
    }

    private clampNumber(value: number, min: number, max: number, fallback: number): number {
        if (!Number.isFinite(value)) return fallback;
        return Math.max(min, Math.min(max, Math.round(value)));
    }

    private cloneDefaultPromptPresets(): PromptPresetGroup[] {
        return DEFAULT_PROMPT_PRESETS.map((group) => ({
            type: group.type,
            title: group.title,
            templates: group.templates.map((template) => ({ ...template })),
        }));
    }

    private normalizePromptPresets(value: unknown): PromptPresetGroup[] {
        if (!Array.isArray(value)) {
            return [];
        }

        const groups = value
            .map((group): PromptPresetGroup | null => {
                if (!group || typeof group !== 'object') return null;
                const raw = group as Record<string, unknown>;
                const type = typeof raw.type === 'string' ? raw.type.trim() : '';
                const title = typeof raw.title === 'string' ? raw.title.trim() : '';
                const parentType = typeof raw.parentType === 'string' ? raw.parentType.trim() : '';
                const templates = Array.isArray(raw.templates) ? raw.templates : [];
                if (!type || !title) return null;
                return {
                    type,
                    title,
                    ...(parentType ? { parentType } : {}),
                    templates: templates
                        .map((template): PromptPresetGroup['templates'][number] | null => {
                            if (!template || typeof template !== 'object') return null;
                            const item = template as Record<string, unknown>;
                            const id = typeof item.id === 'string' ? item.id.trim() : '';
                            const templateTitle = typeof item.title === 'string' ? item.title.trim() : '';
                            const prompt = typeof item.prompt === 'string' ? item.prompt : '';
                            if (!id || !templateTitle || !prompt.trim()) return null;
                            return { id, title: templateTitle, prompt };
                        })
                        .filter((template): template is PromptPresetGroup['templates'][number] => Boolean(template)),
                };
            })
            .filter((group): group is PromptPresetGroup => Boolean(group));
        const roots = new Set(groups.filter((group) => !group.parentType).map((group) => group.type));
        for (const group of groups) {
            if (group.parentType && !roots.has(group.parentType)) delete group.parentType;
        }
        return groups;
    }

    private getPromptPresetFilePath(): string {
        return path.join(this.getWorkspaceRoot(), '.vscode', PROMPT_PRESET_FILE);
    }

    private readPromptPresetFile(): unknown {
        const filePath = this.getPromptPresetFilePath();
        if (!fs.existsSync(filePath)) {
            return undefined;
        }

        try {
            return JSON.parse(fs.readFileSync(filePath, 'utf-8'));
        } catch {
            return undefined;
        }
    }

    private findAgentWorkspaceRoot(workspaceRoot: string): string | undefined {
        if (this.hasAgentConfig(workspaceRoot)) {
            return workspaceRoot;
        }

        const skillsWorkspace = path.join(workspaceRoot, 'firmware-agent-skills');
        if (this.hasAgentConfig(skillsWorkspace)) {
            return skillsWorkspace;
        }

        return undefined;
    }

    private hasAgentConfig(directory: string): boolean {
        return ['opencode.json', 'opencode.jsonc', '.mcp.json', 'opencode.json.example']
            .some((file) => fs.existsSync(path.join(directory, file)));
    }
}
