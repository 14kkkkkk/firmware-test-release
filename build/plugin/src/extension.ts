import * as vscode from 'vscode';
import { WebviewProvider } from './webview/WebviewProvider';
import { ConfigManager } from './config/ConfigManager';

export function activate(context: vscode.ExtensionContext) {
    const configManager = new ConfigManager();
    const provider = new WebviewProvider(context.extensionUri, configManager, context.workspaceState, context);

    context.subscriptions.push(
        provider,
        vscode.window.registerWebviewViewProvider('firmwareTestAgent.mainView', provider),
        vscode.commands.registerCommand('firmwareTestAgent.openChat', () => {
            vscode.commands.executeCommand('firmwareTestAgent.mainView.focus');
        }),
    );
}

export function deactivate() {}
