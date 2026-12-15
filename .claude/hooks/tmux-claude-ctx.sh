#!/bin/sh
# tmux-claude-ctx.sh — Claude Code status line command (statusLine in user/app/claude-code/claude-code.nix, with userSettings.daneelEnable): puts
# how much of the context is used into the tmux pane option @claude_ctx, which Daneel's bar shows on the current tab (board Main, "ctx 84%"),
# and prints the same as Claude's status line.
# Hooks cannot: none of their inputs has the window's size (code.claude.com/docs/en/hooks, read 2026-12-11); the status line has
# context_window.used_percentage (docs/en/statusline), measured against the auto-compact window where that is on; null early in a session.
# Measured on Claude Code 2.1.337 (2026-12-12): with tui=fullscreen a status line takes its row even when it prints nothing (an empty row
# under the input box); without one there is no row; the inline TUI shows no row for empty output. So it always prints one line: the number,
# else the last one of this pane, else a dash. Runs after every message: one jq, one tmux read, a write only when the number changes; exits 0.
n=$(jq -r '.context_window.used_percentage // empty | floor' 2>/dev/null) || n=
case "$n" in ''|*[!0-9]*) n= ;; esac
[ -z "$n" ] || [ "$n" -le 100 ] || n=100
if [ -n "$TMUX_PANE" ]; then
  was=$(tmux show -pqv -t "$TMUX_PANE" @claude_ctx 2>/dev/null)
  if [ -z "$n" ]; then
    case "$was" in ''|*[!0-9]*) ;; *) n=$was ;; esac
  elif [ "$was" != "$n" ]; then
    tmux set -p -t "$TMUX_PANE" @claude_ctx "$n" 2>/dev/null
  fi
fi
# the bar's colours (nix/tmux/bar.nix of Daneel): dim label, the number in text, yellow from 85 as on the chip (bar.ctx.warn_pct's default)
if [ -z "$n" ]; then
  printf '\033[38;2;148;157;173mctx –\033[0m\n'
elif [ "$n" -ge 85 ]; then
  printf '\033[38;2;148;157;173mctx \033[38;2;230;192;123m%s%%\033[0m\n' "$n"
else
  printf '\033[38;2;148;157;173mctx \033[38;2;201;209;220m%s%%\033[0m\n' "$n"
fi
exit 0
