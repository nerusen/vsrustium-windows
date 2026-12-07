// A webview panel for the `webview/context` pair of `port/tools/ui-pair` with
// `ARGS=--extensionDevelopmentPath=<this folder>`: a selected textarea in a `data-vscode-context` section, so a right
// click shows the extension's item and Cut, Copy and Paste, which run in the page.
const vscode = require('vscode');

exports.activate = context => {
	context.subscriptions.push(vscode.commands.registerCommand('webviewContextPair.hello', () => vscode.window.showInformationMessage('Hello from the webview menu')));
	const panel = vscode.window.createWebviewPanel('webviewContextPair', 'Context Pair', vscode.ViewColumn.One, { enableScripts: true });
	panel.webview.html = `<!DOCTYPE html>
<html><body data-vscode-context='{"webviewSection": "text", "preventDefaultContextMenuItems": false}'>
<textarea id="text" style="position: absolute; left: 40px; top: 40px; width: 400px; height: 120px; font-size: 20px">hello webview</textarea>
<script>
const text = document.getElementById('text');
// WebKit selects the word under a right click where Chromium keeps the selection: both select all here.
text.addEventListener('contextmenu', () => text.select());
</script>
</body></html>`;
};
