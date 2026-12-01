#!/usr/bin/env node

const { spawnSync } = require('child_process');
const fs = require('fs');
const path = require('path');

const rootDir = path.resolve(__dirname, '..');
const packageJsonPath = path.join(rootDir, 'package.json');
const useShell = process.platform === 'win32';

function fail(message) {
    console.error(`[install-local] ${message}`);
    process.exit(1);
}

function run(command, args) {
    const display = `${command} ${args.join(' ')}`;
    console.log(`\n$ ${display}`);
    const result = spawnSync(command, args, {
        cwd: rootDir,
        stdio: 'inherit',
        shell: useShell,
    });

    if (result.error) {
        fail(`Failed to run "${display}": ${result.error.message}`);
    }
    if (result.status !== 0) {
        fail(`Command failed: ${display}`);
    }
}

function commandExists(command) {
    const result = spawnSync(command, ['--version'], {
        cwd: rootDir,
        stdio: 'ignore',
        shell: useShell,
    });

    return !result.error && result.status === 0;
}

function findNewestVsix() {
    const files = fs.readdirSync(rootDir)
        .filter((file) => /^firmware-test-agent-.*\.vsix$/.test(file))
        .map((file) => {
            const fullPath = path.join(rootDir, file);
            return {
                file,
                fullPath,
                mtimeMs: fs.statSync(fullPath).mtimeMs,
            };
        })
        .sort((a, b) => b.mtimeMs - a.mtimeMs);

    return files[0]?.fullPath;
}

if (!fs.existsSync(packageJsonPath)) {
    fail('package.json not found. Please run this command from the repository root.');
}

if (!commandExists('npm')) {
    fail('npm command not found. Please install Node.js/npm before running the installer.');
}

if (!commandExists('code')) {
    fail('code command not found. Please install or enable the VS Code command-line launcher.');
}

console.log('[install-local] Building and installing Firmware Test Agent from this repository.');

run('npm', ['ci']); // npm ci
run('npm', ['run', 'compile']); // npm run compile
run('npx', ['vsce', 'package', '--no-yarn']); // npx vsce package --no-yarn

const vsixPath = findNewestVsix(); // firmware-test-agent-*.vsix
if (!vsixPath) {
    fail('No firmware-test-agent-*.vsix file found after packaging.');
}

run('code', ['--install-extension', vsixPath]); // code --install-extension

console.log('\n[install-local] Installation finished. Reload or restart VS Code to use the extension.');
