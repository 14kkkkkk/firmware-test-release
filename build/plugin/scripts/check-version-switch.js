const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('typescript');

const messages = [];
let choice;
let failReady = false;
class Runtime {
    constructor(options) { this.root = options.repoRoot; this.disposed = false; }
    isRunning() { return false; }
    async ready() { if (failReady) throw new Error('startup failed'); }
    dispose() { this.disposed = true; }
}
const vscode = {
    workspace: { isTrusted: true },
    window: {
        showQuickPick: async entries => entries.find(x => x.entry.tag === choice),
        showErrorMessage: value => messages.push(value),
        showWarningMessage: value => messages.push(value),
        showInformationMessage: async () => undefined,
    },
};
const deps = {
    vscode,
    '../config/ConfigManager': {},
    '../versions/VersionManager': {},
    '../mcp/McpCleanupClient': { McpCleanupClient: class {} },
    '../opencode/OpenCodeConfigAdapter': { buildOpenCodeConfig: () => ({ config: {}, warnings: [] }) },
    '../opencode/OpenCodeService': { OpenCodeService: class {} },
    '../opencode/OpenCodeRuntime': { OpenCodeRuntime: Runtime },
};
const source = fs.readFileSync(path.join(__dirname, '../src/webview/WebviewProvider.ts'), 'utf8');
const exportsObject = {};
vm.runInNewContext(ts.transpileModule(source, {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 },
}).outputText, { exports: exportsObject, require: name => deps[name] || require(name), setInterval, clearInterval });

async function main() {
    const state = new Map();
    const config = new Proxy({}, { get: () => () => '/legacy' });
    const provider = new exportsObject.WebviewProvider({}, config, {
        get: key => state.get(key), update: async (key, value) => state.set(key, value),
    });
    provider.view = { webview: { postMessage: msg => messages.push(msg) } };
    const legacy = provider.runtime;
    const old = { root: '/cache/old', tag: 'v0.3', commit: 'a'.repeat(40) };
    const next = { root: '/cache/new', tag: 'v0.4', commit: 'b'.repeat(40) };
    provider.versions = {
        selection: { current: old, generation: '' },
        list: async () => ({ versions: [old, next] }),
        prepare: async entry => entry,
        commit: async function (selection) { this.selection = selection; state.set('selection', selection); },
        label: function () { return this.selection.current.tag; },
    };
    provider.pendingPlanText = 'confirmed old plan';
    provider.workflowState = 'awaiting_confirmation';
    choice = 'v0.4';
    failReady = true;
    await provider.selectSkill();
    assert.equal(provider.runtime, legacy);
    assert.equal(provider.pendingPlanText, 'confirmed old plan');
    assert.equal(provider.versions.selection.current, old);
    assert.equal(legacy.disposed, false);
    failReady = false;
    provider.activeResources.set('lease', { identifiers: { token: '1' } });
    await provider.selectSkill();
    assert.equal(provider.versions.selection.current, old);
    provider.activeResources.clear();
    provider.cleanupInFlight = true;
    await provider.selectSkill();
    assert.equal(provider.versions.selection.current, old);
    provider.cleanupInFlight = false;
    provider.operationInFlight = true;
    await provider.selectSkill();
    assert.equal(provider.versions.selection.current, old);
    provider.operationInFlight = false;
    await provider.selectSkill();
    assert.equal(provider.runtime.root, next.root);
    assert.equal(provider.runtimeRoot, next.root);
    assert.equal(provider.pendingPlanText, '');
    assert.equal(provider.workflowState, 'idle');
    assert.equal(legacy.disposed, true);
    assert.equal(state.get('selection').current, next);
    assert.notEqual(provider.stateKey('session'), 'session');
    await provider.selectSkill(true);
    assert.equal(provider.runtime.root, old.root);
    assert.equal(provider.versions.selection.previous, next);
    // Generic completion never proves a hardware lease was released.
    provider.activeResources.set('lease', { id: 'lease', identifiers: { token: '1' } });
    provider.handleAgentEvent({ type: 'done', reason: 'idle' });
    assert.equal(provider.activeResources.size, 1);
    assert.equal(provider.isResourceRequest('release_board_farm_resource', {}), false);
    provider.handleToolUseProgress('release', 'release_board_farm_resource', { token: '1' });
    provider.handleToolResultProgress('release', '{"success":false}', false);
    assert.equal(provider.activeResources.size, 1);
    provider.handleToolResultProgress('release', '{"success":true}', false);
    assert.equal(provider.activeResources.size, 0);
    provider.restoreTrackedResources([{ id: 'unknown', toolName: 'reserve', identifiers: {} }]);
    assert.equal(provider.activeResources.size, 1);
    assert.ok(messages.some(msg => msg.type === 'clearChat'));
    provider.activeResources.clear();
    provider.versions.prepare = async () => { await provider.handleStop(); return old; };
    let launched = false;
    provider.runtime.run = async () => { launched = true; };
    provider.runtimeRoot = __dirname;
    await provider.handleChatMessage('run hardware test');
    assert.equal(launched, false);
    assert.equal(provider.operationInFlight, false);
    assert.equal(provider.extractResourceIdentifiers('{"reservation_token":"fixture"}').reservation_token, 'fixture');
    const directory = fs.mkdtempSync(path.join(require('node:os').tmpdir(), 'release-evidence-'));
    try {
        provider.runtimeRoot = directory;
        provider.runStartedAt = Date.now() - 1000;
        fs.mkdirSync(path.join(directory, 'tmp'));
        const request = path.join(directory, 'tmp/release-request.json');
        fs.writeFileSync(request, '{"token":"fixture"}');
        provider.activeResources.set('fixture', { identifiers: { reservation_token: 'fixture' } });
        provider.activeResources.set('other', { identifiers: { token: 'other' } });
        fs.writeFileSync(path.join(directory, 'tmp/progress.jsonl'), JSON.stringify({
            phase: 'release', status: 'success', timestamp: new Date().toISOString(), release_request: request,
        }) + '\n');
        provider.reconcileReleaseEvidence();
        assert.equal(provider.activeResources.has('fixture'), false);
        assert.equal(provider.activeResources.has('other'), true);
    } finally { fs.rmSync(directory, { recursive: true, force: true }); }
    provider.dispose();
    console.log('Version switching checks passed (failure, leases, cleanup, startup, rollback, plan invalidation)');
}
main().catch(error => { console.error(error); process.exit(1); });
