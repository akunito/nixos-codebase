{ config, pkgs, lib, systemSettings, userSettings, ... }:

let
  stylixActive = (systemSettings.stylixEnable == true && (userSettings.wm != "plasma6" || (systemSettings.enableSwayForDESK or false) == true));
  # AINF-620: Plasma homes get the same status bar from the theme's base16 yaml (stylix does not work under Plasma 6).
  plasmaThemeActive = !stylixActive && (userSettings.terminalThemePlasmaEnable or false);
  palette = if stylixActive then config.lib.stylix.colors else import ../../../lib/base16-palette.nix { inherit lib; theme = userSettings.theme; };
  # Clipboard command differs between macOS (pbcopy) and Linux (wl-copy)
  clipboardCmd = if pkgs.stdenv.hostPlatform.isDarwin
    then "pbcopy"
    else "${pkgs.wl-clipboard}/bin/wl-copy";

  # ssh-smart script: reads hosts from .ssh/config and provides interactive selection
  ssh-smart = pkgs.writeShellScriptBin "ssh-smart" ''
    #!/usr/bin/env bash
    # ssh-smart: Interactive SSH host selection from .ssh/config
    
    SSH_CONFIG="''${SSH_CONFIG:-$HOME/.ssh/config}"
    
    if [ ! -f "$SSH_CONFIG" ]; then
      echo "Error: SSH config file not found at $SSH_CONFIG" >&2
      exit 1
    fi
    
    # Extract Host entries from .ssh/config (ignoring wildcards and comments)
    # This regex matches "Host" followed by a hostname (not starting with * or ?)
    HOSTS=$(grep -E "^[[:space:]]*Host[[:space:]]+[^*?]" "$SSH_CONFIG" | \
            sed -E 's/^[[:space:]]*Host[[:space:]]+//' | \
            grep -v "^[[:space:]]*$" | \
            sort -u)
    
    if [ -z "$HOSTS" ]; then
      echo "No hosts found in $SSH_CONFIG" >&2
      exit 1
    fi
    
    # Use fzf if available, otherwise use a simple selection
    if command -v fzf >/dev/null 2>&1; then
      SELECTED=$(echo "$HOSTS" | fzf --height=40% --border --prompt="SSH to: ")
    else
      # Simple numbered selection
      echo "Available hosts:"
      echo "$HOSTS" | nl -w2 -s'. '
      echo ""
      read -p "Select host number: " SELECTION
      SELECTED=$(echo "$HOSTS" | sed -n "''${SELECTION}p")
    fi
    
    if [ -z "$SELECTED" ]; then
      echo "No host selected. Exiting." >&2
      exit 1
    fi
    
    # Connect via SSH
    exec ssh "$SELECTED" "$@"
  '';
  
  # ssh-smart-tmux: wrapper that opens ssh-smart in a new pane for interactive selection
  ssh-smart-tmux = pkgs.writeShellScriptBin "ssh-smart-tmux" ''
    #!/usr/bin/env bash
    # Wrapper to run ssh-smart in a new tmux pane for interactive selection
    ${pkgs.tmux}/bin/tmux new-window -a -n "ssh-smart" "${ssh-smart}/bin/ssh-smart"
  '';

  # Prevent duplicate resurrect saves in the same second (avoids broken 'last' symlink)
  tmux-resurrect-save-wrapper = pkgs.writeShellScriptBin "tmux-resurrect-save-wrapper" ''
    #!/usr/bin/env bash
    set -euo pipefail

    TMUX_SAVE="${pkgs.tmuxPlugins.resurrect}/share/tmux-plugins/resurrect/scripts/save.sh"
    TMUX_BIN="${pkgs.tmux}/bin/tmux"
    DATE="${pkgs.coreutils}/bin/date"
    CAT="${pkgs.coreutils}/bin/cat"
    ECHO="${pkgs.coreutils}/bin/echo"
    GREP="${pkgs.gnugrep}/bin/grep"
    FLOCK="${pkgs.util-linux}/bin/flock"
    READLINK="${pkgs.coreutils}/bin/readlink"
    LN="${pkgs.coreutils}/bin/ln"
    RM="${pkgs.coreutils}/bin/rm"
    LS="${pkgs.coreutils}/bin/ls"
    BASENAME="${pkgs.coreutils}/bin/basename"

    STAT="${pkgs.coreutils}/bin/stat"
    MKDIR="${pkgs.coreutils}/bin/mkdir"
    SED="${pkgs.gnused}/bin/sed"

    # Runtime files carry the socket name so a sandbox server (tmux -L sbx) never blocks the live one.
    sock="$(''${TMUX:+$BASENAME "''${TMUX%%,*}"})"; sock="''${sock:-default}"
    LOCK_DIR="''${XDG_RUNTIME_DIR:-/tmp}"
    LOCK_FILE="$LOCK_DIR/tmux-resurrect-save.$sock.lock"
    STATE_FILE="$LOCK_DIR/tmux-resurrect-save.$sock.last"
    SHUTDOWN_MARK="$LOCK_DIR/tmux-shutdown-save.$sock"
    LOG_DIR="''${XDG_CACHE_HOME:-$HOME/.cache}/tmux"; $MKDIR -p "$LOG_DIR" 2>/dev/null || true
    LOG="$LOG_DIR/resurrect-save.log"
    log() { printf '%s %s\n' "$($DATE +"%F %T")" "$*" >>"$LOG" 2>/dev/null || true; }

    # @resurrect-dir (sandbox tests set it); same ~/$HOME expansion as resurrect's helpers.sh.
    RES_DIR="$($TMUX_BIN show-options -gqv @resurrect-dir 2>/dev/null || true)"
    RES_DIR="$(printf '%s' "''${RES_DIR:-$HOME/.tmux/resurrect}" | $SED "s,\$HOME,$HOME,g; s,\~,$HOME,g")"
    RES_LAST="$RES_DIR/last"

    exec 9>"$LOCK_FILE"
    # ExecStop passes TMUX_SAVE_WAIT: the shutdown save waits for a running timer save instead of being skipped
    # by -n (then the only save left was one made against a dying server).
    if [ -n "''${TMUX_SAVE_WAIT:-}" ]; then
      $FLOCK -w "$TMUX_SAVE_WAIT" 9 || { log "skip: lock busy at shutdown"; exit 0; }
    elif ! $FLOCK -n 9; then
      exit 0
    fi

    now0="$($DATE +%s)"
    # After the ExecStop save nothing may touch 'last' while the server tears down (marker removed by ExecStartPre).
    if [ -f "$SHUTDOWN_MARK" ] && [ "$(( now0 - $($STAT -c %Y "$SHUTDOWN_MARK") ))" -lt 120 ]; then
      log "skip: shutdown save $(( now0 - $($STAT -c %Y "$SHUTDOWN_MARK") ))s ago"; exit 0
    fi
    # restore.sh is rebuilding panes (set by the pre-restore-all hook, cleared by the resume worker): a save now
    # would capture half a layout and a sidecar with only the already-resumed panes. restore.sh's new-window etc.
    # fire the layout hooks, and the 90 s grace below ends as soon as the client-attached wrapper sets
    # @resurrect-restored (2 s into the boot restore, measured 2026-10-16).
    restoring="$($TMUX_BIN show-options -gqv @resurrect-restoring 2>/dev/null || true)"
    if [ -n "$restoring" ] && [ "$restoring" -gt 0 ] 2>/dev/null && [ "$(( now0 - restoring ))" -lt 300 ]; then
      log "skip: restore in progress"; exit 0
    fi

    # Don't save during the boot restore race. A save that fires while resurrect is
    # still rebuilding panes can capture 'pane' lines without the matching 'window'
    # (layout) lines. Such a file restores as even splits instead of the saved 2x2
    # layout, because restore_window_properties has no '^window' lines to apply via
    # select-layout. Skip until restore has completed (@resurrect-restored=1) or the
    # server has been up past a short grace window.
    restored="$($TMUX_BIN show-options -gqv @resurrect-restored 2>/dev/null || true)"
    if [ "$restored" != "1" ]; then
      start="$($TMUX_BIN display-message -p -F '#{start_time}' 2>/dev/null || true)"
      now0="$($DATE +%s)"
      if [ -n "$start" ] && [ "$start" -gt 0 ] 2>/dev/null; then
        if [ "$(( now0 - start ))" -lt 90 ]; then
          exit 0
        fi
      fi
    fi

    # Avoid overwriting 'last' with an empty save
    sessions="$($TMUX_BIN list-sessions -F '#S' 2>/dev/null || true)"
    if [ -z "$sessions" ]; then
      # Seen 2026-10-21 13:03:53: the pane scopes had been SIGHUPed before ExecStop ran, the shells were dead and
      # tmux had destroyed every session, so the shutdown save had nothing to save (fixed by the scope drop-in below).
      [ -n "''${TMUX_SAVE_WAIT:-}" ] && log "skip: no sessions at shutdown"
      exit 0
    fi
    non_bootstrap="$(printf '%s\n' "$sessions" | $GREP -v '^__bootstrap$' || true)"
    if [ -z "$non_bootstrap" ]; then
      exit 0
    fi

    now="$($DATE +%s)"
    if [ -f "$STATE_FILE" ]; then
      last="$($CAT "$STATE_FILE" 2>/dev/null || true)"
      if [ -n "$last" ] && [ "$now" -le "$last" ]; then
        exit 0
      fi
    fi

    $ECHO "$now" > "$STATE_FILE"

    prev_target="$($READLINK "$RES_LAST" 2>/dev/null || true)"
    prev_panes=0
    if [ -n "$prev_target" ] && [ -f "$RES_DIR/$prev_target" ]; then
      prev_panes="$($GREP -cE '^pane' "$RES_DIR/$prev_target" 2>/dev/null || true)"; prev_panes="''${prev_panes:-0}"
    fi
    server_age=999999
    srv_start="$($TMUX_BIN display-message -p -F '#{start_time}' 2>/dev/null || true)"
    if [ -n "$srv_start" ] && [ "$srv_start" -gt 0 ] 2>/dev/null; then server_age=$(( now0 - srv_start )); fi

    rc=0
    "$TMUX_SAVE" "$@" || rc=$?

    # Validate the freshly written save. A real session always produces at least one
    # 'window' (layout) line. A save with zero window lines is degraded:
    #   * panes but no windows  -> restores as even splits (mid-restore snapshot), or
    #   * no panes at all        -> an 8-byte 'state'-only file (a save/teardown race
    #                               where the session vanished mid-dump).
    # Either one, left as 'last', restores broken or blank. So if the new save has no
    # window lines, discard it and repoint 'last' at the most recent save that DOES
    # have window lines (not just the immediate previous one, in case it was already
    # clobbered by an earlier degraded save).
    new_target="$($READLINK "$RES_LAST" 2>/dev/null || true)"
    if [ -n "$new_target" ] && [ -f "$RES_DIR/$new_target" ]; then
      # NOTE: 'grep -c' PRINTS the count (0) on no match AND exits 1, so the old
      # idiom `grep -c ... || echo 0` produced the two-line string "0\n0", making
      # the `[ "$wins" -eq 0 ]` test error out ("integer expression expected").
      # As an `if` condition that error read as false, so this rollback NEVER ran
      # and degraded saves (even-splits or empty) survived as 'last'. Use `|| true`
      # (grep already prints the count) and default empty -> 0.
      wins="$($GREP -cE '^window' "$RES_DIR/$new_target" 2>/dev/null || true)"
      wins="''${wins:-0}"
      # A boot that never restored (terminal launcher created a fresh 1-window session) must not replace the
      # previous day's 19-pane save: server younger than 10 min + fewer than half the panes → keep the old one.
      panes="$($GREP -cE '^pane' "$RES_DIR/$new_target" 2>/dev/null || true)"; panes="''${panes:-0}"
      young_small=0
      if [ "$server_age" -lt 600 ] && [ "$prev_panes" -gt 0 ] && [ "$(( panes * 2 ))" -lt "$prev_panes" ] \
         && [ "$new_target" != "$prev_target" ] && [ -f "$RES_DIR/$prev_target" ]; then
        young_small=1
        log "refuse: server ''${server_age}s old, $panes panes vs $prev_panes in $prev_target; keeping $prev_target"
      fi
      if [ "$wins" -eq 0 ] || [ "$young_small" = 1 ]; then
        good=""
        if [ "$young_small" = 1 ]; then
          good="$RES_DIR/$prev_target"
        else
          for f in $($LS -t "$RES_DIR"/tmux_resurrect_*.txt 2>/dev/null); do
            [ "$f" = "$RES_DIR/$new_target" ] && continue
            fw="$($GREP -cE '^window' "$f" 2>/dev/null || true)"
            fw="''${fw:-0}"
            if [ "$fw" -gt 0 ]; then
              good="$f"
              break
            fi
          done
        fi
        if [ -n "$good" ]; then
          $LN -sfn "$($BASENAME "$good")" "$RES_LAST"
          $RM -f "$RES_DIR/$new_target" "$RES_DIR/$new_target.claude"
        fi
      fi
    fi

    # Sidecars whose save is gone (resurrect's 30-day prune, rollbacks above).
    for f in "$RES_DIR"/tmux_resurrect_*.txt.claude; do
      [ -e "$f" ] || continue
      [ -f "''${f%.claude}" ] || $RM -f "$f"
    done

    exit $rc
  '';

  # Restore once per server start, triggered on first client attach
  tmux-resurrect-restore-wrapper = pkgs.writeShellScriptBin "tmux-resurrect-restore-wrapper" ''
    #!/usr/bin/env bash
    set -euo pipefail

    TMUX_BIN="${pkgs.tmux}/bin/tmux"
    DATE="${pkgs.coreutils}/bin/date"
    MKDIR="${pkgs.coreutils}/bin/mkdir"
    TAIL="${pkgs.coreutils}/bin/tail"

    LOG_DIR="''${XDG_CACHE_HOME:-$HOME/.cache}/tmux"
    LOG_FILE="$LOG_DIR/resurrect-restore.log"
    $MKDIR -p "$LOG_DIR" >/dev/null 2>&1 || true

    log() {
      printf '%s %s\n' "$($DATE +"%F %T")" "$*" >>"$LOG_FILE"
    }

    RESTORED="$($TMUX_BIN show-options -gqv @resurrect-restored 2>/dev/null || true)"
    if [ "$RESTORED" = "1" ]; then
      log "skip: already restored"
      exit 0
    fi

    BOOTSTRAP="__bootstrap"
    sessions="$($TMUX_BIN list-sessions -F '#S' 2>/dev/null || true)"
    if [ -n "$sessions" ] && [ "$sessions" != "$BOOTSTRAP" ]; then
      log "skip: sessions already present [$sessions]"
      $TMUX_BIN set -g @resurrect-restored 1
      exit 0
    fi

    RESTORE_SCRIPT="$($TMUX_BIN show-options -gqv @resurrect-restore-script-path 2>/dev/null || true)"
    if [ -z "$RESTORE_SCRIPT" ]; then
      log "restore script not set"
      exit 0
    fi

    log "running restore script $RESTORE_SCRIPT"
    if "$RESTORE_SCRIPT" >>"$LOG_FILE" 2>&1; then
      log "restore script ok"
    else
      log "restore script failed exit=$?"
    fi

    $TMUX_BIN set -g @resurrect-restored 1

    if $TMUX_BIN has-session -t kitty 2>/dev/null; then
      log "switch to kitty"
      $TMUX_BIN switch-client -t kitty || true
    else
      sessions="$($TMUX_BIN list-sessions -F '#S' 2>/dev/null || true)"
      if [ -n "$sessions" ]; then
        target="$(printf '%s\n' "$sessions" | $TAIL -n 1)"
        log "switch to last session=$target"
        $TMUX_BIN switch-client -t "$target" || true
      fi
    fi

    if $TMUX_BIN has-session -t "$BOOTSTRAP" 2>/dev/null; then
      log "kill bootstrap session"
      $TMUX_BIN kill-session -t "$BOOTSTRAP" || true
    fi
  '';

  # Wraps the tab pills onto extra status lines and stores each window's line in @row (status-format[1..4] show
  # the windows whose @row matches; line 0 is the margin above the bar or, with 3 rows, a pill row). tmux caps status
  # at 5 lines, so 1-2 rows get margin + a blank line between rows, 3 rows get the blank lines only, 4 rows neither.
  # Pill width = "I:" + name cut at 15 (+…) + 2 caps + 1 separator; #{w:} is display width (#{n:} counts bytes).
  # Runs from hooks on window link/unlink/rename (auto-rename fires window-renamed), client attach/resize, and
  # from the #() in status-format[0] every status-interval.
  tmux-status-rows = pkgs.writeShellScript "tmux-status-rows" ''
    T=${pkgs.tmux}/bin/tmux
    $T list-clients -F '#{client_session} #{client_width}' 2>/dev/null | while read -r s w; do
      ids=() w15=() w11=() curs=()
      while read -r i a b cur; do
        ids+=("$i") w15+=("$((a + 3))") w11+=("$((b + 3))") curs+=("$cur")
      done < <($T list-windows -t "$s" -F '#{window_index} #{w:#{?#{&&:#{@claude},#{m/r:^(claude|opencode|bwrap)$,#{pane_current_command}}},xx,#{?#{m/r:^(zsh|bash|fish|sh|claude|opencode|bwrap)$,#{pane_current_command}},,xx}}#{window_index}:#{=/15/…:window_name}} #{w:#{?#{&&:#{@claude},#{m/r:^(claude|opencode|bwrap)$,#{pane_current_command}}},xx,#{?#{m/r:^(zsh|bash|fish|sh|claude|opencode|bwrap)$,#{pane_current_command}},,xx}}#{window_index}:#{=/11/…:window_name}} #{@row}')
      layout() {
        nrows=1; x=0; rows=()
        local pw; for pw in "$@"; do
          if (( x > 0 && x + pw > w + 1 && nrows < 4 )); then nrows=$((nrows + 1)); x=0; fi
          x=$((x + pw)); rows+=("$nrows")
        done
      }
      # Names cut at 15; when that needs more than 2 rows and 11 fits in 2 (@dense, read by the pill formats), use 11:
      # 2 rows keep both the top margin and the blank line between rows, 3 rows cannot (tmux caps status at 5 lines).
      layout "''${w15[@]}"; dense=0
      if (( nrows > 2 )); then
        layout "''${w11[@]}"
        if (( nrows <= 2 )); then dense=1; else layout "''${w15[@]}"; fi
      fi
      [ "$($T show -qv -t "$s" @dense)" = "$dense" ] || $T set -q -t "$s" @dense "$dense"
      # Line of each pill row within tmux's 5 status lines: 1 row → margin + line 1; 2 rows → margin, 1, gap, 3;
      # 3 rows → 0, 2, 4 (gaps between all rows, no top margin — both do not fit); 4 rows → margin + 1-4, no gaps.
      case $nrows in 1) total=2 ;; 2) total=4 ;; *) total=5 ;; esac
      for k in "''${!ids[@]}"; do
        line=''${rows[k]}
        case $nrows in 2) line=$((line * 2 - 1)) ;; 3) line=$(((line - 1) * 2)) ;; esac
        [ "''${curs[k]}" = "$line" ] || $T set -wq -t "$s:''${ids[k]}" @row "$line"
      done
      [ "$($T show -qv -t "$s" status)" = "$total" ] || $T set -q -t "$s" status "$total"
    done
  '';

  # ---- Daneel (its module through user/app/daneel/daneel.nix, AINF-663): the state of the agents of every machine in the bar, `prefix g` = its panel ----
  daneelEnable = userSettings.daneelEnable or false;
  # The bar, the tab menu and the tab drag are Daneel's (nix/tmux/ of its repository), through its module, imported only with the flag.
  # What takes them back out of a running server stays here, so that a machine with the flag off needs nothing of Daneel; they are
  # constants, and tests/tmux-daneel.nix checks that they are still the module's own (undrag, unaway, stockMenu).
  daneelBar = (lib.optionalAttrs daneelEnable (config.programs.daneel.tmux.bar { save = tmux-resurrect-save-debounced; })) // daneelUndo;
  daneelUndo = {
    undrag = map (k: "unbind -q -n ${k}") [ "SecondClick1Status" "TripleClick1Status" ] ++ [ "unbind -q -a -T daneel-drag" ]
      ++ map (n: "set -gu @daneel_drag_${n}") [ "current" "ghost" "tab" "finish" ]
      ++ map (v: "set-environment -gu DND_${v}") (lib.stringToCharacters "SIBCRMWXDYLPONTZKUHAEQVGJF" ++ [ "SE" "SK" "SM" "ST" "SG" "FK" "FS" "FB" "FM" "FT" "FC" ]) ++ [ "set-hook -gu 'client-detached[11]'" ] ++ [ "set-environment -gu DANEEL_PRESSED" "set-environment -gu DANEEL_RENAMING" "set-environment -gu DANEEL_RENAMER" ]
      ++ [ "set-environment -gu DANEEL_TAB" "set -gu @daneel_rows" "set -gu @daneel_rows_at" "set -gu @daneel_tab_state" "set -gu @daneel_tab_hidden" "set -gu @daneel_state" "set -gu @daneel_panel_cmd" "set -gu @daneel_palette_cmd" "unbind -q -n MouseDown3StatusDefault" "unbind -q -n MouseUp3Status" "unbind -q -n MouseUp3StatusDefault" "set -gu @daneel_paper" "set -gu @daneel_rpaper" "set -gu @daneel_tab_pulsed" "set -gu @daneel_tab" "set -gu @daneel_arrow_l" "set -gu @daneel_arrow_r" ];
    unaway = [ "set-hook -gu 'client-focus-out[11]'" "set-hook -gu 'client-focus-in[11]'" ];
    # tmux's own (3.7b, list-keys): nothing in tmux puts a key back
    stockMenu = ''bind -n MouseDown3Status display-menu -T "#[align=centre]#{window_index}:#{window_name}" -t = -x W -y W "#{?#{>:#{session_windows},1},,-}Swap Left" l { swap-window -t :-1 } "#{?#{>:#{session_windows},1},,-}Swap Right" r { swap-window -t :+1 } "#{?pane_marked_set,,-}Swap Marked" s { swap-window } "" Kill X { kill-window } Respawn R { respawn-window -k } "#{?pane_marked,Unmark,Mark}" m { select-pane -m } Rename n { command-prompt -F -I "#W" { rename-window -t "#{window_id}" "%%" } } "" "New After" w { new-window -a } "New At End" W { new-window }'';
    # board 21's pane titles back out (Daneel's nix/tmux/pane.nix): the hook, every window's own option, every pane's clicks switch, the title's keys, and tmux's own
    # pane keys as list-keys prints them, of the SERVER's version (#{version}: a 3.8 client runs against a 3.7b server until it restarts):
    # copies of Daneel's pane-stock.conf (3.7b) and pane-stock-3.8.conf (3.8 and 3.8a); sourced, as 3.7b refuses 3.8's `move-pane -P` even
    # in a { } block that does not run
    unpane = [
      "set-hook -gu 'window-layout-changed[12]'"
      "set-hook -gu 'window-linked[12]'"
      ''run-shell -C "#{S:#{W:set -uw -t #{window_id} pane-border-status ; }}"''
      ''run-shell -C "#{S:#{W:#{P:set -pu -t #{pane_id} @daneel_noclicks ; }}}"''
      "set -gu pane-border-format"
      "unbind -q -n MouseDown1Control3"
      "unbind -q -n MouseDown3Control3"
      "unbind -q -n MouseUp1Control3"
      "unbind -q -n MouseDragEnd1Control3"
      "set-environment -gu DANEEL_PRESSED"
      "set-environment -gu DANEEL_SWAP"
    ] ++ [ ''if -F "#{m:3.7*,#{version}}" { source-file ${../daneel/pane-stock.conf} } { source-file ${../daneel/pane-stock-3.8.conf} }'' ]
      ++ map (k: "unbind -q -n ${k}") (map (n: "SecondClick${n}Pane") [ "1" "2" "3" ]
        ++ [ "MouseDrag2Pane" "MouseDrag3Pane" "DoubleClick2Pane" "DoubleClick3Pane" "TripleClick2Pane" "TripleClick3Pane" ]
        ++ lib.concatMap (n: [ "MouseUp${n}Pane" "MouseDragEnd${n}Pane" ]) [ "1" "2" "3" ])
      # the pane drag (Daneel's drag.nix paneUndo): its binding, its detach hook, its table, a lifted pane's style, its variables
      ++ [
        "unbind -q -n MouseDrag1Control3"
        "set-hook -gu 'client-detached[12]'"
        "unbind -q -a -T daneel-pane-drag"
        ''if -F "#{DPD_S}" { if -F "#{S:#{W:#{P:#{?#{==:#{pane_id},#{DPD_S}},1,}}}}" { run-shell -C "set -pu -t '#{DPD_S}' window-style ; set -pu -t '#{DPD_S}' window-active-style" } }''
      ] ++ map (n: "set-environment -gu DPD_${n}") [ "S" "C" "I" "W" "Z" "U" "A" ];
  };
  themed = stylixActive || plasmaThemeActive;
  statusRows = daneel: if daneel && themed then daneelBar.rows else tmux-status-rows;
  statusRowsHooks = daneel: lib.concatMapStringsSep "\n" (h: "set-hook -g '${h}[9]' \"run-shell -b '${statusRows daneel}'\"") [
    "window-linked" "window-unlinked" "window-renamed" "client-attached" "client-resized" "client-session-changed"
  ];
  # MouseDown1Status
  statusClick = ''switch-client -t = ; set -gF @drag "#{window_id}"'';
  statusClickBind = "bind -n MouseDown1Status '${statusClick}'";
  statusDragBind = ''bind -n MouseDrag1Status 'if -F "#{!=:#{@drag},#{window_id}}" "run-shell -b \"tmux swap-window -s #{@drag} -t #{window_id} >/dev/null 2>&1\""'' + "'";

  tabsBlock = ''
        set -g status-style "bg=#${palette.base00},fg=#${palette.base07}"
        # No session name (fixed per launcher: alacritty/kitty) and no clock — only the tab pills.
        set -g status-left ""
        set -g status-right ""
        # Each tab is a rounded pill (Nerd Font U+E0B6/U+E0B4 caps), name cut at 15 chars; the active one in the accent colour.
        # State icon of the active pane: Claude/OpenCode via @claude from .claude/hooks/tmux-claude-state.sh (hourglass busy,
        # red ! waiting for a permission or a question, bell idle reminder, check done; ignored once the agent has exited),
        # any other non-shell command = hourglass. tmux-status-rows measures the same branches. No comma inside #[…] in a
        # #{?…} branch: tmux splits the conditional on it (the ask branch rendered empty, 2026-10-17); red/yellow are fixed
        # hex because this palette's base08/base0A are brown/yellow-green. Hourglass is a fixed yellow: this palette's base0A is yellow-green (#aec795).
        setw -g window-status-separator " "
        setw -g window-status-format "#[fg=#${palette.base02},bg=#${palette.base00}]#[fg=#${palette.base05},bg=#${palette.base02}]#{?#{&&:#{@claude},#{m/r:^(claude|opencode|bwrap)$,#{pane_current_command}}},#{?#{==:#{@claude},busy},#[fg=#e5c07b] ,#{?#{==:#{@claude},ask},#[fg=#e06c75]#[bold]! #[nobold],#{?#{==:#{@claude},wait},#[fg=#${palette.base0B}] ,#[fg=#${palette.base0B}] }}},#{?#{m/r:^(zsh|bash|fish|sh|claude|opencode|bwrap)$,#{pane_current_command}},,#[fg=#e5c07b] }}#[fg=#${palette.base05}]#I:#{?#{==:#{@dense},1},#{=/11/…:window_name},#{=/15/…:window_name}}#[fg=#${palette.base02},bg=#${palette.base00},nobold]"
        setw -g window-status-current-format "#[fg=#${palette.base0D},bg=#${palette.base00}]#[fg=#${palette.base00},bg=#${palette.base0D},bold]#{?#{&&:#{@claude},#{m/r:^(claude|opencode|bwrap)$,#{pane_current_command}}},#{?#{==:#{@claude},busy},#[fg=#e5c07b] ,#{?#{==:#{@claude},ask},#[fg=#e06c75]! ,#{?#{==:#{@claude},wait},#[fg=#${palette.base0B}] ,#[fg=#${palette.base0B}] }}},#{?#{m/r:^(zsh|bash|fish|sh|claude|opencode|bwrap)$,#{pane_current_command}},,#[fg=#e5c07b] }}#[fg=#${palette.base00}]#I:#{?#{==:#{@dense},1},#{=/11/…:window_name},#{=/15/…:window_name}}#[fg=#${palette.base0D},bg=#${palette.base00},nobold]"
        # Line 0 is a blank margin between the app and the pills; rows 1-4 hold the windows whose @row matches,
        # assigned by tmux-status-rows. status = rows + 1 is set per session by the same script.
        set -g status 2
        # #() reruns the layout every status-interval: the hooks alone were lost once at runtime (2026-10-14, cause unknown)
        # and every window opened after that sat unassigned on row 1, clipped past the 7th pill. The script prints nothing.
        set -g status-format[0] "#(${tmux-status-rows})#[align=left]#{W:#{?#{==:#{@row},0},#[range=window|#{window_index}]#[push-default]#{T:window-status-format}#[pop-default]#[norange default] ,},#{?#{==:#{@row},0},#[range=window|#{window_index}]#[push-default]#{T:window-status-current-format}#[pop-default]#[norange default] ,}}"
        set -g status-format[1] "#[align=left]#{W:#{?#{||:#{==:#{@row},},#{==:#{@row},1}},#[range=window|#{window_index}]#[push-default]#{T:window-status-format}#[pop-default]#[norange default] ,},#{?#{||:#{==:#{@row},},#{==:#{@row},1}},#[range=window|#{window_index}]#[push-default]#{T:window-status-current-format}#[pop-default]#[norange default] ,}}"
        set -g status-format[2] "#[align=left]#{W:#{?#{==:#{@row},2},#[range=window|#{window_index}]#[push-default]#{T:window-status-format}#[pop-default]#[norange default] ,},#{?#{==:#{@row},2},#[range=window|#{window_index}]#[push-default]#{T:window-status-current-format}#[pop-default]#[norange default] ,}}"
        set -g status-format[3] "#[align=left]#{W:#{?#{==:#{@row},3},#[range=window|#{window_index}]#[push-default]#{T:window-status-format}#[pop-default]#[norange default] ,},#{?#{==:#{@row},3},#[range=window|#{window_index}]#[push-default]#{T:window-status-current-format}#[pop-default]#[norange default] ,}}"
        set -g status-format[4] "#[align=left]#{W:#{?#{==:#{@row},4},#[range=window|#{window_index}]#[push-default]#{T:window-status-format}#[pop-default]#[norange default] ,},#{?#{==:#{@row},4},#[range=window|#{window_index}]#[push-default]#{T:window-status-current-format}#[pop-default]#[norange default] ,}}"
  '';

  # What the activation sources into the running server: these lines and no others (the server outlives every deploy,
  # X-SwitchMethod = keep-old). @daneel_lines tells a later deploy with the flag off that it has to put today's back.
  # The hooks are in it so that one version of tmux-status-rows runs, not the hooks' and the format's.
  daneelKeys = lib.concatLines ([ daneelBar.bind daneelBar.next daneelBar.back daneelBar.palette ] ++ lib.optionals themed ([ daneelBar.menu daneelBar.tabMenu daneelBar.doubleClick daneelBar.scrollHook ] ++ daneelBar.drag ++ daneelBar.awayLines ++ daneelBar.paneLines) ++ [ "set -g @daneel_lines 1" ]);
  # tmux's own `prefix g` back, of the SERVER's version: 3.8 binds it to its move table (3.7b and 3.8 compared, list-keys of a fresh server: the
  # only one of g a b u v that differs), 3.7b leaves it unbound
  stockG = ''if -F "#{m:3.7*,#{version}}" { unbind g } { bind g switch-client -T move }'';
  liveLines = daneel:
    if daneel then lib.optionalString themed (lib.concatLines (daneelBar.lines ++ [ (statusRowsHooks true) ])) + daneelKeys
    # unthemed: tmux's own tab formats again (Daneel's read options that undrag removes: they would draw nothing)
    else lib.optionalString themed (tabsBlock + statusRowsHooks false + "\n") + lib.optionalString (!themed) "setw -gu window-status-format\nsetw -gu window-status-current-format\n" + statusClickBind + "\n${statusDragBind}\n${daneelBar.stockMenu}\n${lib.concatStringsSep "\n" daneelBar.undrag}\nunbind -q -n DoubleClick1Status\nset-hook -gu 'session-window-changed[11]'\n${lib.concatLines daneelBar.unaway}${lib.concatLines daneelBar.unpane}set -gu message-style\n${stockG}\nunbind a\nunbind b\nunbind u\nunbind v\nset -gu @daneel_lines\n";
  # tmux takes any string as a format and its exit code misses an unclosed quote: load it here first, in a server of its
  # own, and read it back. Only with the flag: a machine without Daneel must not need this to build.
  liveLinesFile = daneel: if !daneel then pkgs.writeText "tmux-live-lines.conf" (liveLines false) else pkgs.runCommand "tmux-live-lines.conf" { text = liveLines daneel; line0 = daneelBar.line 0; line1 = daneelBar.line 1; passAsFile = [ "text" ]; nativeBuildInputs = [ pkgs.tmux ]; } ''
    cp "$textPath" $out
    t() { HOME=$TMPDIR LC_ALL=C.UTF-8 tmux -S "$TMPDIR/s" -f /dev/null "$@"; }
    t new-session -d -x 80 -y 24 /bin/sh
    trap 't kill-server' EXIT
    t source-file $out
    is() { [ "$2" = "$3" ] || { printf 'tmux has for %s:\n%s\nand not:\n%s\n' "$@"; exit 1; }; }
    ${lib.optionalString themed ''
      is 'status-format[0]' "$(t show -gv 'status-format[0]')" "$line0"
      is 'status-format[1]' "$(t show -gv 'status-format[1]')" "$line1"
      is 'the hooks' "$( { t show-hooks -g; t show-hooks -gw; } | grep -cF ${statusRows true})" 7 # the six of the layout and session-window-changed[11]
      is 'a click' "$(t list-keys -T root | grep -c ' MouseDown1Status.*daneel panel.*daneel-drag')" 1
      is 'a drag' "$(t list-keys -T daneel-drag | wc -l)" 24
      is 'the menu' "$(t list-keys -T root | grep -c 'MouseDown3Status .*Mark seen')" 1
      is 'the pane menu' "$(t list-keys -T root | grep -c 'MouseDown3Control3 .*Close pane')" 1
      is 'the title hook' "$(t show-hooks -gw | grep -c 'window-layout-changed\[12\]')" 1
    ''}
    is @daneel_lines "$(t show -gqv @daneel_lines)" 1
    is 'prefix g' "$(t list-keys -T prefix | grep -c ' g  *if-shell.*daneel panel')" 1
  '';

  # ---- Claude Code session persistence (docs/akunito/plans/tmux-session-persistence.md) ----
  # Hook-run scripts never write to stdout: tmux shows a run-shell's stdout in view mode on the active pane, which
  # swallows keystrokes there (measured 2026-10-17). Runtime files carry the socket name (sandbox vs live server).

  # Leading-edge debounce: one save 20 s after the first layout event of a burst (hooks [10], Claude SessionStart).
  tmux-resurrect-save-debounced = pkgs.writeShellScript "tmux-resurrect-save-debounced" ''
    exec >/dev/null 2>&1
    BN=${pkgs.coreutils}/bin/basename
    sock="$(''${TMUX:+$BN "''${TMUX%%,*}"})"; sock="''${sock:-default}"
    exec 8>"''${XDG_RUNTIME_DIR:-/tmp}/tmux-save-debounce.$sock.lock"
    ${pkgs.util-linux}/bin/flock -n 8 || exit 0
    ${pkgs.coreutils}/bin/sleep 20
    ${pkgs.util-linux}/bin/flock -u 8
    exec ${tmux-resurrect-save-wrapper}/bin/tmux-resurrect-save-wrapper quiet
  '';

  tmux-claude-panes-pre-restore = pkgs.writeShellScript "tmux-claude-panes-pre-restore" ''
    exec >/dev/null 2>&1
    ${pkgs.tmux}/bin/tmux set -g @resurrect-restoring "$(${pkgs.coreutils}/bin/date +%s)"
  '';

  # Of tmux-claude-panes-save, at the layout hook. $2 is the save, which nothing has read yet. Not in it: what shows the panes
  # of another machine (windows with @daneel_host), the sessions that another machine looks in with (_dnl_*), and the shadow of
  # a tab that is being dragged. awk gets the
  # list first (pass = 1); NR == FNR would take the save for the list when there is none, and leave an empty save.
  daneelSaveFilter = lib.optionalString daneelEnable ''
    if [ -f "''${2:-}" ]; then
      $T list-windows -a -f '#{||:#{m:_dnl_*,#{session_name}},#{!=:#{@daneel_host},}}' -F '#{session_name}	#{window_index}' |
        $AWK -F '\t' 'pass == 1 { out[$1, $2]; next }
          $1 == "pane" && /\/nix\/store\/[a-z0-9]+-daneel-drag-shadow/ { next }
          $1 ~ /^(pane|window|grouped_session)$/ && $2 ~ /^_dnl_/ || $1 ~ /^(pane|window)$/ && ($2, $3) in out { next }
          $1 == "state" { gsub(/\t_dnl_[^\t]*/, "\t") }
          { print }' pass=1 - pass=2 "$2" >"$2.tmp" && [ -s "$2.tmp" ] && $C/mv -f "$2.tmp" "$2"
      $C/rm -f "$2.tmp"
    fi
  '';


  # Sidecar <save>.claude, one row per Claude pane: session, window, pane, cwd, session id, source (hook =
  # @claude_session from tmux-claude-state.sh; registry = ~/.claude/sessions/<pid>.json, undocumented schema,
  # accepted only for a live claude whose parent is the pane's shell), extra argv (%q) minus resume flags.
  # Two hooks: `layout` (post-save-layout, right after the dump) computes the rows into .claude-pending so they
  # describe exactly the panes in the layout; `all` (post-save-all, after the ~0.3 s pane-contents capture, once
  # 'last' points at the surviving file — an identical dump is deleted) only installs it. Measured 2026-10-21: the
  # client-detached save of the shutdown dumped 3 claude panes at 13:03:53.111 and ran post-save-all at .411, 64 ms
  # after SIGHUP had killed every pane → 0 rows, nothing resumed at boot.
  tmux-claude-panes-save = pkgs.writeShellScript "tmux-claude-panes-save" ''
    exec >/dev/null 2>&1
    C=${pkgs.coreutils}/bin; T=${pkgs.tmux}/bin/tmux; JQ=${pkgs.jq}/bin/jq; SED=${pkgs.gnused}/bin/sed
    GREP=${pkgs.gnugrep}/bin/grep; AWK=${pkgs.gawk}/bin/awk; PGREP=${pkgs.procps}/bin/pgrep
    RES_DIR="$($T show-options -gqv @resurrect-dir)"
    RES_DIR="$(printf '%s' "''${RES_DIR:-$HOME/.tmux/resurrect}" | $SED "s,\$HOME,$HOME,g; s,\~,$HOME,g")"
    LOG="''${XDG_CACHE_HOME:-$HOME/.cache}/tmux/claude-panes.log"; $C/mkdir -p "$($C/dirname "$LOG")"
    log() { printf '%s save %s\n' "$($C/date +"%F %T")" "$*" >>"$LOG"; }
    pending="$RES_DIR/.claude-pending"
    if [ "''${1:-}" = all ]; then
      target="$($C/readlink "$RES_DIR/last")" || exit 0
      [ -f "$RES_DIR/$target" ] || exit 0
      [ -f "$pending" ] || { log "$target: no pending sidecar (layout hook did not run)"; exit 0; }
      n="$($C/wc -l <"$pending")"
      $C/mv -f "$pending" "$RES_DIR/$target.claude"
      log "$target: $n claude panes"
      exit 0
    fi
    [ "''${1:-}" = layout ] || exit 0
    ${daneelSaveFilter}declare -A REG
    for f in "$HOME"/.claude/sessions/*.json; do
      [ -f "$f" ] || continue
      IFS=$'\t' read -r pid sid tm < <($JQ -r '[(.pid|tostring), .sessionId, (.tmux // "")] | @tsv' "$f") || continue
      [ -n "$tm" ] && [ -d "/proc/$pid" ] || continue
      $GREP -q claude "/proc/$pid/cmdline" || continue
      REG["''${tm##*.}"]="$sid|$($AWK '/^PPid:/{print $2}' "/proc/$pid/status")"
    done
    tmp="$pending.tmp"; : >"$tmp"
    while IFS=$'\t' read -r s w p pane_id pane_pid cwd cmd hook_sid oc_sid; do
      # OpenCode: id from its plugin (@opencode_session), else `-s` on the command line of a pane it has not written
      # to yet. opencode-external is bwrap → bwrap → opencode (tmux reports bwrap); the launcher to retype is told
      # apart here: bwrap = external, OPENCODE_CONFIG=…/opencode-<name>.json = opencode-<name>.
      if [ "$cmd" = opencode ] || [ "$cmd" = bwrap ]; then
        top="$($PGREP -P "$pane_pid" | $C/head -1)"; oc="$top"
        for i in 1 2 3; do
          [ -n "$oc" ] && [ -r "/proc/$oc/cmdline" ] || break
          $C/tr '\0' '\n' <"/proc/$oc/cmdline" | $C/head -1 | $GREP -q '/opencode$' && break
          oc="$($PGREP -P "$oc" | $C/head -1)"
        done
        [ -n "$oc" ] && $C/tr '\0' '\n' <"/proc/$oc/cmdline" | $C/head -1 | $GREP -q '/opencode$' || continue
        launcher=opencode
        if [ "$cmd" = bwrap ]; then
          launcher="$($C/tr '\0' '\n' <"/proc/$oc/environ" | $SED -n 's,^OPENCODE_LAUNCHER=\(opencode-[a-z0-9-]*\)$,\1,p')"
          [ -n "$launcher" ] || launcher=opencode-external
        else
          ov="$($C/tr '\0' '\n' <"/proc/$oc/environ" | $SED -n 's,^OPENCODE_CONFIG=.*/opencode-\([a-z0-9-]*\)\.json$,\1,p')"
          [ -n "$ov" ] && launcher="opencode-$ov"
        fi
        mapfile -d "" -t A < "/proc/$oc/cmdline"
        sid=""; [ "$oc_sid" = - ] || sid="$oc_sid"
        argv=""; skip=0; first=1
        for a in "''${A[@]}"; do
          if [ "$first" = 1 ]; then first=0; continue; fi
          if [ "$skip" = 1 ]; then skip=0; [ -n "$sid" ] || sid="$a"; continue; fi
          case "$a" in
            -s|--session) skip=1; continue ;;
            --continue|-c|--fork) continue ;;
          esac
          argv="$argv $(printf '%q' "$a")"
        done
        case "$sid" in ses_*) ;; *) log "skip $s:$w.$p: opencode without a session yet"; continue ;; esac
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$s" "$w" "$p" "$cwd" "$sid" "$launcher" "''${argv# }" >>"$tmp"
        continue
      fi
      [ "$cmd" = claude ] || continue
      [ "$hook_sid" = - ] && hook_sid=""
      sid="$hook_sid"; src=hook
      if [ -z "$sid" ]; then
        r="''${REG[$pane_id]:-}"
        if [ -n "$r" ] && [ "''${r#*|}" = "$pane_pid" ]; then sid="''${r%%|*}"; src=registry; fi
      fi
      case "$sid" in ????????-????-????-????-????????????) ;; *) log "skip $s:$w.$p: no session id"; continue ;; esac
      argv=""; child="$($PGREP -P "$pane_pid" | $C/head -1)"
      # claude-deepseek execs plain claude with ANTHROPIC_BASE_URL set: resume it with its own launcher.
      [ -n "$child" ] && $C/tr '\0' '\n' <"/proc/$child/environ" 2>/dev/null | $GREP -q '^ANTHROPIC_BASE_URL=https://api\.deepseek\.com' && src=claude-deepseek
      if [ -n "$child" ] && [ -r "/proc/$child/cmdline" ]; then
        mapfile -d "" -t A < "/proc/$child/cmdline"
        skip=0; first=1
        for a in "''${A[@]}"; do
          if [ "$first" = 1 ]; then first=0; continue; fi
          if [ "$skip" = 1 ]; then skip=0; continue; fi
          case "$a" in
            --resume|-r|--session-id) skip=1; continue ;;
            --resume=*|--continue|-c|--fork-session) continue ;;
          esac
          argv="$argv $(printf '%q' "$a")"
        done
      fi
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$s" "$w" "$p" "$cwd" "$sid" "$src" "''${argv# }" >>"$tmp"
    done < <($T list-panes -a ${lib.optionalString daneelEnable "-f '#{!:#{||:#{m:_dnl_*,#{session_name}},#{!=:#{@daneel_host},}}}' "}-F '#{session_name}	#{window_index}	#{pane_index}	#{pane_id}	#{pane_pid}	#{pane_current_path}	#{pane_current_command}	#{?#{@claude_session},#{@claude_session},-}	#{?#{@opencode_session},#{@opencode_session},-}')
    $C/mv -f "$tmp" "$pending"
    exit 0
  '';

  # post-restore-all: resume every Claude pane of the sidecar. Forks at once — restore.sh runs inside the kitty
  # launcher's blocking run-shell. Skips ids that are live (registry or any pane's @claude_session: the memory's
  # live-restore procedure keeps the originals running), repeated restores of the same 'last' (kitty launcher,
  # client-attached wrapper and continuum can all call restore.sh), panes that are not yet a shell in the saved cwd
  # (right after creation a pane reports tmux, then sh, and the server's cwd for ~200 ms). The claude wrapper's
  # own pull serialises the resumes on claude-sync's lock; do_pull skips when the last pull is <120 s old.
  tmux-claude-panes-restore = pkgs.writeShellScript "tmux-claude-panes-restore" ''
    exec >/dev/null 2>&1
    if [ "''${1:-}" != worker ]; then ${pkgs.util-linux}/bin/setsid -f "$0" worker; exit 0; fi
    C=${pkgs.coreutils}/bin; T=${pkgs.tmux}/bin/tmux; JQ=${pkgs.jq}/bin/jq; SED=${pkgs.gnused}/bin/sed
    GREP=${pkgs.gnugrep}/bin/grep
    LOG="''${XDG_CACHE_HOME:-$HOME/.cache}/tmux/claude-panes.log"; $C/mkdir -p "$($C/dirname "$LOG")"
    exec >>"$LOG" 2>&1
    log() { printf '%s restore %s\n' "$($C/date +"%F %T")" "$*"; }
    finish() { $T set -gu @resurrect-restoring; exit 0; }
    sock="$(''${TMUX:+$C/basename "''${TMUX%%,*}"})"; sock="''${sock:-default}"
    exec 9>"''${XDG_RUNTIME_DIR:-/tmp}/tmux-claude-restore.$sock.lock"
    ${pkgs.util-linux}/bin/flock -n 9 || { log "skip: another worker is running"; exit 0; }
    RES_DIR="$($T show-options -gqv @resurrect-dir)"
    RES_DIR="$(printf '%s' "''${RES_DIR:-$HOME/.tmux/resurrect}" | $SED "s,\$HOME,$HOME,g; s,\~,$HOME,g")"
    target="$($C/readlink "$RES_DIR/last")" || finish
    if [ "$($T show-options -gqv @claude-panes-restored)" = "$target" ]; then log "skip: $target already restored"; finish; fi
    $T set -g @claude-panes-restored "$target"
    side="$RES_DIR/$target.claude"
    [ -f "$side" ] || { log "no sidecar for $target"; finish; }
    live=" "
    for f in "$HOME"/.claude/sessions/*.json; do
      [ -f "$f" ] || continue
      IFS=$'\t' read -r pid sid < <($JQ -r '[(.pid|tostring), .sessionId] | @tsv' "$f") || continue
      if [ -d "/proc/$pid" ] && $GREP -q claude "/proc/$pid/cmdline"; then live="$live$sid "; fi
    done
    live="$live$($T list-panes -a -F '#{@claude_session} #{@opencode_session}' | $C/tr '\n' ' ') "
    live="$live$(${pkgs.procps}/bin/pgrep -af 'opencode.* (-s|--session) ses_' | $GREP -o 'ses_[A-Za-z0-9]*' | $C/tr '\n' ' ') "
    n=0
    while IFS=$'\t' read -r s w p cwd sid src argv; do
      case "$src" in
        opencode|opencode-[a-z0-9]*)
          [[ "$sid" =~ ^ses_[A-Za-z0-9]+$ ]] || { log "skip $s:$w.$p: bad id"; continue; }
          opt=@opencode_session; resume="$src -s $sid" ;;
        *)
          [[ "$sid" =~ ^[0-9a-f-]{36}$ ]] || { log "skip $s:$w.$p: bad id"; continue; }
          $C/ls "$HOME"/.claude/projects/*/"$sid".jsonl >/dev/null 2>&1 || { log "skip $s:$w.$p: no transcript for $sid"; continue; }
          opt=@claude_session; resume="claude --resume $sid"
          [ "$src" = claude-deepseek ] && resume="claude-deepseek --resume $sid" ;;
      esac
      case "$live" in *" $sid "*) log "skip $s:$w.$p: $sid is live"; continue ;; esac
      tgt="$s:$w.$p"
      $T display -p -t "$tgt" '#{pane_id}' >/dev/null 2>&1 || { log "skip $tgt: pane missing"; continue; }
      if [ -n "$($T show -pqv -t "$tgt" @claude_session)$($T show -pqv -t "$tgt" @opencode_session)" ]; then log "skip $tgt: already has a session"; continue; fi
      ready=0; cmd=""; path=""
      for i in $($C/seq 1 15); do
        cmd="$($T display -p -t "$tgt" '#{pane_current_command}')"; path="$($T display -p -t "$tgt" '#{pane_current_path}')"
        case "$cmd" in zsh|bash|sh) if [ "$path" = "$cwd" ]; then ready=1; break; fi ;; esac
        $C/sleep 0.2
      done
      [ "$ready" = 1 ] || { log "skip $tgt: not a shell in $cwd (cmd=$cmd path=$path)"; continue; }
      $T set -p -t "$tgt" "$opt" "$sid"
      $T clear-history -t "$tgt"
      $T send-keys -t "$tgt" C-u
      $T send-keys -t "$tgt" -l "clear; $resume''${argv:+ $argv}"
      $T send-keys -t "$tgt" Enter
      live="$live$sid "; n=$((n+1)); log "resume $tgt -> $sid ($src)''${argv:+ $argv}"
      $C/sleep 2
    done <"$side"
    log "$target: $n resumed"
    finish
  '';

  # Ensure a detached bootstrap session exists so continuum's auto-save has a target
  # and the save-wrapper's "skip empty" guard only fires when there are no real sessions.
  # Matches the '__bootstrap' name the restore-wrapper already expects (see below).
  tmux-bootstrap-session = pkgs.writeShellScriptBin "tmux-bootstrap-session" ''
    #!/usr/bin/env bash
    TMUX_BIN="${pkgs.tmux}/bin/tmux"
    if ! "$TMUX_BIN" has-session -t __bootstrap 2>/dev/null; then
      "$TMUX_BIN" new-session -d -s __bootstrap "${pkgs.coreutils}/bin/sleep infinity"
    fi
  '';

  # Save current state if (and only if) there are real sessions. Used as ExecStop
  # so systemd saves the session before killing tmux on reboot/shutdown.
  tmux-save-on-stop = pkgs.writeShellScriptBin "tmux-save-on-stop" ''
    #!/usr/bin/env bash
    TMUX_BIN="${pkgs.tmux}/bin/tmux"
    if "$TMUX_BIN" list-sessions >/dev/null 2>&1; then
      TMUX_SAVE_WAIT=6 "${tmux-resurrect-save-wrapper}/bin/tmux-resurrect-save-wrapper" quiet || true
    fi
    # After the save, never before: the wrapper refuses every save for 120 s while the server tears down.
    "${pkgs.coreutils}/bin/touch" "''${XDG_RUNTIME_DIR:-/tmp}/tmux-shutdown-save.default"
  '';

  # Fix broken resurrect 'last' symlink before tmux server starts
  tmux-resurrect-fix-last = pkgs.writeShellScriptBin "tmux-resurrect-fix-last" ''
    #!/usr/bin/env bash
    set -euo pipefail

    LS="${pkgs.coreutils}/bin/ls"
    LN="${pkgs.coreutils}/bin/ln"
    HEAD="${pkgs.coreutils}/bin/head"
    TAIL="${pkgs.coreutils}/bin/tail"
    BASENAME="${pkgs.coreutils}/bin/basename"
    READLINK="${pkgs.coreutils}/bin/readlink"
    CP="${pkgs.coreutils}/bin/cp"
    RM="${pkgs.coreutils}/bin/rm"
    DATE="${pkgs.coreutils}/bin/date"

    RES_DIR="$HOME/.tmux/resurrect"
    LAST="$RES_DIR/last"

    # Shutdown marker of the previous server (see tmux-save-on-stop); runs on the on-failure restart too.
    $RM -f "''${XDG_RUNTIME_DIR:-/tmp}/tmux-shutdown-save.default"

    if [ ! -d "$RES_DIR" ]; then
      exit 0
    fi

    # Boot copy of 'last' + sidecar (keep 5, excluded from pruning): a boot that never restores would otherwise
    # overwrite them within minutes.
    bt="$($READLINK "$LAST" 2>/dev/null || true)"
    if [ -n "$bt" ] && [ -f "$RES_DIR/$bt" ]; then
      ts="$($DATE +%Y%m%dT%H%M%S)"
      $CP "$RES_DIR/$bt" "$RES_DIR/boot-$ts.bak" || true
      if [ -f "$RES_DIR/$bt.claude" ]; then $CP "$RES_DIR/$bt.claude" "$RES_DIR/boot-$ts.bak.claude" || true; fi
      for old in $($LS -t "$RES_DIR"/boot-*.bak 2>/dev/null | $TAIL -n +6); do $RM -f "$old" "$old.claude"; done
    fi

    if [ ! -e "$LAST" ]; then
      latest="$($LS -t "$RES_DIR"/tmux_resurrect_*.txt 2>/dev/null | $HEAD -n 1 || true)"
      if [ -n "$latest" ]; then
        $LN -sfn "$($BASENAME "$latest")" "$LAST"
      fi
    fi
  '';
in
{
  imports = lib.optional (userSettings.daneelEnable or false) ../daneel/daneel.nix;
  # A pin of Daneel that changes what its lines bind must change daneelUndo with it: else a deploy with the flag off leaves some behind.
  assertions = lib.optional daneelEnable (let own = config.programs.daneel.tmux.bar { }; in {
    assertion = lib.all (k: own.${k} == daneelUndo.${k}) [ "undrag" "unaway" "stockMenu" "unpane" ];
    message = "tmux.nix: daneelUndo is not what the pinned Daneel binds (programs.daneel.tmux.bar: undrag, unaway, stockMenu, unpane); copy them from it";
  });

  home.packages = [ ssh-smart ssh-smart-tmux ];

  # A deploy rewrites tmux.conf but the running server keeps the old option values, so a changed save/restore
  # script only took effect after a reboot (measured 2026-11-10: DESK and X13 still saved claude-deepseek panes as
  # plain claude a day after the tmux.nix change). Re-set just these options; never source-file the whole conf
  # (re-runs the plugins' run-shell lines). No server = nothing to do. NOT refreshed (Opus audit 2026-11-10): the
  # set-hook / bind lines with run-shell store paths (save/restore wrappers, status-rows, save-debounced) and
  # @resurrect-save-script-path keep the server-start version, and a nix GC of old generations can delete them
  # under a long-running server.
  home.activation.tmuxRefreshHookOptions = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    # Explicit socket (TMUX_TMPDIR=%t layout): $TMUX would point at a sandbox server when run from its pane, and a
    # shell without hm-session-vars has no TMUX_TMPDIR.
    tmuxSock="''${TMUX_REFRESH_SOCKET:-''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/tmux-$(id -u)/default}"
    if [ -S "$tmuxSock" ] && env -u TMUX ${pkgs.tmux}/bin/tmux -S "$tmuxSock" has-session 2>/dev/null; then
      tmuxSet() { run env -u TMUX ${pkgs.tmux}/bin/tmux -S "$tmuxSock" set -g "$1" "$2" || warnEcho "tmux: could not refresh $1 in the running server"; }
      tmuxSet @resurrect-hook-pre-restore-all ${lib.escapeShellArg "${tmux-claude-panes-pre-restore}"}
      tmuxSet @resurrect-hook-post-save-layout ${lib.escapeShellArg "${tmux-claude-panes-save} layout"}
      tmuxSet @resurrect-hook-post-save-all ${lib.escapeShellArg "${tmux-claude-panes-save} all"}
      tmuxSet @resurrect-hook-post-restore-all ${lib.escapeShellArg "${tmux-claude-panes-restore}"}
      tmuxSet @save-debounced ${lib.escapeShellArg "${tmux-resurrect-save-debounced}"}
    fi
  '';
  
  # The lines that Daneel changes, into the running server; with the flag off, only into one that has them. After the
  # links, so that a deploy that fails before that point leaves the server as it was. The way back is the flag off and a
  # deploy: a generation from before this block existed does not know that there is something to put back.
  home.activation.tmuxDaneelLines = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
    tmuxSock="''${TMUX_REFRESH_SOCKET:-''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/tmux-$(id -u)/default}"
    tmuxLive() { env -u TMUX ${pkgs.tmux}/bin/tmux -S "$tmuxSock" "$@"; }
    if [ -S "$tmuxSock" ] && tmuxLive has-session 2>/dev/null${lib.optionalString (!daneelEnable) '' && [ -n "$(tmuxLive show -gqv @daneel_lines)" ]''}; then
      run tmuxLive source-file ${liveLinesFile daneelEnable} || warnEcho "tmux: could not refresh the bar of the running server"
    fi
  '';

  programs.tmux = {
    enable = true;
    clock24 = true;
    keyMode = "vi";
    mouse = true;
    prefix = "C-o";  # Ctrl+O as prefix
    baseIndex = 1;
    escapeTime = 0;
    terminal = "xterm-256color";  # Better key sequence support (Home/End keys)
    
    plugins = with pkgs.tmuxPlugins; [
      sensible     # Sensible defaults
      yank         # Better clipboard integration
      copycat      # Enhanced search and copy functionality
      resurrect    # Session save/restore (required by continuum)
      continuum    # Automatic session persistence
    ];
    
    extraConfig = ''
      # CRITICAL: Mouse support
      set -g mouse on

      # No gaps in tab numbers after closing one; new tabs (-a on every new-window binding, here and in
      # user/wm/sway/apps/common.json) open right after the current tab instead of in the first free index.
      set -g renumber-windows on

      # Drag a pill along the tab bar to reorder. tmux's stock `swap-window -d -t =` oscillates here: -d keeps the index
      # current, so the next motion event swaps the pair back (measured 2026-10-18, net no-op). Remember the dragged
      # window at mouse-down and swap only while the pointer is over a different one.
      ${statusClickBind}
      ${statusDragBind}

      # Wheel x3 over tmux's defaults: copy mode (shell scrollback) 15 lines per notch instead of 5; mouse-aware
      # apps (Claude Code, nvim, less) get each wheel event forwarded three times. The terminal's own scroll
      # multiplier never applies here — with mouse on, every notch reaches tmux as a single event.
      bind -T copy-mode-vi WheelUpPane select-pane \; send -X -N 15 scroll-up
      bind -T copy-mode-vi WheelDownPane select-pane \; send -X -N 15 scroll-down
      bind -T copy-mode WheelUpPane select-pane \; send -X -N 15 scroll-up
      bind -T copy-mode WheelDownPane select-pane \; send -X -N 15 scroll-down
      bind -n WheelUpPane if -F "#{||:#{alternate_on},#{pane_in_mode},#{mouse_any_flag}}" { send -M ; send -M ; send -M } { copy-mode -e }
      bind -n WheelDownPane if -F "#{||:#{alternate_on},#{pane_in_mode},#{mouse_any_flag}}" { send -M ; send -M ; send -M }

      # CRITICAL: Enable extended keys (tmux 3.2+) for proper Shift+Enter handling
      # This allows tmux to understand and forward CSI u encoded sequences
      set -s extended-keys on
      set -as terminal-features 'xterm*:extkeys'

      # Multi-line input: Forward Shift+Enter as CSI u sequence to the pane
      # Without this, tmux may consume the Shift+Enter key event
      bind -n S-Enter send-keys Escape '[13;2u'

      # CRITICAL: Clipboard integration (pbcopy on macOS, wl-copy on Linux)
      set -g set-clipboard on
      bind-key -T copy-mode-vi y send-keys -X copy-pipe-and-cancel "${clipboardCmd}"
      bind-key -T copy-mode-vi MouseDragEnd1Pane send-keys -X copy-pipe-and-cancel "${clipboardCmd}"

      # Modern copy mode
      bind-key -T copy-mode-vi v send-keys -X begin-selection
      bind-key -T copy-mode-vi r send-keys -X rectangle-toggle
      # Ctrl+Up/Down scrolling in copy mode
      bind-key -T copy-mode-vi C-Up send-keys -X scroll-up
      bind-key -T copy-mode-vi C-Down send-keys -X scroll-down
      
      # ============================================================================
      # BASIC NAVIGATION (with Ctrl+O prefix)
      # ============================================================================
      
      # Show keybindings menu
      ${if (systemSettings.stylixEnable == true && (userSettings.wm != "plasma6" || (systemSettings.enableSwayForDESK or false) == true)) then ''
        bind h display-menu -T "#[align=centre fg=#${config.lib.stylix.colors.base0D}]Keybindings" \
          "Split Vertical" "e" "split-window -h -c '#{pane_current_path}'" \
          "Split Horizontal" "r" "split-window -v -c '#{pane_current_path}'" \
          "New Window" "t" "new-window -a -c '#{pane_current_path}'" \
          "Next Window" "w" "next-window" \
          "Previous Window" "q" "previous-window" \
          "Rename Window" "2" "command-prompt -I '#W' 'rename-window %%'" \
          "Close Window" "z" "kill-window" \
          "Close Pane" "x" "kill-pane" \
          "Copy Mode" "[" "copy-mode" \
          "Paste" "]" "paste-buffer" \
          "Help" "?" "list-keys"
      '' else ''
        bind h display-menu -T "#[align=centre fg=blue]Keybindings" \
          "Split Vertical" "e" "split-window -h -c '#{pane_current_path}'" \
          "Split Horizontal" "r" "split-window -v -c '#{pane_current_path}'" \
          "New Window" "t" "new-window -a -c '#{pane_current_path}'" \
          "Next Window" "w" "next-window" \
          "Previous Window" "q" "previous-window" \
          "Rename Window" "2" "command-prompt -I '#W' 'rename-window %%'" \
          "Close Window" "z" "kill-window" \
          "Close Pane" "x" "kill-pane" \
          "Copy Mode" "[" "copy-mode" \
          "Paste" "]" "paste-buffer" \
          "Help" "?" "list-keys"
      ''}
      
      # The navigation binds below are owned by sway-apps when swayAppsEnable
      # is on (user/wm/sway/apps/common.json, section "shortcuts", kind tmux;
      # generated into ~/.config/tmux/sway-apps.conf and sourced at the end of
      # this file). They stay here as the fallback for other profiles.
      ${lib.optionalString (!(systemSettings.swayAppsEnable or false)) ''
      # Window and pane management
      bind e split-window -h -c "#{pane_current_path}"
      bind r split-window -v -c "#{pane_current_path}"
      bind t new-window -a -c "#{pane_current_path}"
      bind w next-window
      bind q previous-window
      bind 2 command-prompt -I "#W" "rename-window '%%'"
      bind z kill-window
      bind x kill-pane
      
      # Pane navigation (vi-style)
      bind j select-pane -L
      bind k select-pane -D
      bind l select-pane -U
      bind \; select-pane -R
      
      # Copy mode and paste
      bind [ copy-mode
      bind ] paste-buffer
      
      # ============================================================================
      # FAST NAVIGATION (no prefix - Ctrl+Alt)
      # ============================================================================
      
      # Window and pane management
      bind -n C-M-e split-window -h -c "#{pane_current_path}"
      bind -n C-M-r split-window -v -c "#{pane_current_path}"
      bind -n C-M-t new-window -a -c "#{pane_current_path}"
      bind -n C-M-w next-window
      bind -n C-M-q previous-window
      bind -n C-M-y command-prompt -I "#W" "rename-window '%%'"
      bind -n C-M-z kill-window
      bind -n C-M-x kill-pane
      
      # Scrolling
      bind -n C-M-d copy-mode
      bind -n C-M-s copy-mode -u
      # Ctrl+Up/Down for scrolling (enter copy mode and scroll)
      bind -n C-Up copy-mode \; send-keys -X scroll-up
      bind -n C-Down copy-mode \; send-keys -X scroll-down
      
      # Copy mode and paste
      bind -n C-M-[ copy-mode
      bind -n C-M-] paste-buffer
      
      # Plugin shortcuts
      # Copycat search - use the plugin's search functionality
      # Copycat uses prefix+/ by default, but we bind it to Ctrl+Alt+P
      bind -n C-M-p copy-mode \; send-keys /
      ''}
      # SSH smart launcher - open in new window for interactive selection
      bind -n C-M-a run-shell "${ssh-smart-tmux}/bin/ssh-smart-tmux"${lib.optionalString daneelEnable "\n${lib.removeSuffix "\n" daneelKeys}"}
      
      # Fast navigation menu
      ${if (systemSettings.stylixEnable == true && (userSettings.wm != "plasma6" || (systemSettings.enableSwayForDESK or false) == true)) then ''
        bind -n C-M-H display-menu -T "#[align=centre fg=#${config.lib.stylix.colors.base0D}]Fast Navigation" \
          "Split Vertical" "C-M-e" "split-window -h" \
          "Split Horizontal" "C-M-r" "split-window -v" \
          "New Window" "C-M-t" "new-window -a -c '#{pane_current_path}'" \
          "Next Window" "C-M-w" "next-window" \
          "Previous Window" "C-M-q" "previous-window" \
          "Rename Window" "C-M-y" "command-prompt -I '#W' 'rename-window %%'" \
          "Close Window" "C-M-z" "kill-window" \
          "Close Pane" "C-M-x" "kill-pane" \
          "Scroll Up" "C-M-d" "copy-mode" \
          "Scroll Down" "C-M-s" "copy-mode -u" \
          "Copy Mode" "C-M-[" "copy-mode" \
          "Paste" "C-M-]" "paste-buffer" \
          "Copycat Search" "C-M-p" "copy-mode; send-keys /" \
          "SSH Smart" "C-M-a" "run-shell '${ssh-smart-tmux}/bin/ssh-smart-tmux'" \
          "Help" "?" "list-keys"
      '' else ''
        bind -n C-M-H display-menu -T "#[align=centre fg=blue]Fast Navigation" \
          "Split Vertical" "C-M-e" "split-window -h" \
          "Split Horizontal" "C-M-r" "split-window -v" \
          "New Window" "C-M-t" "new-window -a -c '#{pane_current_path}'" \
          "Next Window" "C-M-w" "next-window" \
          "Previous Window" "C-M-q" "previous-window" \
          "Rename Window" "C-M-y" "command-prompt -I '#W' 'rename-window %%'" \
          "Close Window" "C-M-z" "kill-window" \
          "Close Pane" "C-M-x" "kill-pane" \
          "Scroll Up" "C-M-d" "copy-mode" \
          "Scroll Down" "C-M-s" "copy-mode -u" \
          "Copy Mode" "C-M-[" "copy-mode" \
          "Paste" "C-M-]" "paste-buffer" \
          "Copycat Search" "C-M-p" "copy-mode; send-keys /" \
          "SSH Smart" "C-M-a" "run-shell '${ssh-smart-tmux}/bin/ssh-smart-tmux'" \
          "Help" "?" "list-keys"
      ''}
      
      # ============================================================================
      # PANE NAVIGATION (no prefix - Ctrl+Alt)
      # ============================================================================
      
      # Pane navigation (vi-style)
      bind -n C-M-j select-pane -L
      bind -n C-M-k select-pane -D
      bind -n C-M-l select-pane -U
      bind -n C-M-\; select-pane -R
      
      # Alternative pane navigation
      bind -n C-M-f select-pane -L
      bind -n C-M-g select-pane -U
      
      # Window name = Claude Code session title while claude runs in the active pane.
      # Claude sets the pane title (OSC 2) to "<glyph> <session name>": ✳ idle, a braille spinner while busy;
      # the glyph is stripped. A manual rename turns automatic-rename off for that window, as before.
      set -g automatic-rename-format "#{?pane_in_mode,[tmux],#{?#{==:#{pane_current_command},claude},#{=50;s/^[^ ]+ //:pane_title},#{pane_current_command}}}#{?pane_dead,[dead],}"

      # Status bar (tab pills) in the theme colours: stylix's palette on Sway, or the theme's base16 yaml on Plasma
      # homes with terminalThemePlasmaEnable (stylix does not work under Plasma 6; AINF-620).
      ${lib.optionalString themed (tabsBlock + lib.optionalString daneelEnable (lib.concatLines daneelBar.lines))}
      
      # ============================================================================
      # SESSION PERSISTENCE (tmux-continuum)
      # ============================================================================
      
      # Keep tmux server alive even when no sessions exist yet.
      # This prevents systemd start-server from exiting immediately at login.
      set -g exit-empty off

      # Save session every 5 minutes (minimal overhead, better data protection)
      set -g @continuum-save-interval '5'
      
      # Automatically restore sessions when tmux server starts
      set -g @continuum-restore 'on'

      # Allow auto-restore even if the first client attaches later
      set -g @continuum-restore-max-delay '60'
      
      # Automatically save sessions periodically
      set -g @continuum-save 'on'

      # Use a save wrapper to avoid duplicate saves in the same second
      set -g @resurrect-save-script-path "${tmux-resurrect-save-wrapper}/bin/tmux-resurrect-save-wrapper"

      # Restore on first client attach (server may start without a client)
      set-hook -g client-attached "run-shell '${tmux-resurrect-restore-wrapper}/bin/tmux-resurrect-restore-wrapper'"
      # Pill rows: relayout on anything that changes the tab set, a name or the width. Indices [9] so they never replace other hooks.
      # Visiting a tab marks Claude's done/needs-you icon as read.
      set-hook -g 'session-window-changed[9]' 'if -F "#{m/r:^(done|wait)$,#{@claude}}" "set -pu @claude"'
      ${statusRowsHooks daneelEnable}
      run-shell -b '${statusRows daneelEnable}'
      
      # Save on session close/detach to prevent data loss
      # Hook to save when session is closed (all windows in session are closed)
      set-hook -g session-closed "run-shell '${tmux-resurrect-save-wrapper}/bin/tmux-resurrect-save-wrapper quiet'"
      # Hook to save when client detaches (user detaches from tmux)
      set-hook -g client-detached "run-shell '${tmux-resurrect-save-wrapper}/bin/tmux-resurrect-save-wrapper quiet'"
      
      # ============================================================================
      # PROCESS RESTORATION (tmux-resurrect)
      # ============================================================================
      
      # Restore commonly used programs when sessions are restored
      # Programs will be restarted in their default state (no internal state preserved)
      set -g @resurrect-processes 'vim nvim emacs ssh htop btop btm top less man tail watch'
      
      # Special handling for vim/neovim sessions
      # This works with vim-obsession plugin to restore editor state
      set -g @resurrect-strategy-vim 'session'
      set -g @resurrect-strategy-nvim 'session'

      # ---- Claude Code session persistence (docs/akunito/plans/tmux-session-persistence.md) ----
      # Sidecar <save>.claude on every save, resume in the restored panes after restore.sh. The kitty launcher runs
      # restore.sh directly (the client-attached wrapper is not on the boot path), so resurrect's own hooks are used.
      set -g @resurrect-hook-pre-restore-all '${tmux-claude-panes-pre-restore}'
      set -g @resurrect-hook-post-save-layout '${tmux-claude-panes-save} layout'
      set -g @resurrect-hook-post-save-all '${tmux-claude-panes-save} all'
      set -g @resurrect-hook-post-restore-all '${tmux-claude-panes-restore}'
      set -g @save-debounced '${tmux-resurrect-save-debounced}'
      # Shell scrollback comes back after a restore (whole history, capped by history-limit; one tar.gz per save).
      set -g @resurrect-capture-pane-contents 'on'
      set -g @resurrect-pane-contents-area 'full'
      # Layout events -> one save 20 s later. Index [10]: [9] holds tmux-status-rows and set-hook replaces per index.
      # after-kill-window does not exist in 3.6a (window-unlinked fires for it); pane-exited only fires when the
      # process exits by itself (after-kill-pane covers kill-pane). Measured 2026-10-16.
      set-hook -g 'after-new-window[10]' "run-shell -b '${tmux-resurrect-save-debounced}'"
      set-hook -g 'after-split-window[10]' "run-shell -b '${tmux-resurrect-save-debounced}'"
      set-hook -g 'after-kill-pane[10]' "run-shell -b '${tmux-resurrect-save-debounced}'"
      set-hook -g 'window-unlinked[10]' "run-shell -b '${tmux-resurrect-save-debounced}'"
      set-hook -g 'pane-exited[10]' "run-shell -b '${tmux-resurrect-save-debounced}'"
      set-hook -g 'window-renamed[10]' "run-shell -b '${tmux-resurrect-save-debounced}'"
      set-hook -g 'session-created[10]' "run-shell -b '${tmux-resurrect-save-debounced}'"
      
      # SSH session management
      set -g default-command "${pkgs.zsh}/bin/zsh -l"
      set -ga terminal-overrides ",xterm-256color:Tc"

      # Enable kitty image protocol passthrough for ranger previews
      set -g allow-passthrough on
      set -ga terminal-overrides ',xterm-kitty:Tc'

      ${lib.optionalString (systemSettings.swayAppsEnable or false) ''
      # sway-apps tmux shortcuts (generated; edit in the sway-apps GUI / CLI)
      source-file -q ~/.config/tmux/sway-apps.conf
      ''}
    '';
  };

  # Systemd user service to start tmux server at login (Linux only)
  # This ensures the server is running before terminals open, allowing continuum to restore sessions.
  # Persistence behaviour (ExecStop save, ExecStartPost bootstrap, periodic save timer) is gated
  # behind userSettings.tmuxPersistenceEnable so server/LXC profiles don't pick it up.
  systemd.user.services = lib.mkIf (!pkgs.stdenv.hostPlatform.isDarwin) ({
    tmux-server = {
      Unit = {
        Description = "Tmux server";
        After = [ "sway-session.target" "graphical-session.target" ];
        # Never let a home-manager switch restart the running tmux server — that
        # kills the live session and every attached client. Restarts should only
        # happen on real login/reboot. sd-switch honours keep-old = leave running.
        "X-SwitchMethod" = "keep-old";
      };
      Service = {
        Type = "forking";
        Environment = [
          "TMUX_TMPDIR=%t"
          "PATH=${lib.makeBinPath [ pkgs.tmux pkgs.coreutils pkgs.procps pkgs.gnugrep pkgs.gnused pkgs.gawk pkgs.util-linux pkgs.bash pkgs.nettools pkgs.gnutar pkgs.diffutils pkgs.gzip pkgs.findutils pkgs.wl-clipboard ]}" # diffutils/gzip/findutils: resurrect's cmp (files_differ), gzip (pane-contents archive), find (remove_old_backups) — missing until 2026-10-21, every save logged "command not found" and the archive was never written · wl-clipboard: tmux-yank looks for wl-copy in the server's PATH; without it it binds only error stubs and never prefix y/Y (unbound on DESK and X13, AINF-697, 2026-12-13). Our copy-mode-vi y / MouseDragEnd1Pane below are loaded after the plugins and still win
        ];
        # Plasma exports its whole session env into systemd --user (Sway imports a curated list), so the server
        # inherited __NIXOS_SET_ENVIRONMENT_DONE and every pane's `zsh -l` skipped /etc set-environment (gated on it) and
        # kept the PATH above: no clear/atuin/HM tools on DESK_A (2026-11-29, AINF-620). The two __HM_* unsets are
        # defensive (sh.nix envExtra already re-sources hm-session-vars). No-op on Sway (no markers in the manager).
        UnsetEnvironment = [ "__NIXOS_SET_ENVIRONMENT_DONE" "__HM_SESS_VARS_SOURCED" "__HM_ZSH_SESS_VARS_SOURCED" ];
        ExecStartPre = [ "${tmux-resurrect-fix-last}/bin/tmux-resurrect-fix-last" ];
        ExecStart = "${pkgs.tmux}/bin/tmux -f %h/.config/tmux/tmux.conf start-server";
        Restart = "on-failure";
      } // lib.optionalAttrs (userSettings.tmuxPersistenceEnable or false) {
        ExecStartPost = [ "${tmux-bootstrap-session}/bin/tmux-bootstrap-session" ];
        # CRITICAL: save before systemd kills tmux on reboot/shutdown. This is what
        # gives reboot-persistence — continuum's auto-save alone is not sufficient.
        ExecStop = [ "${tmux-save-on-stop}/bin/tmux-save-on-stop" ];
        TimeoutStopSec = "20";
        KillMode = "mixed";
      };
      Install = {
        WantedBy = [ "sway-session.target" "graphical-session.target" ];
      };
    };
  } // lib.optionalAttrs (userSettings.tmuxPersistenceEnable or false) {
    # Timer-driven periodic save — decoupled from tmux's status-right hack,
    # which our extraConfig overrides and therefore disables continuum's auto-save.
    tmux-resurrect-save = {
      Unit = {
        Description = "Periodic tmux-resurrect save";
        After = [ "tmux-server.service" ];
        Requisite = [ "tmux-server.service" ];
      };
      Service = {
        Type = "oneshot";
        # CRITICAL: without TMUX_TMPDIR the wrapper can't find the server socket
        # (it lives under %t=/run/user/$UID, not /tmp), so it sees zero sessions
        # and skips EVERY periodic save — leaving 'last' to be updated only by the
        # racy detach/shutdown hooks. PATH is needed because resurrect's save.sh
        # shells out to `tmux`/`pgrep`. Mirror tmux-server.service's environment.
        Environment = [
          "TMUX_TMPDIR=%t"
          "PATH=${lib.makeBinPath [ pkgs.tmux pkgs.coreutils pkgs.procps pkgs.gnugrep pkgs.gnused pkgs.gawk pkgs.util-linux pkgs.bash pkgs.nettools pkgs.gnutar pkgs.diffutils pkgs.gzip pkgs.findutils ]}" # diffutils/gzip/findutils: resurrect's cmp (files_differ), gzip (pane-contents archive), find (remove_old_backups) — missing until 2026-10-21, every save logged "command not found" and the archive was never written
        ];
        # "quiet": without it resurrect's save.sh runs a "Saving..." spinner + "Tmux environment saved!" in the
        # status line, and a key pressed while that message is up only dismisses it — keystrokes typed during the
        # 5-min save were swallowed (seen 2026-10-14). The prefix+C-s manual save keeps its message.
        ExecStart = "${tmux-resurrect-save-wrapper}/bin/tmux-resurrect-save-wrapper quiet";
      };
    };
  });

  # tmux 3.6 (--enable-systemd) runs every pane in its own transient tmux-spawn-<uuid>.scope (app.slice,
  # SendSIGHUP=yes). Without this drop-in the scopes and tmux-server.service stop in parallel at shutdown: measured
  # 2026-10-21 13:03:53 the shells got SIGHUP, tmux destroyed every session within ~20 ms, and the ExecStop save found
  # nothing to save (the detach save a moment earlier wrote a 0-row sidecar). Before= makes systemd stop tmux-server
  # first, so ExecStop saves with every pane alive. Prefix drop-ins apply to transient units since systemd 252 and a
  # daemon-reload (sd-switch runs one on every sync-user.sh) reloads the already running scopes too. Not a unit file
  # (HM's systemd module merges into xdg.configFile, sd-switch ignores the .d prefix dir — no restarts).
  xdg.configFile = lib.mkIf (!pkgs.stdenv.hostPlatform.isDarwin && (userSettings.tmuxPersistenceEnable or false)) {
    "systemd/user/tmux-spawn-.scope.d/10-save-before-kill.conf".text = ''
      [Unit]
      Before=tmux-server.service
      [Scope]
      # Stray pane processes (anything ignoring SIGHUP) die at 15 s, not at the manager's default: a gpg-agent
      # auto-started by claude-sync's ssh at shutdown held a scope for 90 s on every reboot (measured 2026-10-21).
      TimeoutStopSec=15s
    '';
  };

  systemd.user.timers = lib.mkIf (!pkgs.stdenv.hostPlatform.isDarwin && (userSettings.tmuxPersistenceEnable or false)) {
    tmux-resurrect-save = {
      Unit = { Description = "Periodic tmux-resurrect save timer"; };
      Timer = {
        OnBootSec = "5min";
        OnUnitActiveSec = "5min";
        Unit = "tmux-resurrect-save.service";
      };
      Install = { WantedBy = [ "timers.target" ]; };
    };
  };

  # Launchd agent for tmux server on macOS
  launchd.agents = lib.mkIf pkgs.stdenv.hostPlatform.isDarwin {
    tmux-server = {
      enable = true;
      config = {
        Label = "org.tmux.server";
        ProgramArguments = [ "${pkgs.tmux}/bin/tmux" "start-server" ];
        RunAtLoad = true;
        KeepAlive = false;
      };
    };
  };
}

