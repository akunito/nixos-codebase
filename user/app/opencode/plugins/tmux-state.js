// OpenCode plugin: the tmux tab-state icons Claude Code gets from its hooks (.claude/hooks/tmux-claude-state.sh —
// hourglass busy, red ! waiting for a permission/question, check done, cleared when the tab is in view), fed from
// OpenCode's plugin hooks and bus events, and the session id in @opencode_session for the resurrect sidecar
// (tmux-claude-panes-save, which retypes `<launcher> -s <id>` after a restore). Needs TMUX_PANE in the environment
// (inherited from the pane's shell; tmux reaches the server from inside opencode-external's bwrap too).
// Subagent sessions also go idle; only a session without parentID marks the pane done.
// OpenCode 2.x format (default export {id, setup}, ctx.event.subscribe, event.data). The plugin runs in the SERVER
// process: every launcher passes --standalone (opencode.nix), else one shared service would carry the TMUX_PANE of
// whichever pane started it.
import { execFile } from "node:child_process";

const HOOK = `${process.env.HOME}/.dotfiles/.claude/hooks/tmux-claude-state.sh`;
const PANE = process.env.TMUX_PANE;

// One at a time: `busy` and `done` fired together must reach the pane in order.
let queue = Promise.resolve();
const run = (file, args) => {
  queue = queue.then(() => new Promise((done) => {
    try {
      const p = execFile(file, args, { timeout: 3000 }, () => done());
      p.stdin?.end("{}");
    } catch { done(); }
  }));
};
const set = (state) => { if (PANE) run(HOOK, [state]); };
const tmuxSet = (...args) => { if (PANE) run("tmux", ["set", "-p", ...args]); };

const TYPES = [
  "session.created", "session.execution.started", "session.execution.succeeded", "session.execution.failed",
  "session.execution.interrupted", "session.idle", "permission.asked", "permission.replied",
];

export default {
  id: "dotfiles.tmux-state",
  setup: async (ctx) => {
    if (!PANE) return;
    // Child (subagent) sessions, from session.created's parentID: a resumed root never shows up there.
    const children = new Set();
    let marked = "";
    // A new process in a pane that ran an older one: no stale icon, no stale id. A resumed session's id is read
    // from the TUI's argv (`-s`) by the sidecar and the restore worker.
    set("start");
    tmuxSet("-u", "-t", PANE, "@opencode_session");

    await ctx.tool.hook("execute.before", (event) => {
      if (!children.has(event.sessionID)) set(event.tool === "question" ? "ask" : "busy");
    });

    const abort = new AbortController();
    (async () => {
      for await (const event of ctx.event.subscribe({ types: TYPES, signal: abort.signal })) {
        const d = event?.data ?? {};
        const id = d.sessionID;
        switch (event?.type) {
          case "session.created": if (d.parentID) children.add(id); break;
          case "session.execution.started":
            if (children.has(id)) break;
            set("busy");
            if (id && id !== marked) { marked = id; tmuxSet("-t", PANE, "@opencode_session", id); }
            break;
          case "permission.asked": set("ask"); break;
          case "permission.replied": set("busy"); break;
          case "session.execution.succeeded":
          case "session.execution.failed":
          case "session.execution.interrupted":
          case "session.idle":
            if (id && !children.has(id)) set("done");
            break;
        }
      }
    })().catch(() => {});
    return () => abort.abort();
  },
};
