/**
 * The VS Code wrapper: start `lye` over stdio and let it answer.
 *
 * Everything the editor shows comes from the server, so this file only decides which documents
 * to attach to, which executable to run, and what to say when it cannot start.
 */

import * as fs from "node:fs";
import * as path from "node:path";
import * as vscode from "vscode";
import {
    LanguageClient,
    LanguageClientOptions,
    ServerOptions,
    TransportKind,
} from "vscode-languageclient/node";

let client: LanguageClient | undefined;

/** `lye` with no arguments serves the protocol on stdio; a path argument would run a check. */
function serverOptions(command: string): ServerOptions {
    return { command, args: [], transport: TransportKind.stdio };
}

function clientOptions(): LanguageClientOptions {
    const selector = [
        { scheme: "file", language: "lua" },
        { scheme: "untitled", language: "lua" },
    ];
    return { documentSelector: selector };
}

/**
 * The server this extension ships with, when it was packaged for this platform. A VSIX built for
 * one target carries that target's binary in `server/`; the universal VSIX carries none.
 */
function bundledServer(context: vscode.ExtensionContext): string | undefined {
    const name = process.platform === "win32" ? "lye.exe" : "lye";
    const candidate = context.asAbsolutePath(path.join("server", name));
    if (!fs.existsSync(candidate)) return undefined;
    if (process.platform !== "win32") {
        // VS Code unpacks an extension without keeping the executable bit.
        try {
            fs.accessSync(candidate, fs.constants.X_OK);
        } catch {
            fs.chmodSync(candidate, 0o755);
        }
    }
    return candidate;
}

/** The setting wins, then the bundled server, then `lye` on `PATH`. */
function serverCommand(context: vscode.ExtensionContext): string {
    const configured = vscode.workspace
        .getConfiguration("lye")
        .get<string>("serverPath", "")
        .trim();
    if (configured !== "") return configured;
    return bundledServer(context) ?? "lye";
}

async function start(context: vscode.ExtensionContext): Promise<void> {
    const command = serverCommand(context);
    client = new LanguageClient(
        "lye",
        "lye",
        serverOptions(command),
        clientOptions(),
    );
    // The client appends its own arguments, so what actually runs is not the command alone. A
    // start failure is otherwise reported without ever showing the command line that failed.
    client.outputChannel.appendLine(`lye: starting ${command}`);

    try {
        await client.start();
    } catch (error) {
        const message = error instanceof Error ? error.message : String(error);
        client = undefined;
        // Without a bundled server the usual cause is that lye is not installed, and the server's
        // own error is the only thing that says which path it looked for.
        const choice = await vscode.window.showErrorMessage(
            `lye could not start ${command}: ${message}`,
            "Set the path",
            "Install instructions",
        );
        if (choice === "Set the path") {
            await vscode.commands.executeCommand(
                "workbench.action.openSettings",
                "lye.serverPath",
            );
        } else if (choice === "Install instructions") {
            await vscode.env.openExternal(
                vscode.Uri.parse("https://github.com/lye-org/lye#install"),
            );
        }
    }
}

async function stop(): Promise<void> {
    const running = client;
    client = undefined;
    if (running) await running.stop();
}

export async function activate(
    context: vscode.ExtensionContext,
): Promise<void> {
    context.subscriptions.push(
        vscode.workspace.onDidChangeConfiguration(async (event) => {
            if (!event.affectsConfiguration("lye.serverPath")) return;
            await stop();
            await start(context);
        }),
        vscode.commands.registerCommand("lye.restartServer", async () => {
            await stop();
            await start(context);
        }),
    );
    await start(context);
}

export async function deactivate(): Promise<void> {
    await stop();
}
