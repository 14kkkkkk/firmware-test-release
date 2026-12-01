// Run with: node scripts/check-prompt-presets.js
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('typescript');

async function main() {
 const workspace = fs.mkdtempSync(path.join(os.tmpdir(), 'prompt-presets-'));
 try {
 const source = fs.readFileSync(path.join(__dirname, '../src/config/ConfigManager.ts'), 'utf8');
 const { outputText } = ts.transpileModule(source, {
 compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 },
 });
 const exports = {};
 const vscode = { workspace: {
 getConfiguration: () => ({}),
 workspaceFolders: [{ uri: { fsPath: workspace } }],
 } };
 vm.runInNewContext(outputText, {
 exports,
 require: (name) => name === 'vscode' ? vscode : require(name),
 });
 const root = { type: 'ddr', title: 'DDR 压测', templates: [{ id: 'old', title: '旧模板', prompt: '原文' }] };
 const subtype = { type: 'bandwidth', parentType: 'ddr', title: '带宽测试', templates: [] };
 const manager = new exports.ConfigManager();
 await manager.updatePromptPresets([root, subtype, { ...subtype, type: 'orphan', parentType: 'missing' }]);
 const readback = new exports.ConfigManager().getPromptPresets();
 assert.deepEqual(JSON.parse(JSON.stringify(readback.slice(0,2))), [root, subtype]);
 assert.equal(readback[2].parentType, undefined);
 assert.equal(readback[2].title, subtype.title);
 console.log('Preset persistence check passed');
 } finally {
 fs.rmSync(workspace, { recursive: true, force: true });
 }
}

main().catch((error) => {
 console.error(error);
 process.exitCode =1;
});
