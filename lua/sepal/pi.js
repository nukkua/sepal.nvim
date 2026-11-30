// sepal's Pi extension: Pi's events as Claude Code-shaped hook JSON lines in $SEPAL_EVENTS,
// and a read-only tool gate for tasks that must not change your repo.
const fs = require("node:fs");

module.exports = function (pi) {
  // a fusion sidekick shares this extension: its events are not the task's (the gate still applies)
  const eventsFile = process.env.PI_DEVIN_FUSION_CHILD === "1" ? undefined : process.env.SEPAL_EVENTS;
  const readOnly = process.env.SEPAL_READONLY === "1";

  function emit(obj) {
    if (!eventsFile) return;
    try {
      fs.appendFileSync(eventsFile, JSON.stringify(obj) + "\n");
    } catch {}
  }

  function modelName(m) {
    if (!m || !m.id) return undefined;
    return m.provider ? `${m.provider}/${m.id}` : m.id;
  }

  function emitUsage(ctx) {
    const u = ctx && ctx.getContextUsage ? ctx.getContextUsage() : undefined;
    if (!u || typeof u.tokens !== "number" || u.tokens <= 0) return;
    const cw = typeof u.contextWindow === "number" && u.contextWindow > 0 ? u.contextWindow : undefined;
    emit({ context_window: { current_usage: { input_tokens: u.tokens }, context_window_size: cw } });
  }

  function lastAssistantText(ctx) {
    const branch = ctx && ctx.sessionManager && ctx.sessionManager.getBranch ? ctx.sessionManager.getBranch() : [];
    for (let i = branch.length - 1; i >= 0; i--) {
      const entry = branch[i];
      if (entry.type === "message" && entry.message && entry.message.role === "user") break;
      if (entry.type !== "message" || !entry.message || entry.message.role !== "assistant") continue;
      if (typeof entry.message.content === "string" && entry.message.content.trim()) return entry.message.content;
      if (Array.isArray(entry.message.content)) {
        const parts = [];
        for (const b of entry.message.content) {
          if (b && b.type === "text" && typeof b.text === "string" && b.text.length > 0) parts.push(b.text);
        }
        if (parts.length > 0) return parts.join("\n");
      }
    }
    return undefined;
  }

  let askedInTool = false;

  pi.on("session_start", (_event, ctx) => {
    const sessionId = ctx.sessionManager && (ctx.sessionManager.getSessionFile?.() || ctx.sessionManager.getSessionId?.());
    emit({ hook_event_name: "SessionStart", session_id: sessionId || undefined, model: modelName(ctx.model) });
    emitUsage(ctx);
  });

  pi.on("model_select", (event) => {
    const m = modelName(event && event.model);
    if (m) emit({ hook_event_name: "SessionStart", model: m });
  });

  pi.on("tool_execution_start", (event) => {
    if (event.toolName === "ask_user_question") {
      askedInTool = true;
      const q = event.args?.question || event.args?.questions?.[0]?.question;
      emit({ hook_event_name: "Notification", message: q ? `asks: ${q}` : "Pi has a question for you" });
      return;
    }
    emit({ hook_event_name: "PreToolUse", tool_name: event.toolName, tool_input: event.args });
  });

  pi.on("tool_execution_end", (event) => {
    if (event.toolName === "ask_user_question") askedInTool = false;
  });

  pi.on("ui_prompt_start", (event) => {
    if (askedInTool) return;
    emit({ hook_event_name: "Notification", message: (event && event.title) || "Pi needs your input" });
  });

  pi.on("turn_end", (_event, ctx) => {
    emitUsage(ctx);
  });

  pi.on("agent_settled", (event, ctx) => {
    emitUsage(ctx);
    const sessionId = ctx.sessionManager && (ctx.sessionManager.getSessionFile?.() || ctx.sessionManager.getSessionId?.());
    emit({ hook_event_name: "Stop", session_id: sessionId || undefined, aborted: Boolean(event && event.aborted),
      last_assistant_message: lastAssistantText(ctx) });
  });

  if (readOnly) {
    const READONLY_GIT = /^\s*git\s+(status|diff|log|show)(\s|$)/;
    const SHELL_META = /[;&|><`\n\r]|\$\(/;
    const GIT_OUTPUT = /\s(?:--output(?:=|\s|$)|-o(?:\s|$))/;
    pi.on("tool_call", (event) => {
      if (event.toolName === "edit" || event.toolName === "write") {
        return { block: true, reason: "read-only mode: file edits are not allowed" };
      }
      if (event.toolName === "bash" || event.toolName === "powershell") {
        const cmd = String(event.input?.command ?? "");
        if (!READONLY_GIT.test(cmd) || SHELL_META.test(cmd) || GIT_OUTPUT.test(cmd)) {
          return { block: true, reason: "read-only mode: only git status/diff/log/show commands are allowed" };
        }
      }
      if (pi.getAllTools) {
        const tool = pi.getAllTools().find((t) => t.name === event.toolName);
        if (tool && tool.annotations && !tool.annotations.readOnlyHint && tool.annotations.destructiveHint === true) {
          return { block: true, reason: "read-only mode: destructive tools are not allowed" };
        }
      }
    });
  }
};
