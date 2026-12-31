// sepal's pi extension: registers sepal's MCP server (lua/sepal/transport/mcp.lua) when $SEPAL_MCP
// is set, and appends remaining context/quota (from $SEPAL_LEFT or pi's own context usage) to each
// top-level tool result when $SEPAL_LEFT is set. Loaded through pi/pi, the wrapper sepal points
// pi-acp's $PI_ACP_PI_COMMAND at; direct tools, not codemode's.

import { readFileSync } from "node:fs";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

export default function (pi: ExtensionAPI) {
	const raw = process.env.SEPAL_MCP;
	if (raw) {
		try {
			const server = JSON.parse(raw) as { command: string; args?: string[]; env?: Record<string, string> };
			// pi-acp spawns pi before the session is made, but with the session's cwd: it is the repo
			pi.registerMcpServer("sepal", {
				command: server.command,
				args: [...(server.args ?? []), process.cwd()],
				env: server.env,
				exposure: "direct",
				description: "Repo read tools (cheaper than whole-file reads)",
			});
		} catch {
			// a bad SEPAL_MCP: pi runs without the tools, as ever
		}
	}

	const leftFile = process.env.SEPAL_LEFT;
	if (leftFile) {
		pi.on("tool_result", (event, ctx) => {
			if (event.parentToolCallId) return;
			let line = "";
			try {
				line = readFileSync(leftFile, "utf8").trim();
			} catch {
				// file not written yet; fall back to pi's own context usage below
			}
			if (!line) {
				const u = ctx.getContextUsage();
				if (u && u.tokens != null && u.contextWindow > 0) {
					line = `context: ${Math.max(u.contextWindow - u.tokens, 0)} of ${u.contextWindow} tokens left`;
				}
			}
			if (!line) return;
			return {
				content: [...event.content, { type: "text", text: line }],
				...(event.structuredContent !== undefined ? { structuredContent: event.structuredContent } : {}),
			};
		});
	}
}
