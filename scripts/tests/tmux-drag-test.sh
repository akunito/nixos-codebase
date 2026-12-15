#!/usr/bin/env bash
# Dragging a tab of the bar (nix/tmux/drag.nix of Daneel, pinned in user/app/daneel/daneel.nix), with the mouse of a terminal: an outer tmux. Only private servers,
# with a HOME of their own: nothing here reaches the live one or ~/.tmux/resurrect.
#   scripts/tests/tmux-drag-test.sh        CONF=<tmux.conf>: this one and not a build of the tree
set -uo pipefail
export LC_ALL=C.UTF-8
repo=$(cd "$(dirname "$0")/../.." && pwd)
T=$(mktemp -d /tmp/td.XXXXXX) || exit 1
pass=0 fail=0 H=30 Y=29
ok() { if [ "$1" = 0 ]; then pass=$((pass + 1)); echo "ok   $2"; else fail=$((fail + 1)); echo "FAIL $2"; fi; }
# The clients too have the lab's HOME and runtime dir: on 3.8a a job that a command starts may take its client's (a save's lock files
# landed in the real runtime dir, 2026-12-13).
lab() { env -i HOME="$T/home" XDG_RUNTIME_DIR="$T/home/run" PATH="$PATH" LANG=C.UTF-8 LC_ALL=C.UTF-8 SHELL=/bin/sh TERM=xterm-256color TERMINFO_DIRS="${TERMINFO_DIRS:-}" "$@"; }
out() { lab tmux -S "$T/out" -f /dev/null "$@"; }
in_() { lab tmux -S "$T/in" "$@"; }
stop() { tmux -S "$T/out" kill-server 2>/dev/null; tmux -S "$T/in" kill-server 2>/dev/null; rm -f "${T:?}/in" "${T:?}/out"; }
trap 'stop; sleep 0.3; rm -rf -- "${T:?}"' EXIT
unset TMUX TMUX_PANE
conf=${CONF:-$(nix build --impure --out-link "$T/new" --print-out-paths -f "$repo/tests/tmux-daneel.nix" --argstr repo "$repo")/on.conf} || exit 1

# WIDTH TAB...: a server with these tabs in a session, and a terminal that shows it. What is in a pane says the keys it gets.
start() {
  local w=$1 n=1 t; shift; stop; rm -rf -- "${T:?}/home"; mkdir -p "$T/home/run" "$T/home/.config/daneel"
  echo "{\"self\":{\"name\":\"host-a\"},\"tmux\":{\"socket\":\"$T/in\"}}" >"$T/home/.config/daneel/config.json"
  { echo "source-file $conf"
    for h in after-new-window after-split-window after-kill-pane window-unlinked pane-exited window-renamed session-created; do echo "set-hook -gu '$h[10]'"; done
    echo "set -g default-shell /bin/sh"; echo "set -g default-command ''"; echo "setw -g automatic-rename off"; echo "set -g status-interval 0"; echo 'set -g exit-empty off'; } >"$T/conf"
  env -i HOME="$T/home" XDG_RUNTIME_DIR="$T/home/run" PATH="$PATH" LANG=C.UTF-8 LC_ALL=C.UTF-8 SHELL=/bin/sh TERM=xterm-256color TERMINFO_DIRS="${TERMINFO_DIRS:-}" \
    tmux -S "$T/in" -f "$T/conf" new-session -d -s main -x "$w" -y $H -n "$1" /bin/sh
  shift; for t in "$@"; do n=$((n + 1)); in_ new-window -d -t "main:$n" -n "$t" /bin/sh; done
  out new-session -d -s o -x "$w" -y $H "exec env -u TMUX TERM=xterm-256color tmux -S $T/in attach -t main"; out set -g status off; out set -ga terminal-overrides ',*:Tc'
  for _ in $(seq 40); do out capture-pane -p -t o | tail -n 5 | grep -q "${*: -1}" && break; sleep 0.1; done; sleep 0.5
}
ev() { out send-keys -t o -l "$(printf '\033[<%s;%s;%s%s' "$1" "$2" "$3" "$4")"; sleep "${5:-0.08}"; }
press() { ev 0 "$1" "${2:-$Y}" M; }
to() { ev 32 "$1" "${2:-$Y}" M "${3:-0.08}"; }
release() { ev 0 "$1" "${2:-$Y}" m 0.3; }
drag() { local a=$1 b=$2 s=1; [ "$b" -ge "$a" ] || s=-1; while [ "$a" != "$b" ]; do a=$((a + s)); ev 32 "$a" "${3:-$Y}" M 0.03; done; } # every cell, as a hand does
screen() { out capture-pane -p -t o; }
bar() { screen | tail -n "${1:-2}"; }
x_of() { local b; b=$(bar 2 | head -1); case $b in *"$1"*) b=${b%%"$1"*}; echo $((${#b} + 1)) ;; *) echo 1; echo "there is no $1 in: $b" >&2 ;; esac; }
order() { in_ list-windows -t main -F '#{window_name}#{?#{!=:#{window_panes},1},/#{window_panes},}' | tr '\n' ' '; }
current() { in_ display -p -t main: '#{window_name}'; }
state() { in_ show-environment -gh | grep -E '^DND_(S|L|T|Z|H)=' | tr '\n' ' '; }
is() { [ "$1" = "$2" ] || { echo "     is:  $1"; echo "     not: $2"; false; }; }
still() { is "$(state)" "" && is "$(in_ display -p -t main: '#{pane_in_mode}')" 0 && is "$(in_ list-panes -s -t main -f '#{pane_floating_flag}' | wc -l)" 0 && in_ list-clients -F '#{client_key_table}' | grep -qx root; }
wide=bbbbbbbbbbbbbb

# ---- a click
start 120 api web mobile infra docs
x=$(x_of '3 mobile'); press "$x"; is "$(current)" api; ok $? "a press selects nothing yet"; release "$x"; is "$(current)" mobile && still; ok $? "a click selects the tab"
x=$(x_of '2 web'); press "$x"; to $((x + 1)); is "$(bar 2 | grep -c 'release outside')" 0; a=$?; release $((x + 1)); [ $a = 0 ] && is "$(current)" web && is "$(order)" "api web mobile infra docs " && still; ok $? "a hand that shakes for a cell clicks (12)"
x=$(x_of '4 infra'); press "$x"; release "$x"; y=$(x_of '1 api'); press "$y"; release "$y"; is "$(current)" api && still; ok $? "two fast clicks on two tabs (7)"
x=$(x_of '4 infra'); press "$x"; release "$x"; press "$x"; release "$x"; press "$x"; release "$x"; is "$(current)" infra && still; ok $? "three on one"

# ---- a drag along the bar
start 120 a "$wide" c d e
x=$(x_of '1 a'); y=$(x_of "2 $wide"); press "$x"; in_ set-hook -g window-layout-changed "run-shell -b 'echo layout >>$T/hooks'"
seen=; a=$x; while [ "$a" -lt $((y + 15)) ]; do a=$((a + 1)); ev 32 $a $Y M 0.03; p=$(in_ show-environment -gh DND_P 2>/dev/null); [ "$p" = "${seen##* }" ] || seen+=" $p"; done
is "$seen" " DND_P=1 DND_P=2 DND_P=3"; ok $? "over a wide tab the caret goes before it, then after it, and nothing back and forth (1)"
is "$(order)" "a $wide c d e "; ok $? "and nothing has moved yet"
release $a; is "$(order)" "$wide a c d e " && is "$(current)" a && still; ok $? "the release moves it, and it is the current one (3, 4)"
start 120 api web mobile infra docs
x=$(x_of '1 api'); y=$(x_of '4 infra'); press "$x"; drag "$x" $((y + 9)); release $((y + 9)); is "$(order)" "web mobile infra api docs "; ok $? "over two tabs to behind the third: it goes there, nothing is swapped"
is "$(in_ list-windows -t main -F '#{window_index}' | tr '\n' ' ')" "1 2 3 4 5 "; ok $? "no gap in the numbers (14)"
x=$(x_of '5 docs'); y=$(x_of '1 web'); press "$x"; drag "$x" "$y"; release "$y"; is "$(order)" "docs web mobile infra api "; ok $? "and back to the first place"
x=$(x_of '2 web'); press "$x"; drag "$x" 100; release 110; is "$(order)" "docs mobile infra api web "; ok $? "a release on the blank part of the bar is where the gap was"
x=$(x_of '3 infra'); y=$(x_of '│'); press "$x"; drag "$x" $((y - 3)); release $((y - 3)); is "$(order)" "infra docs mobile api web "; ok $? "as far as the counts: it is the first (9)"
in_ set -g renumber-windows off; in_ kill-window -t main:2; n=$(in_ list-windows -t main -F x | wc -l); x=$(x_of '1 infra'); press "$x"; drag "$x" 100; release 100; is "$(in_ list-windows -t main -F x | wc -l)" "$n" && is "$(in_ display -p -t 'main:{end}' '#{window_name}')" infra; ok $? "with a gap in the numbers before"

# ---- what is seen meanwhile
start 120 api web mobile infra docs
x=$(x_of '2 web'); w=$(x_of '3 mobile'); press "$x"; to $((x + 2)); first=$(bar 2)
is "$(head -1 <<<"$first" | grep -c web)" 0 && head -1 <<<"$first" | grep -q 'release outside the bar cancels' && sed -n 2p <<<"$first" | grep -q '2 web'; ok $? "lifted: the tab is under the bar and not in it"
is "$(head -1 <<<"$first" | sed 's/[^3]*3 mobile.*//' | wc -c)" 1; is "$(x_of '3 mobile')" "$w"; ok $? "and its place is kept"
g=$(sed -n 2p <<<"$first"); g=${g%%2 web*}; to $((x + 9)); h=$(sed -n 2p <<<"$(bar 2)"); h=${h%%2 web*}; is $((${#h} - ${#g})) 7; ok $? "it follows the pointer, cell by cell"
y=$(x_of '4 infra'); to "$y"; sleep 0.1; is "$(in_ show-environment -gh DND_T 2>/dev/null)" ""; ok $? "on a tab for a moment: no target yet"
sleep 0.45; l=$(bar 2); grep -q 'infra ⇄' <<<"$l" && ! grep -q ┃ <<<"$l"; ok $? "resting on it: it is the target"
to $((y + 3)); l=$(bar 2); grep -q 'infra.*⇄' <<<"$l"; r=$?; to 100; l=$(bar 2); grep -q ⇄ <<<"$l"; [ $? = 1 ] && [ $r -le 1 ]; ok $? "and off it: no more"
out send-keys -t o Escape; sleep 0.7; release 100; sleep 0.4
# the caret: in the blank between two tabs, so that nothing moves
x=$(x_of '2 web'); press "$x"; drag "$x" $((x + 4)); w=$(bar 2 | head -1); y=$(x_of '3 mobile'); to $((y + 6)); l=$(bar 2 | head -1)
grep -q 'mobile.┃.4 infra' <<<"$l" && is "${#l}" "${#w}"; ok $? "on the far half of a tab: the caret after it, and the line as long as before"
to $((x + 1)); is "$(bar 2 | head -1 | grep -c ┃)" 0; ok $? "on its own place: no caret"
release 100

# ---- the menu
pick() { # SOURCE TARGET KEY
  local x y; x=$(x_of "$1"); y=$(x_of "$2"); [ "$y" -gt "$x" ] || y=$((y + ${#2} - 1)); press "$x"; drag "$x" "$y"; sleep 0.5; release "$y"; screen | grep -q 'Swap places' || { echo "no menu"; screen | tail -3; }; out send-keys -t o "$3"; sleep 0.5; }
start 120 api web mobile infra docs
pick '2 web' '4 infra' q; is "$(order)" "api web mobile infra docs " && still; ok $? "menu: cancel"
pick '2 web' '4 infra' Escape; is "$(order)" "api web mobile infra docs " && still; ok $? "menu: Escape"
pick '2 web' '4 infra' s; is "$(order)" "api infra mobile web docs " && still; ok $? "menu: swap"
pick '1 api' '4 web' i; is "$(order)" "infra mobile web api docs " && still; ok $? "menu: insert after it, from the left"
pick '5 docs' '2 mobile' i; is "$(order)" "infra mobile docs web api " && still; ok $? "menu: insert after it, from the right (board Drag-target)"
pick '3 docs' '4 web' '|'; is "$(order)" "infra mobile web/2 api " && is "$(current)" web && still; ok $? "menu: split right into it"
is "$(in_ list-panes -t main: -F '#{pane_left}' | sort -n | head -1) $(in_ list-panes -t main: -f '#{!=:#{pane_left},0}' | wc -l)" "0 1"; ok $? "and it is at the right"
pick '1 infra' '4 api' -; is "$(order)" "mobile web/2 api/2 " && is "$(in_ list-panes -t main: -f '#{!=:#{pane_top},1}' | wc -l)" 1; ok $? "menu: split below into it"
in_ new-session -d -s other /bin/sh; pick '1 mobile' '3 api' '#'; screen | grep -q other && ! screen | grep -q _dnl_; r=$?; out send-keys -t o Down Enter; sleep 0.5; [ $r = 0 ] && is "$(in_ list-windows -t other -f '#{==:#{window_name},mobile}' | wc -l)" 1; ok $? "menu: link into a session"
in_ kill-session -t other

# ---- over a pane
start 120 api web mobile infra docs
at() { in_ list-panes -t main: -f '#{pane_floating_flag}' -F '#{pane_left},#{pane_top} #{pane_width}x#{pane_height}'; }
lifted=0
lift() { local x; x=$(x_of "$1"); press "$x"; drag "$x" $((x + 4)); in_ show-environment -gh DND_L >/dev/null 2>&1 || { echo "     $1 was not lifted"; lifted=$((lifted + 1)); }; }
lift '2 web'; to 60 12; is "$(in_ display -p -t main: '#{pane_in_mode}')" 0; a=$?; bar 2 | grep -q 'esc cancels · release in a zone drops'; b=$?; s=$(at); release 60 12; [ $a = 0 ] && [ $b = 0 ] && is "$s" "0,0 119x27" && is "$(order)" "web api mobile infra docs " && still && is "$(current)" web; ok $? "in the middle of the pane: a swap, shown over all of it, and no copy mode (4, 5)"
in_ swap-window -s main:1 -t main:2; in_ select-window -t main:1
for e in "left 3 12 0,0" "right 118 12 60,0" "above 60 2 0,0" "below 60 26 0,14"; do
  set -- $e; lift '2 web'; to 60 12; to "$2" "$3"; sleep 0.2; s=$(at); bar 2 | grep -q "split $1" && [ "${s%% *}" = "$4" ] && is "$(wc -l <<<"$s")" 1; ok $? "at the edge $1: a shadow there ($s)"
  to 60 12; sleep 0.1; is "$(at)" "0,0 119x27"; ok $? "and back in the middle: the swap"; out send-keys -t o Escape; sleep 0.6; release 60 12
done
lift '2 web'; to 60 12; to 118 12; to 119 12; to 60 26; sleep 0.2; is "$(at | wc -l)" 1; ok $? "from an edge to another: one shadow"; release 60 26
is "$(order)" "api/2 mobile infra docs " && is "$(in_ list-panes -t main:1 -F '#{pane_top}' | sort -n | tail -1)" 15 && still; ok $? "released at the edge below: split there"
lift '2 mobile'; to 60 6; to 2 6; release 2 6; is "$(order)" "api/3 infra docs " && is "$(in_ list-panes -t main:1 -F '#{pane_left},#{pane_top}' | sort | tr '\n' ' ')" "0,1 0,15 61,1 " && still; ok $? "in a window of two panes, at the left edge of the one above"
lift '1 api'; to 60 12; is "$(at)" ""; to 3 12; sleep 0.2; is "$(at)" ""; release 3 12; is "$(order)" "api/3 infra docs " && still; ok $? "the window that is seen goes not into itself"
in_ set -w -t main:2 @daneel_host host-b; lift 'host-b'; to 60 12; to 3 12; sleep 0.2; is "$(at)" ""; release 3 12; is "$(order)" "api/3 infra docs " && still; ok $? "nor does a tab of another machine go into a window"
lift 'host-b'; to 30 6; sleep 0.2; is "$(at)" "0,1 60x13"; ok $? "but it may swap"; out send-keys -t o Escape; sleep 0.6; release 30 6

# ---- programs and copy mode see nothing of it
start 120 api web mobile
in_ respawn-pane -k -t main:1 "printf '\033[?1002h\033[?1006h'; stty raw -echo; exec cat -v >$T/keys"; sleep 0.4; : >"$T/keys"
lift '2 web'; to 60 12; to 61 12; to 100; release 100; sleep 0.3; is "$(cat "$T/keys")" "" && still; ok $? "a program that wants the mouse gets no event of it (6)"
in_ select-window -t main:1; in_ send-keys -t main:1 -l x; press 60 12; release 60 12; sleep 0.3; grep -q '\^\[\[<0;60;12M' "$T/keys"; ok $? "and the ones that are its own it gets"
start 120 api web mobile
in_ set-buffer keep; in_ copy-mode -t main:1; lift '2 web'; to 60 12; to 50 14; to 100; release 100; is "$(in_ show-buffer)" keep && is "$(state)" "" && is "$(in_ display -p -t main:1 '#{pane_in_mode} #{selection_present}')" "1 0"; ok $? "nor does a pane in copy mode"
in_ send-keys -t main:1 -X cancel; lift '2 web'; to 60 12; to $((Y)) $Y; to 40; release 40; still; ok $? "into a pane and back to the bar: it is still a drag (5)"
out send-keys -t o -l "$(printf '\033[<0;5;5M\033[<32;20;5M\033[<32;25;5M')"; sleep 0.3; is "$(in_ display -p -t main: '#{pane_in_mode}')" 1; ok $? "a selection in a pane is what it was"; release 25 5; in_ send-keys -t main: -X cancel 2>/dev/null

# ---- how it ends
start 120 api web mobile infra
lift '2 web'; out send-keys -t o Escape; sleep 0.7; still; r=$?; to 90; release 90; [ $r = 0 ] && is "$(order)" "api web mobile infra " && still; ok $? "Escape cancels"
lift '2 web'; to 60 12; to 118 12; sleep 0.2; x=$(x_of '4 infra'); press "$x"; sleep 0.2; still; ok $? "a release that never came: the next press ends it (for tmux it is the release)"; release "$x"; sleep 0.4
x=$(x_of '4 infra'); press "$x"; release "$x"; is "$(current)" infra; ok $? "and the one after that is a click"
lift '2 web'; press 60 12; release 60 12; still; ok $? "a press in a pane ends it as well (for tmux it is the release: here a swap)"
start 120 api web mobile infra
in_ select-window -t main:4; in_ respawn-pane -k -t main:4 "stty raw -echo; exec cat -v >$T/keys"; sleep 0.3; lift '2 web'; out send-keys -t o -l q; sleep 0.2; still && is "$(cat "$T/keys")" q; ok $? "a key ends it, and gets to the pane"
start 120 api web mobile infra
lift '2 web'; in_ kill-window -t main:2; sleep 0.2; to 60; release 60; still && is "$(order)" "api mobile infra "; ok $? "its window goes meanwhile"
lift '2 mobile'; to 60 12; to 118 12; sleep 0.2; is "$(at | wc -l)" 1 || echo '     no shadow to kill'; in_ kill-pane -t "$(in_ list-panes -s -t main -f '#{pane_floating_flag}' -F '#{pane_id}')"; to 100; release 100; still; ok $? "its shadow goes meanwhile"

# ---- several lines, few columns, another terminal
start 45 one two three four five six seven eight nine
rows() { in_ list-windows -t main -F '#{@row}' | tr '\n' ' '; }
n=$(in_ show -v -t main status); yy=$((H - n + 1)); Y=$yy; x=$(bar "$n" | head -1 | grep -o '.*1 one' | wc -m); release "$x"
press $((x - 3)) $yy; to $((x + 2)) $yy; to 10 $((yy + 1)); sleep 0.2; is "$(in_ show -v -t main status)" "$n"; ok $? "to another line: as many lines as before"
b=$(bar "$n"); for t in two three four five six seven eight nine; do grep -q "$t" <<<"$b" || echo "$t"; done >"$T/lost"; is "$(cat "$T/lost")" ""; ok $? "and every tab can be seen"
release 10 $((yy + 1)); sleep 0.5; [ "$(order)" != "one two three four five six seven eight nine " ] && is "$(rows | tr ' ' '\n' | sed '/^$/d' | sort -nc 2>&1)" "" && still; ok $? "it goes to that line, and the lines are in order (8)"
Y=29; start 120 api web mobile
out new-window -d -t o: "exec env -u TMUX TERM=xterm-256color tmux -S $T/in attach -f ignore-size -t main"; sleep 1; lift '2 web'; to 100; for c in $(in_ list-clients -F '#{client_name}'); do in_ refresh-client -S -t "$c"; done; sleep 0.3; is "$(out capture-pane -p -t o:1 | grep -c 'release outside')" 0 && bar 2 | grep -q 'release outside'; ok $? "another terminal on the session shows nothing of it (11)"; release 100

# ---- renaming (board Rename): Daneel's line over the machines line, the old name selected
start 120 api web mobile
dbl() { ev 0 "$1" $Y M 0.03; ev 0 "$1" $Y m 0.03; ev 0 "$1" $Y M 0.03; ev 0 "$1" $Y m 0.03; } # within tmux's 300 ms
x=$(x_of '2 web'); dbl "$x"; sleep 0.8
l=$(bar 2); grep -q 'rename 2 web › web' <<<"$(tail -1 <<<"$l")" && head -1 <<<"$l" | grep -q '2 web' && is "$(in_ show-environment -gh DANEEL_RENAMING 2>/dev/null)" "DANEEL_RENAMING=$(in_ display -p -t main:2 '#{window_id}')"; ok $? "a double click: the line over the machines, and the tab marked"
out send-keys -t o -l 'docs#[bg=red]'; out send-keys -t o Enter; sleep 0.6
is "$(in_ display -p -t main:2 '#{window_name}')" 'docs#[bg=red]' && is "$(in_ show-environment -gh DANEEL_RENAMING 2>/dev/null)" "" && bar 2 | tail -1 | grep -q 'daneel is not running'; ok $? "typed over the old name; Enter saves it as it was typed, and the line is gone"
bar 2 | head -1 | grep -qF '2 docs#[bg=red]'; ok $? "and the tab shows it as text: a name never styles the bar"
x=$(x_of '2 docs'); ev 2 "$x" $Y M 0.1; ev 2 "$x" $Y m 0.5; screen | grep -qF 'docs#[bg=red]'; r=$?; out send-keys -t o Escape; sleep 0.8; ok $r "nor the title of its menu" # Escape waits for escape-time
x=$(x_of '3 mobile'); dbl "$x"; sleep 0.8; out send-keys -t o Left; out send-keys -t o -l 2; out send-keys -t o Escape; sleep 0.6
is "$(in_ display -p -t main:3 '#{window_name}')" mobile && is "$(in_ show-environment -gh DANEEL_RENAMING 2>/dev/null)" ""; ok $? "Escape keeps the old one"
x=$(x_of '1 api'); ev 2 "$x" $Y M 0.1; ev 2 "$x" $Y m 0.5; out send-keys -t o r; sleep 0.8; out send-keys -t o End; out send-keys -t o -l -- -v2; out send-keys -t o Enter; sleep 0.6
is "$(in_ display -p -t main:1 '#{window_name}')" api-v2; ok $? "the menu's Rename…: the same line; End keeps the name"

# ---- the counts (as Daneel draws them, each a range of its own): a click on one opens the panel with only those
start 120 api web
in_ set-environment -gh DANEEL_UNTIL $(( $(date +%s) + 600 ))
in_ set-environment -gh DANEEL_COUNTS '#[range=user|daneel-asks]!1#[range=user|daneel-error] ✗0#[range=user|daneel-done] ✓2#[range=user|daneel-working] ⧗3#[range=user|daneel]    '
for c in $(in_ list-clients -F '#{client_name}'); do in_ refresh-client -S -t "$c"; done; sleep 0.3
for s in 'asks !1' 'done ✓2' 'working ⧗3' 'error ✗0'; do
  x=$(x_of "${s#* }"); ev 0 "$x" $Y M 0.05; ev 0 "$x" $Y m 0.4
  in_ show-messages | grep "key MouseDown1Status: display-popup" | head -1 | grep -q "daneel panel ${s% *}\""; ok $? "a click on ${s#* }: the panel with only what ${s% *}"
  for c in $(in_ list-clients -F "#{client_name}"); do in_ display-popup -C -c "$c"; done; in_ clear-history 2>/dev/null; sleep 0.3
done
x=$(x_of '│'); ev 0 $((x - 2)) $Y M 0.05; ev 0 $((x - 2)) $Y m 0.4; in_ show-messages | grep "key MouseDown1Status: display-popup" | head -1 | grep -q 'daneel panel"'; ok $? "on the rest of the pill: all of it"; for c in $(in_ list-clients -F "#{client_name}"); do in_ display-popup -C -c "$c"; done
# the tab menu says what Mark seen did
[ -e "$T/claude" ] || cp "$(readlink -f "$(command -v bash)")" "$T/claude"; in_ respawn-pane -k -t main:2 "$T/claude -c 'read -r x'"; sleep 0.3; in_ set -p -t main:2 @claude done
x=$(x_of '2 web'); ev 2 "$x" $Y M 0.1; ev 2 "$x" $Y m 0.5; out send-keys -t o x; sleep 0.3
is "$(in_ show -pqv -t main:2 @claude)" "" && screen | grep -q 'web · seen'; ok $? "Mark seen in the menu: it is, and the bar says so"
# Snooze 15 m (board Menu): only on a tab that asks; it runs `daneel snooze @WINDOW` for the client that chose it, which says what came of it
# (no service runs in this test: that is what it says)
sleep 1.6; in_ set -p -t main:2 @claude ask; sleep 0.3
x=$(x_of '2 web'); ev 2 "$x" $Y M 0.1; ev 2 "$x" $Y m 0.5; s=$(screen); out send-keys -t o z; sleep 1.2
grep -q 'Snooze 15 m' <<<"$s" && in_ show-messages | grep -q 'no service is running'; ok $? "Snooze 15 m in the menu of a tab that asks: it asks Daneel, and says what came of it"
in_ set -p -t main:2 @claude done; sleep 0.3; n=$(in_ show-messages | grep -c 'no service is running')
x=$(x_of '2 web'); ev 2 "$x" $Y M 0.1; ev 2 "$x" $Y m 0.5; out send-keys -t o z; sleep 1.2; out send-keys -t o Escape; sleep 0.8
is "$(in_ show-messages | grep -c 'no service is running')" "$n"; ok $? "on a tab that does not ask, it is greyed and z does nothing"
# a snoozed ask (board Legend "◷ 15 m snoozed"): Daneel names it in DANEEL_SNOOZED, this machine's by pane id, another's as its tab's target
in_ set -p -t main:2 @claude ask; p2=$(in_ display -p -t main:2 '#{pane_id}')
in_ set-environment -gh DANEEL_UNTIL $(( $(date +%s) + 600 )); in_ set-environment -gh DANEEL_SNOOZED " $p2 "
for c in $(in_ list-clients -F '#{client_name}'); do in_ refresh-client -S -t "$c"; done; sleep 0.4
l=$(bar 2 | head -1); grep -q '2 web ◷' <<<"$l" && ! grep -q '2 web !' <<<"$l"; ok $? "a snoozed ask: ◷ on its tab, not the ! plate"
x=$(x_of '2 web'); ev 2 "$x" $Y M 0.1; ev 2 "$x" $Y m 0.5; s=$(screen); out send-keys -t o Escape; sleep 0.8
grep -q 'Unsnooze' <<<"$s" && ! grep -q 'Snooze 15 m' <<<"$s"; ok $? "and its menu offers Unsnooze"
in_ set-environment -gh DANEEL_UNTIL $(( $(date +%s) - 5 )); for c in $(in_ list-clients -F '#{client_name}'); do in_ refresh-client -S -t "$c"; done; sleep 0.4
bar 2 | head -1 | grep -q '2 web !'; ok $? "once Daneel's line is out of date, the snooze is not believed: ! again"
in_ set-environment -gh DANEEL_UNTIL $(( $(date +%s) + 600 )); in_ set-environment -gh DANEEL_SNOOZED " "
in_ new-window -d -t main:3 /bin/sh; sleep 0.2; in_ set -w -t main:3 @daneel_host host-b; in_ set -w -t main:3 @daneel_target host-b/1-2/7; in_ select-pane -t main:3 -T 'ask|far'
in_ set-environment -gh DANEEL_SNOOZED " host-b/1-2/7 "; for c in $(in_ list-clients -F '#{client_name}'); do in_ refresh-client -S -t "$c"; done; sleep 0.4
l=$(bar 2 | head -1); grep -q 'far ◷' <<<"$l" && grep -q '2 web !' <<<"$l" || echo "     bar: $l"; grep -q 'far ◷' <<<"$l" && grep -q '2 web !' <<<"$l"; ok $? "another machine's snoozed ask: ◷ on the tab that shows it, by its target"
in_ kill-window -t main:3; in_ set -pu -t main:2 @claude; in_ set-environment -gh DANEEL_SNOOZED " "

# ---- past four lines the last one scrolls (board Main, narrow terminal): arrows with the most urgent state each hides
start 45 $(seq -f 'tab%g' 1 30)
[ -e "$T/claude" ] || cp "$(readlink -f "$(command -v bash)")" "$T/claude"
for i in 5 20; do in_ respawn-pane -k -t main:$i "$T/claude -c 'read -r x'"; done; sleep 0.3
in_ set -p -t main:20 @claude ask; in_ select-window -t main:1; sleep 0.6
l=$(bar 5 | sed -n 4p); grep -q '12 tab12' <<<"$l" && ! grep -q 'tab13' <<<"$l" && grep -q '! *›' <<<"$l" && ! grep -q '‹' <<<"$l"; ok $? "the last line: what fits, and › says one of the hidden asks"
in_ select-window -t main:28; sleep 0.6
l=$(bar 5 | sed -n 4p); grep -q '‹.*28 tab28.*›' <<<"$l" && ! grep -q 'tab12' <<<"$l"; ok $? "the current tab is always in it, with an arrow on each side"
in_ set -p -t main:20 @claude ask; in_ set -p -t main:5 @claude done; sleep 0.3
l=$(bar 5 | sed -n 4p); grep -q '‹!' <<<"$l"; ok $? "‹ says the asking one is now on the left"
x=$(( $(grep -o '^.*‹' <<<"$l" | wc -m) )); ev 0 "$x" $((H - 1)) M 0.05; ev 0 "$x" $((H - 1)) m 0.6
is "$(current)" tab26 && bar 5 | sed -n 4p | grep -q '26 tab26'; ok $? "a click on ‹ goes to the nearest hidden tab, and it is in sight"
start 200 $(seq -f 'tab%g' 1 30)
is "$(in_ show -qv -t main @scroll_l)$(in_ show -qv -t main @scroll_r)" "" && ! bar 5 | grep -q '[‹›]'; ok $? "with room for all: no arrows, and no layout on every change of tab"

# ---- the context chip (board Main "ctx 84%"): the status line command writes it, the current tab shows it
start 64 api web
[ -e "$T/claude" ] || cp "$(readlink -f "$(command -v bash)")" "$T/claude"
in_ respawn-pane -k -t main:1 "$T/claude -c 'read -r x'"; sleep 0.3; p=$(in_ display -p -t main:1 '#{pane_id}')
# TMUX names the lab server: the script must never reach the live one
ctxline() { printf '%s' "$1" | env TMUX="$T/in,1,0" TMUX_PANE="$p" sh "$(dirname "$0")/../../.claude/hooks/tmux-claude-ctx.sh"; }
ctxline '{"context_window":{"used_percentage":83.7}}'; sleep 0.3
is "$(in_ show -pqv -t "$p" @claude_ctx)" 83 && bar 2 | head -1 | grep -q '1 api.*ctx 83%' && ! bar 2 | head -1 | grep -q 'web.*ctx'; ok $? "the status line writes 83, the current tab shows ctx 83%"
ctxline '{"context_window":{"used_percentage":null}}'; ctxline 'not json'; is "$(in_ show -pqv -t "$p" @claude_ctx)" 83; ok $? "nothing to say: the number stays, and the line never fails"
# In Claude's fullscreen TUI a status line takes its row even when it prints nothing (measured, 2.1.337): so it always prints one line that says something.
plain() { sed 's/\x1b\[[0-9;]*m//g'; }
is "$(ctxline '{"context_window":{"used_percentage":83.7}}' | plain)" "ctx 83%" && is "$(ctxline '{"context_window":{"used_percentage":null}}' | plain)" "ctx 83%" && is "$(ctxline 'not json' | plain)" "ctx 83%"; ok $? "the line Claude shows: ctx 83%, also when this message says nothing"
is "$(printf '%s' '{"context_window":{"used_percentage":91}}' | env -u TMUX -u TMUX_PANE sh "$(dirname "$0")/../../.claude/hooks/tmux-claude-ctx.sh" | plain)" "ctx 91%" && is "$(printf x | env -u TMUX -u TMUX_PANE sh "$(dirname "$0")/../../.claude/hooks/tmux-claude-ctx.sh" | plain)" "ctx –"; ok $? "outside tmux: the line still, and a dash before the first number"
ctxline '{"context_window":{"used_percentage":85}}' | grep -q $'\x1b\[38;2;230;192;123m85%' && ctxline '{"context_window":{"used_percentage":84}}' | grep -q $'\x1b\[38;2;201;209;220m84%'; ok $? "in the bar's colours: yellow from 85"
# a new session in the same pane (SessionStart) or one that ended: not the last one's number
for ev in start clear; do
  ctxline '{"context_window":{"used_percentage":95}}' >/dev/null
  env TMUX="$T/in,1,0" TMUX_PANE="$p" sh "$(dirname "$0")/../../.claude/hooks/tmux-claude-state.sh" $ev </dev/null
  is "$(ctxline '{"context_window":{"used_percentage":null}}' | plain)" "ctx –"; ok $? "after $ev: ctx –, not the last session's 95%"
done
ctxline '{"context_window":{"used_percentage":83}}' >/dev/null
in_ set -p -t "$p" @claude_ctx '9#[bg=red]'; for c in $(in_ list-clients -F '#{client_name}'); do in_ refresh-client -S -t "$c"; done; sleep 0.3
! bar 2 | head -1 | grep -q 'ctx'; ok $? "only digits are shown"
in_ set -p -t "$p" @claude_ctx 100; in_ select-window -t main:2; in_ select-window -t main:1; sleep 0.5
b=$(bar 3); grep -q 'ctx 100%' <<<"$b" && grep -q '2 web' <<<"$b"; ok $? "with the chip every tab still fits on the lines"

# ---- while you were away (board Main): on focus in, what asks, failed or is done that did not when focus left; for 8 s
start 100 api web mobile
[ -e "$T/claude" ] || cp "$(readlink -f "$(command -v bash)")" "$T/claude"
for i in 2 3; do in_ respawn-pane -k -t main:$i "$T/claude -c 'read -r x'"; done; sleep 0.3; in_ set -p -t main:3 @claude done
focus() { out send-keys -t o -l "$(printf '\033[%s' "$1")"; sleep 0.4; }
focus O; in_ set -p -t main:2 @claude ask; focus I; sleep 0.5
l=$(bar 3); grep -q 'while you were away since [0-9][0-9]:[0-9][0-9] · ! 1 asks' <<<"$l" && ! grep -q 'done' <<<"$l" && tail -1 <<<"$l" | grep -q 'daneel is not running'; ok $? "focus back: one new that asks, not the one done before it left; the machines below"
is "$(in_ show -v -t main status)" 3; ok $? "a line more for it"
sleep 8; is "$(in_ show -v -t main status)" 2 && ! bar 3 | grep -q 'while you were'; ok $? "and gone after 8 s"
focus O; focus I; sleep 0.5; ! bar 3 | grep -q 'while you were'; ok $? "nothing new: no line"

# ---- found by the closing audit: each of these went wrong before its fix
start 120 api web mobile
[ -e "$T/claude" ] || cp "$(readlink -f "$(command -v bash)")" "$T/claude"
in_ respawn-pane -k -t main:1 "$T/claude -c 'read -r x'"; sleep 0.3; in_ set -p -t main:1 @claude_ctx 84; in_ select-window -t main:2; in_ select-window -t main:1; sleep 0.4
cancel() { out send-keys -t o Escape; sleep 0.8; release 100 12; sleep 0.3; } # Escape waits for escape-time
b=$(x_of '3 mobile'); lift '1 api'; sleep 0.2; d=$(x_of '3 mobile'); cancel
is "$d" "$b" && still; ok $? "the current tab with its ctx chip lifts: nothing else in the bar moves"
lift '2 web'; sleep 0.2; l=$(bar 2 | head -1); cancel
grep -q 'ctx 84% ' <<<"$l" && ! grep -q '%%' <<<"$l"; ok $? "while another tab is dragged, the chip says 84%, not 84%%"
# (the prefix key itself tmux takes before any table, also in a drag: measured)
in_ bind -n F7 set -g @probe root; lift '2 web'; sleep 0.2; out send-keys -t o F7; sleep 0.4
is "$(in_ show -gqv @probe)" root && still; ok $? "a key in a drag with no release ends it, and goes through tmux's own tables (a root binding runs)"; in_ unbind -n F7; release 100 12
in_ split-window -d -t main:2 /bin/sh; sleep 0.2; lift '2 web'; to 60 12; to 3 12; sleep 0.3
z=$(in_ show-environment -gh DND_Z 2>/dev/null); o=$(order); release 3 12; sleep 0.5
is "$z" "DND_Z=" && is "$(order)" "$o" && is "$(in_ list-panes -t main:2 | wc -l)" 2; ok $? "a window of two panes at the edge of a pane: no zone, and nothing of it moves (join-pane would take one pane)"

# ---- prefix held (board Main, key strip): the right of the first line says what comes next, and only then
start 110 api web
out send-keys -t o "$(in_ show -gv prefix)"; sleep 0.3
bar 2 | head -1 | grep -q 'PREFIX  g panel · a next · b back · u menu · v palette · g? keys'; ok $? "prefix held: the key strip on the right"
out send-keys -t o Escape; sleep 0.8 # Escape waits for escape-time
l=$(bar 2 | head -1); grep -q 'prefix g daneel' <<<"$l" && ! grep -q PREFIX <<<"$l"; ok $? "prefix let go: the hint again"
start 60 api web
out send-keys -t o "$(in_ show -gv prefix)"; sleep 0.3
l=$(bar 2 | head -1); ! grep -q PREFIX <<<"$l" && grep -q '2 web' <<<"$l"; ok $? "no room for the strip: none, and the tabs keep their place"; out send-keys -t o Escape

# ---- prefix a: daneel next, for the client that pressed it; here no service runs, and the client is told so
start 100 api web
out send-keys -t o "$(in_ show -gv prefix)" a; sleep 1
in_ show-messages | grep -q 'message: the service is not running'; ok $? "prefix a: daneel next runs for this client, and what it says reaches it"

# prefix v: the palette, in the panel's popup; Esc closes it
out send-keys -t o "$(in_ show -gv prefix)" v; sleep 1; s=$(screen); out send-keys -t o Escape; sleep 0.8
grep -q 'Next that needs you' <<<"$s" && grep -q 'esc close' <<<"$s" && ! screen | grep -q 'esc close'; ok $? "prefix v: the palette, and Esc closes it"

# prefix u: the menu of the current tab, from the keyboard
out send-keys -t o "$(in_ show -gv prefix)" u; sleep 0.5; s=$(screen); out send-keys -t o Escape; sleep 0.8
grep -q 'Rename…' <<<"$s" && grep -q 'api' <<<"$s"; ok $? "prefix u: the tab menu of the current tab"

# ---- an agent running a shell tool keeps its mark and its ctx chip (found by hand: during Claude's Bash tool the pane's foreground program is zsh)
start 120 api web
[ -e "$T/claude" ] || cp "$(readlink -f "$(command -v bash)")" "$T/claude"; [ -e "$T/zsh" ] || cp "$(readlink -f "$(command -v bash)")" "$T/zsh"
# an interactive shell gives its child the terminal, as Claude does with its tool's shell
in_ respawn-pane -k -t main:1 "$T/claude --norc --noprofile -i -c '$T/zsh -c \"read -r x\"'"; sleep 0.5
in_ set -p -t main:1 @claude busy; in_ set -p -t main:1 @claude_ctx 42; in_ select-window -t main:2; in_ select-window -t main:1; sleep 0.5
is "$(in_ display -p -t main:1 '#{pane_current_command}')" zsh && bar 2 | head -1 | grep -q '1 api ⧗.*ctx 42%'; ok $? "a tool's shell in the foreground: the tab still says busy, with its ctx chip"
in_ set -pu -t main:1 @claude; for c in $(in_ list-clients -F '#{client_name}'); do in_ refresh-client -S -t "$c"; done; sleep 0.4
! bar 2 | head -1 | grep -q 'ctx 42%'; ok $? "and once the agent has said nothing (its session ended), no mark and no chip"

# ---- a pane's title row (board 21): a click on it selects the pane, a right-click opens its menu; what a program named stays text
# (pane-base-index is 1 in tmux.nix)
start 120 api web
odd='q#[norange]#[range=control|9]K'; mkdir -p "$T/$odd"
in_ split-window -h -t main:1 /bin/sh; in_ send-keys -t main:1.1 -l "cd '$T/$odd'"; in_ send-keys -t main:1.1 Enter
# titles are redrawn with the bar (refresh-client -S) or every status-interval, here 0: refresh once the cd has landed
in_ select-pane -t main:1.2; for _ in $(seq 50); do [ "$(in_ display -p -t main:1.1 '#{pane_current_path}')" = "$T/$odd" ] && break; sleep 0.1; done
for c in $(in_ list-clients -F '#{client_name}'); do in_ refresh-client -S -t "$c"; done; sleep 0.3; top=$(screen | head -1)
grep -qF "≡  1  sh · $odd" <<<"$top" && grep -qF '≡  2  sh · ' <<<"$top"; ok $? "each pane has a title row: grip, index, program, folder, the folder as text"
k=$(( $(sed "s/K.*//" <<<"$top" | wc -m) )); n=$(in_ list-panes -t main:1 | wc -l)
press "$k" 1; release "$k" 1; sleep 0.3
is "$(in_ list-panes -t main:1 | wc -l)" "$n" && is "$(in_ display -p -t main:1 '#{pane_index}')" 1 && is "$(in_ display -p -t main:1 '#{pane_in_mode}')" 0; ok $? "a click on a name that says range=control|9 selects that pane, never tmux's kill button"
x=$(( $(sed "s/≡  2 .*//" <<<"$top" | wc -m) + 4 )); before=$(in_ capture-pane -p -t main:1.2)
press "$x" 1; release "$x" 1; sleep 0.3
is "$(in_ display -p -t main:1 '#{pane_index}')" 2 && is "$(in_ display -p -t main:1.2 '#{pane_in_mode}')" 0 && is "$(in_ capture-pane -p -t main:1.2)" "$before"; ok $? "a click on a title selects its pane: no copy mode, nothing sent to its program"
ev 2 "$k" 1 M 0.1; ev 2 "$k" 1 m 0.5; s=$(screen); out send-keys -t o Escape; sleep 0.5
grep -q 'Swap with' <<<"$s" && grep -q 'Split' <<<"$s" && grep -q 'Close pane' <<<"$s" && grep -qF "pane 1 · sh · $odd" <<<"$s"; ok $? "a right-click on a title opens the pane's menu, its name as text"
is "$(in_ list-panes -t main:1 | wc -l)" "$n" && still; ok $? "and Escape closes it, nothing done"
# three panes, the clicked one (1) not the active one (2): a command aimed at the active pane, or at the one after it, misses
ids() { in_ list-panes -t main:1 -F '#{pane_id}' | tr '\n' ' '; }
menu_on() { ev 2 "$1" 1 M 0.1; ev 2 "$1" 1 m 0.5; }
in_ split-window -d -h -t main:1.2 /bin/sh; in_ select-pane -t main:1.2; sleep 0.3; n=3; p0=$(ids)
menu_on "$k"; out send-keys -t o s; sleep 0.4; out send-keys -t o 3; sleep 0.5
is "$(ids)" "$(awk '{print $3, $2, $1, ""}' <<<"$p0")" && still; ok $? "menu: swap with…, then another pane's number: those two swap"
in_ swap-pane -s main:1.1 -t main:1.3; in_ select-pane -t main:1.2; sleep 0.3
menu_on "$k"; out send-keys -t o '|'; sleep 0.4; out send-keys -t o b; sleep 0.5
is "$(in_ list-panes -t main:1 | wc -l)" 4 && is "$(in_ list-panes -t main:1 -F '#{pane_left}' | sort -n | uniq -c | awk '$2 == 0 {print $1}')" 2; ok $? "menu: split…, below: a new pane under that one"
in_ kill-pane -t main:1.2; in_ select-pane -t main:1.2; sleep 0.3; p0=$(ids)
menu_on "$k"; out send-keys -t o X; sleep 0.5
is "$(ids)" "$(awk '{print $2, $3, ""}' <<<"$p0")" && still; ok $? "menu: close pane closes that one and no other"

# ---- clicks to the app (board 21): a pane whose program wants the mouse gets plain clicks and drags; its menu can turn that off, and
# then tmux's own selection and Daneel's menu have them. The wheel is not a click: it stays as tmux.nix has it.
start 120 api web
in_ split-window -h -t main:1 "printf '\033[?1002h\033[?1006h'; stty raw -echo; exec cat -v >$T/keys"; sleep 0.5
for c in $(in_ list-clients -F '#{client_name}'); do in_ refresh-client -S -t "$c"; done; sleep 0.3; top=$(screen | head -1)
grep -q 'clicks to app' <<<"${top#*┬}" && ! grep -q 'clicks to app' <<<"${top%%┬*}"; ok $? "the title of a pane that wants the mouse says clicks to app, and only that one"
k=$(( $(sed "s/≡  2 .*//" <<<"$top" | wc -m) + 4 )); : >"$T/keys"; press 90 10; release 90 10; sleep 0.3
grep -q '\^\[\[<0;[0-9]*;[0-9]*M' "$T/keys" && grep -q '\^\[\[<0;[0-9]*;[0-9]*m' "$T/keys"; ok $? "a click in it goes to its program, press and release, as today"
: >"$T/keys"; press 90 10; to 95 10; release 95 10; sleep 0.3; grep -q '\^\[\[<32;' "$T/keys" && is "$(in_ display -p -t main:1.2 '#{pane_in_mode}')" 0; ok $? "and so does a drag, with no copy mode"
menu_on() { ev 2 "$1" 1 M 0.1; ev 2 "$1" 1 m 0.5; }
menu_on "$k"; s=$(screen); out send-keys -t o M; sleep 0.4
grep -q 'Clicks go to the app  ✓' <<<"$s" && is "$(in_ show -pqv -t main:1.2 @daneel_noclicks)" 1; ok $? "its menu says so with a ✓, and M turns it off"
for c in $(in_ list-clients -F '#{client_name}'); do in_ refresh-client -S -t "$c"; done; sleep 0.3
! screen | head -1 | grep -q 'clicks to app'; ok $? "then the title says nothing of it"
: >"$T/keys"; press 90 10; release 90 10; sleep 0.3; is "$(cat "$T/keys")" ""; ok $? "and a click in it no longer reaches the program"
press 90 10; to 95 10; to 100 12; sleep 0.3; is "$(in_ display -p -t main:1.2 '#{pane_in_mode}')" 1 && is "$(cat "$T/keys")" ""; ok $? "a drag in it selects, as in a shell"; release 100 12; in_ send-keys -t main:1.2 -X cancel 2>/dev/null; sleep 0.2
ev 2 90 10 M 0.1; ev 2 90 10 m 0.5; s=$(screen); out send-keys -t o Escape; sleep 0.4
grep -q 'Close pane' <<<"$s" && is "$(cat "$T/keys")" ""; ok $? "a right-click in it opens the pane's menu"
menu_on "$k"; s=$(screen); out send-keys -t o M; sleep 0.4; : >"$T/keys"; press 90 10; release 90 10; sleep 0.3
grep -q 'Clicks go to the app' <<<"$s" && ! grep -q 'Clicks go to the app  ✓' <<<"$s" && grep -q '\^\[\[<0;' "$T/keys" && is "$(in_ show -pqv -t main:1.2 @daneel_noclicks)" ""; ok $? "M again: no ✓ before, and clicks reach it again"
in_ kill-pane -t main:1.2; ev 2 40 10 M 0.1; ev 2 40 10 m 0.5; s=$(screen); out send-keys -t o Escape; sleep 0.4
grep -q 'Close pane' <<<"$s"; ok $? "in a shell, a right-click gives the same menu"

# ---- fast
start 120 api web mobile infra docs
x=$(x_of '2 web'); press "$x"; to $((x + 3)); s=; for _ in 1 2 3 4; do for a in $(seq 20 110) $(seq 109 -1 21); do s+=$(printf '\033[<32;%s;%sM' "$a" $Y); done; done; s+=$(printf '\033[<32;15;%sM' $Y)
t=$(date +%s%N); out send-keys -t o -l "$s"; until is "$(in_ show-environment -gh DND_X)" DND_X=14 >/dev/null; do [ $((($(date +%s%N) - t) / 1000000)) -lt 9000 ] || break; done; t=$((($(date +%s%N) - t) / 1000000)); sleep 0.5
[ $t -lt $((721 * 5)) ]; ok $? "721 events in $t ms: less than 5 ms each"
release 20; still; ok $? "and it ends as it should"
ok "$lifted" "every drag that a test began was one"
echo "$pass passed, $fail failed"; [ $fail = 0 ]
