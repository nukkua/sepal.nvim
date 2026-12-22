// sepal's pi extension: registers sepal's MCP server (lua/sepal/transport/mcp.lua) when pi runs
// under sepal, told by $SEPAL_MCP (its JSON config). Loaded through pi/pi, the wrapper sepal
// points pi-acp's $PI_ACP_PI_COMMAND at; direct tools, not codemode's.

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

export default function (pi: ExtensionAPI) {
	const raw = process.env.SEPAL_MCP;
	if (!raw) return;
	try {
		const server = JSON.parse(raw) as { command: string; args?: string[]; env?: Record<string, string> };
		// pi-acp spawns pi before the session is made, but with the session's cwd: it is the repo
		pi.registerMcpServer("sepal", {
			command: server.command,
			args: [...(server.args ?? []), process.cwd()],
			env: server.env,
			exposure: "direct",
			description: "sepal's repo tools: find_symbol/get_definition find and read a name's definition, outline_file maps a file, search_code greps by function, review_changes finds the uses an edit left behind — cheaper than grepping and reading whole files",
		});
	} catch {
		// a bad SEPAL_MCP: pi runs without the tools, as ever
	}
}
