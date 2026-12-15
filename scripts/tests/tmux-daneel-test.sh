#!/usr/bin/env bash
# Daneel in the tmux bar (user/app/terminal/tmux.nix, daneelEnable): what a deploy changes in a RUNNING server, what it
# draws, and that turning it off puts everything back. Only private servers, with a HOME of their own: nothing here
# reaches the live one or ~/.tmux/resurrect.
#   scripts/tests/tmux-daneel-test.sh [CONF]      CONF: start from this tmux.conf too (the deployed one: ~/.config/tmux/tmux.conf)
#   BASE=<rev> (default origin/main): the tmux.conf of that revision must not change with the flag off; once this is on main,
#   give it one from before that, or this check compares a file with itself
#   DANEEL_FLAKE=<flake url>: another Daneel than the pinned one
set -uo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
base=$(git -C "$repo" rev-parse "${BASE:-origin/main}") || exit 1
T=$(mktemp -d /tmp/td.XXXXXX) || exit 1
pass=0 fail=0
ok() { if [ "$1" = 0 ]; then pass=$((pass + 1)); echo "ok   $2"; else fail=$((fail + 1)); echo "FAIL $2"; fi; }
out() { env -u TMUX -u TMUX_PANE SHELL=/bin/sh tmux -S "$T/out" -f /dev/null "$@"; }
in_() { env -u TMUX tmux -S "$T/in" "$@"; }
stop() { tmux -S "$T/out" kill-server 2>/dev/null; tmux -S "$T/in" kill-server 2>/dev/null; rm -f "${T:?}/in" "${T:?}/out"; }
trap 'stop; sleep 0.3; rm -rf -- "${T:?}"' EXIT
unset TMUX TMUX_PANE
resurrect=$(stat -c %Y "$HOME/.tmux/resurrect" 2>/dev/null)

b() { nix build --impure --out-link "$T/$1" --print-out-paths -f "$repo/tests/tmux-daneel.nix" --argstr repo "$repo" "${@:2}"; }
new=$(b new ${DANEEL_FLAKE:+--argstr daneelFlake "$DANEEL_FLAKE"}) || exit 1
old=$(b old --argstr base "$base") || exit 1
cmp "$old/off.conf" "$new/off.conf"; ok $? "flag off: the tmux.conf of ${base:0:8}, byte for byte"
! grep -qi daneel "$new/off.conf"; ok $? "flag off: no trace of daneel in it"
daneel=$(grep -o '/nix/store/[^ ]*/bin/daneel' "$new/on.conf" | head -1) rows=$(sed -n "s/^run-shell -b '\(.*tmux-status-rows\)'$/\1/p" "$new/on.conf")

env_=(env -i HOME="$T/home" XDG_RUNTIME_DIR="$T/home/run" PATH="$PATH" LANG=C.UTF-8 LC_ALL=C.UTF-8 SHELL=/bin/sh TERM=xterm-256color TERMINFO_DIRS="${TERMINFO_DIRS:-}")
start() { # CONF: a server with it, and nothing that leaves $T
  stop; rm -rf -- "${T:?}/home"; mkdir -p "$T/home/run" "$T/home/.config/daneel"
  echo "{\"self\":{\"name\":\"host-a\"},\"tmux\":{\"push\":true,\"socket\":\"$T/in\"}}" >"$T/home/.config/daneel/config.json"
  { echo "source-file $1"
    for h in after-new-window after-split-window after-kill-pane window-unlinked pane-exited window-renamed session-created; do echo "set-hook -gu '$h[10]'"; done
    echo "set -g default-shell /bin/sh"; echo "set -g default-command ''"; echo "setw -g automatic-rename off"; } >"$T/conf"
  "${env_[@]}" tmux -S "$T/in" -f "$T/conf" new-session -d -s main -x 120 -y 24 -n w1 "${2:-/bin/sh}"
  [ "$(in_ display -p '#{config_files}')" = "$T/conf" ] || { echo "the private server has another configuration"; exit 1; }
}
cat >"$T/run" <<'R'
set -eu
run() { "$@"; }
warnEcho() { echo "WARN $*"; }
. "$1"
R
live() { env -i HOME="$T/home" PATH="$PATH" LANG=C.UTF-8 TMUX=/nonexistent,1,1 TMUX_REFRESH_SOCKET="$T/in" bash "$T/run" "$new/$1.live" >"$T/live.log" 2>&1; }
# and every window's own options (a pane title row is one: Daneel sets it per window)
snap() { { in_ show-options -g; in_ show-options -gw; in_ show-options -s; in_ show-hooks -g; in_ show-hooks -gw; in_ list-keys | tr -s " "; for w in $(in_ list-windows -a -F '#{window_id}'); do in_ show-options -w -t "$w" | sed "s/^/$w /"; done; }  >"$T/$1"; }

own='^[<>] (status-style |message-style |window-status-(current-)?format |status-format\[[0-4]\] |[a-z-]+\[9\] run-shell -b .*tmux-status-rows|session-window-changed\[11\] if-shell .*tmux-status-rows|client-focus-(in|out)($|\[11\] run-shell -b .*daneel-away)|client-detached\[1[12]\] |@daneel_lines 1$|@daneel_rows( /nix/store/[^ ]*-tmux-status-rows|_at [1-4])$|@daneel_(tab_state|tab_hidden|paper|rpaper|tab|tab_pulsed|drag_finish|panel_cmd|palette_cmd|arrow_[lr]) "|bind-key +-T prefix +g +(if-shell|display-popup) .*/bin/daneel panel|bind-key -T prefix g switch-client -T move$|bind-key +-T prefix +a +run-shell .*/bin/daneel next|bind-key +-T prefix +b +run-shell .*/bin/daneel back|bind-key +-T prefix +v +if-shell .*/bin/daneel palette|bind-key +-T prefix +u +(set-environment -Fgh DANEEL_TAB .* )?display-menu |bind-key +-T root +Mouse(Down[13]|Up3|Drag1)Status(Default)? |@daneel_drag_|bind-key +-T daneel-(pane-)?drag |bind-key +-T root +(Second|Triple|Double)Click1Status |pane-border-format |@[0-9]+ pane-border-status (top|off)$|window-layout-changed(\[12\] |$)|window-linked(\[12\] |$)|bind-key +-T root +Mouse(Down[13]|Up1|DragEnd1|Drag1)Control3 |bind-key +-T root +(Mouse(Down|Up|Drag|DragEnd)[123]|(Second|Double|Triple)Click[123])Pane )'
d32() { # NAME CONF
  start "$2"; sleep 1; snap a
  if ! grep -q @daneel_lines "$2"; then live off; snap a2; cmp -s "$T/a" "$T/a2"; ok $? "$1: a deploy with the flag off leaves a server that never had it alone"; fi
  live on; local rc=$?; snap b; { [ $rc = 0 ] && [ ! -s "$T/live.log" ]; }; ok $? "$1: deployed into the running server"
  diff "$T/a" "$T/b" | grep '^[<>]' | grep -vE "$own" >"$T/rest"
  ok "$([ ! -s "$T/rest" ]; echo $?)" "$1: only daneel's lines changed"; cut -c1-160 "$T/rest"
  for l in status-style window-status-format 'status-format\[0\]' 'status-format\[4\]' ' g .*daneel panel' 'MouseDown1Status .*daneel panel' 'MouseDown3Status .*Mark seen' '@daneel_lines 1'; do grep -q "$l" "$T/b" || echo "no $l"; done >"$T/rest"
  ok "$([ ! -s "$T/rest" ]; echo $?)" "$1: and all of them did"; cat "$T/rest"
  live on; snap c; cmp -s "$T/b" "$T/c"; ok $? "$1: twice is once"
  live off; snap d; start "$old/off.conf"; sleep 1; snap e
  diff "$T/d" "$T/e" | grep '^[<>]' | grep -E "$own|daneel" | grep -v tmux-status-rows >"$T/rest"
  ok "$([ ! -s "$T/rest" ]; echo $?)" "$1: flag off again: the bar of before"; cut -c1-160 "$T/rest"
  if [ "$2" = "$old/off.conf" ]; then cmp -s "$T/a" "$T/d"; ok $? "$1: flag off again: everything as before"; fi
}
d32 main "$old/off.conf"
[ -n "${1:-}" ] && d32 "given conf" "$1"

# ---- what it draws: an outer tmux shows a client of the server; its bottom lines are the bar
cp "$(readlink -f "$(command -v bash)")" "$T/claude" # what pane_current_command says
H=30
attach() { out kill-server 2>/dev/null; out new-session -d -s o -x "$1" -y $H "exec env -u TMUX TERM=xterm-256color tmux -S $T/in attach -t main"; out set -g status off; in_ set -g status-interval 0; sleep 0.6; }
redraw() { in_ run-shell "$rows"; in_ refresh-client -S -t "$(in_ list-clients -F '#{client_tty}' | head -1)"; sleep 0.15; }
size() { out resize-window -t o -x "$1" -y $H; sleep 0.3; redraw; redraw; }
lines() { local s; s=$(in_ show -qv -t main status); out capture-pane -p -t o | tail -n "${s:-2}"; }
shape() { echo "$(in_ show -qv -t main status) lines, rows $(in_ list-windows -t main -F '#{@row}' | tr '\n' ' '), panes $(in_ list-panes -s -t main -F '#{pane_width}x#{pane_height}' | sort -u | tr '\n' ' ')"; }
future=$(($(date +%s) + 86400))
say() { # COUNTS: as the service does
  in_ set-environment -gh DANEEL_COUNTS "$1"; in_ set-environment -gh DANEEL_HOSTS "hosts host-a here"; in_ set-environment -gh DANEEL_SELF host-a; in_ set-environment -gh DANEEL_UNTIL "${2:-$future}"; }
agents() { # STATE: of every agent
  local p; for p in $(in_ list-panes -s -t main -F '#{pane_id}'); do if [ "$1" = none ]; then in_ set -pu -t "$p" @claude; else in_ set -p -t "$p" @claude "$1"; fi; done; }

count() { grep -o "$1" <<<"$2" | wc -l; }
for n in 1 5 9; do
  start "$new/on.conf" "$T/claude -c 'read -r x'"
  for i in $(seq 2 "$n"); do in_ new-window -d -t main -n "agent%H$i" "$T/claude -c 'read -r x'"; done
  attach 120; say "0123456789abcde"; sleep 0.5
  moved=0 tried=0 cut=0 wraps=''
  for w in $(seq 41 2 75) 90 120 182; do
    size "$w"; first=
    for s in none busy ask done wait error; do
      agents $s; redraw; now=$(shape); tried=$((tried + 1))
      [[ $now =~ ^[2-5]\ lines ]] || { moved=$((moved + 1)); echo "     $n tabs, $w wide: $now"; }
      [ "${first:=$now}" = "$now" ] || { moved=$((moved + 1)); echo "     $n tabs, $w wide, all $s: $now; was: $first"; }
      # and all of it is there: each tab to its end, with its mark. 9 tabs need five lines of 41: the fourth has the rest.
      [ "$n$((w < 45))" = 91 ] && continue
      bar=$(lines); mark=; case $s in busy) mark=⧗ ;; ask) mark='!' ;; done) mark=✓ ;; error) mark=✗ ;; esac
      [ "$(count "$(printf '')" "$bar")" = "$n" ] && { [ -z "$mark" ] || [ "$(count "$mark" "$bar")" = "$n" ]; } || { cut=$((cut + 1)); echo "     $n tabs, $w wide, all $s, not all there:"; printf '%s\n' "$bar"; }
    done
    wraps+="$w:$(in_ show -qv -t main status) "
  done
  ok $moved "$n tabs, 41 to 182 wide: whatever the agents do ($tried looks) no line, tab or pane changes its place"
  ok $cut "$n tabs: and all of them can be seen, with their marks"
  case $n in 1) want='41:2 .*182:2 ' ;; 5) want='41:3 .*75:3 .*182:2 ' ;; 9) want='45:5 .*90:3 .*182:2 ' ;; esac
  grep -qE "$want" <<<"$wraps"; ok $? "$n tabs: in as few lines as they need ($wraps)"
done

# two clients of one session, one wide and one narrow
start "$new/on.conf" "$T/claude -c 'trap \"echo W >>$T/winch\" WINCH; while :; do read -rt 0.2 x; done'"
for i in 2 3 4 5 6; do in_ new-window -d -t main -n "agent-$i" "$T/claude -c 'read -r x'"; done
attach 160; say "0123456789abcde"
out new-window -d -t o: -n narrow; out set -w -t o:narrow window-size manual; out resize-window -t o:narrow -x 60 -y $H
out respawn-pane -k -t o:narrow "exec env -u TMUX TERM=xterm-256color tmux -S $T/in attach -t main"; sleep 1.5
both() { in_ run-shell "$rows"; for c in $(in_ list-clients -F '#{client_name}'); do in_ refresh-client -S -t "$c"; done; sleep 0.3; }
both; both; : >"$T/winch"
[ "$(in_ list-clients -F '#{client_width}' | sort -n | tr '\n' ' ')" = "60 160 " ]; ok $? "two clients, 60 and 160 wide"
for s in busy ask done busy ask done; do agents $s; both; done
[ ! -s "$T/winch" ]; ok $? "whatever the agents do, their panes keep their size ($(wc -l <"$T/winch") changes)"
out send-keys -t o:narrow -l x; sleep 1.2; both; both; n1=$(in_ show -qv -t main status); out send-keys -t o:0 -l x; sleep 1.2; both; both; n2=$(in_ show -qv -t main status)
[ "$n1 $n2" = "3 2" ]; ok $? "the lines are those of the client that was used last ($n1, $n2)"
# a view: a session of the same group, without a bar
in_ new-session -d -t main -s 1; in_ set -t '=1:' status off; out respawn-pane -k -t o:narrow "exec env -u TMUX TERM=xterm-256color tmux -S $T/in attach -t '=1'"; sleep 1
out send-keys -t o:narrow -l x; sleep 1.2; was=$(shape); both; both
[ "$(in_ list-clients -F '#{session_name} #{client_width}' | sort | tr '\n' ' ')" = "1 60 main 160 " ]; ok $? "a view of the session, 60 wide and used last"
[ "$(shape)" = "$was" ] && [ "$(in_ show -qv -t '=1:' status)" = off ]; ok $? "a session of the group that has no bar gets none, and moves no tab"

start "$new/on.conf" "$T/claude -c 'read -r x'"; in_ new-window -d -t main -n web /bin/sh; in_ new-window -d -t main -n docs /bin/sh
attach 100; say "0123456789abcde"; redraw; redraw
# capture-pane drops the blanks at the end of a line; cut -c counts bytes
first=$(lines | head -1); L=$(printf '') R=$(printf '')
[ "${first:0:34}" = " 0123456789abcde │ ${L}1 w1${R} ${L}2 web${R} " ] || { printf '%s\n' "${first:0:40}"; false; }; ok $? "the counts, then the tabs"
grep -q ' prefix g daneel · prefix a next$' <<<"$first"; ok $? "what to press, on the right"
lines | tail -1 | grep -qE '^ hosts host-a here +host-a  [0-9:]{5}$'; ok $? "the machines on the last line"
size 60; lines | head -1 | grep -qv 'prefix g'; ok $? "what to press is left out where there is no room"
size 39; lines | head -1 | grep -q "^ $(printf '')1 w1"; ok $? "39 wide: no counts"
size 100
agents ask; redraw; out capture-pane -p -t o | tail -2 | head -1 | grep -q '1 w1 !'; ok $? "an agent that asks has its mark"
agents none
say "" 1; redraw; lines | head -1 | grep -q '^ .daneel ?.      │ .1 w1'; ok $? "the service stopped: it says so, and the tabs stay where they are"
press() { out send-keys -t o -l "$(printf '\033[<0;%s;%sM' "$1" "$2")"; sleep 0.1; out send-keys -t o -l "$(printf '\033[<0;%s;%sm' "$1" "$2")"; sleep 0.7; }
press 27 $((H - 1)); [ "$(in_ display -p -t main '#{window_index}')" = 2 ]; ok $? "a click on a tab goes there"
press 5 $((H - 1)); out capture-pane -p -t o | grep -q '╭─'; ok $? "a click on the counts opens the panel"
out send-keys -t o q; sleep 0.5

# ---- a tab that shows another machine: its title says what there is, and that is the other machine's to choose
L=$'\xee\x82\xb6' R=$'\xee\x82\xb4'
start "$new/on.conf" "$T/claude -c 'read -r x'"
echo '|mobile' >"$T/title"
for i in 2 4; do
  in_ new-window -d -t "main:$i" -n host-b "while :; do printf '\033]2;%s\007' \"\$(cat $T/title)\"; sleep 0.1; done"; in_ set -w -t "main:$i" @daneel_host host-b
  in_ new-window -d -t "main:$((i + 1))" -n "here$i" /bin/sh
done
title() { echo "$1" >"$T/title"; sleep 0.4; redraw; redraw; }
attach 160; say "0123456789abcde"; title '|mobile'
first=$(lines | head -1); want=" 0123456789abcde │ ${L}1 w1${R} ${L}${L}host-b${R} 2 mobile${R} ${L}3 here2${R} "
[ "${first:0:${#want}}" = "$want" ] || { printf '%s\n' "$first" "$want"; false; }; ok $? "a tab of another machine: its chip, and the name that it has there"
moved=0 cut=0
for w in 45 52 60 75 90 160; do
  size "$w"; was=
  for s in '' busy ask 'done' error off; do
    title "$s|mobile"; now=$(shape); [ "${was:=$now}" = "$now" ] || { moved=$((moved + 1)); echo "     $w wide, $s: $now; was: $was"; }
    bar=$(lines); case $s in busy) mark=⧗ ;; ask) mark='!' ;; 'done') mark=✓ ;; error) mark=✗ ;; off) mark=◐ ;; *) mark=mobile ;; esac
    { [ "$(count "$L" "$bar")" = 7 ] && [ "$(count "$mark" "$bar")" = 2 ]; } || { cut=$((cut + 1)); echo "     $w wide, $s, not all there:"; printf '%s\n' "$bar"; }
  done
done
ok $moved "45 to 160 wide: what another machine says moves no line and no tab"
ok $cut "and all of it can be seen"
size 160; title 'ask|#[bg=red]z%H#(touch '"$T"'/pwned)'
bar=$(lines | head -1); grep -qF '#[bg=red]z%H' <<<"$bar" && [ "$(count '!' "$bar")" = 2 ] && [ ! -e "$T/pwned" ]; ok $? "an odd name there is only a name here"
title 'evil#[bg=red]|x'; bar=$(lines | head -1); grep -q '2 x' <<<"$bar" && ! grep -q evil <<<"$bar"; ok $? "a state that is none is not shown"
title 'nothing'; lines | head -1 | grep -q 'host-b. 2 host-b'; ok $? "one that says nothing yet has the machine's name"

# ---- what is saved of it, and of a session that another machine looks in with: nothing
save=$(grep -o "/nix/store/[^ ']*/bin/tmux-resurrect-save-wrapper" "$new/on.conf" | head -1); save=$(grep -o '/nix/store/[^"]*/resurrect/scripts/save.sh' "$save")
in_ set -g @resurrect-dir "$T/res"; in_ set -g @resurrect-capture-pane-contents off
saved() { mkdir -p "$T/res"; rm -f "$T/res"/*; in_ run-shell "$save quiet"; cat "$T/res/last"; }
[ -n "$save" ] || ok 1 "the plugin's save script"
all=$(saved); grep -c '^window' <<<"$all" | grep -qx 3 && ! grep -q host-b <<<"$all" && grep -q $'^pane\tmain\t1\t' <<<"$all"; ok $? "a save: the tabs of this machine, and not those of the other"
in_ kill-window -t main:4; in_ kill-window -t main:2
all=$(saved); [ "$(grep -c '^window' <<<"$all") $(grep -c '^pane' <<<"$all") $(grep -c '^state' <<<"$all")" = "3 3 1" ]; ok $? "and with none of those, all there is"
# this machine's third window, in a view; it is the one that was used last
in_ rename-window -t main:3 third
in_ new-session -d -s _dnl_7 sleep 1000; in_ link-window -k -s main:3 -t '_dnl_7:^'; in_ set -t '=_dnl_7:' status off; in_ set -t '=_dnl_7:' prefix None; in_ set -t '=_dnl_7:' prefix2 None
view() { out new-window -d -t o: -n view "exec env -u TMUX TERM=xterm-256color tmux -S $T/in attach -f ignore-size -t =_dnl_7"; sleep 1; out send-keys -t o:view -l y; sleep 1.2; }
view; [ "$(in_ display -p -t "$(in_ display -p -t main:3 '#{window_id}')" '#{session_name}')" = _dnl_7 ]; ok $? "a view of the third window, used last"
all=$(saved); [ "$(grep -c '^window' <<<"$all") $(grep -c '^pane' <<<"$all")" = "3 3" ] && ! grep -q _dnl_ <<<"$all"; ok $? "a save: not the view"
# dragging and swapping tabs is for this session, not for that of the view
x_of() { local bar; bar=$(lines); bar=$(head -1 <<<"$bar"); bar=${bar%%"$1"*}; echo $((${#bar} + 1)); }
order() { in_ list-windows -t main -F '#{window_name}' | tr '\n' ' '; }
size 160; redraw; redraw; out send-keys -t o:view -l y; sleep 1.2; y=$((H - 1))
out send-keys -t o:0 -l "$(printf '\033[<0;%s;%sM' "$(x_of '3 third')" $y)"; sleep 0.2; x=$(x_of '1 w1'); for d in 2 1 0; do out send-keys -t o:0 -l "$(printf '\033[<32;%s;%sM' $((x + d)) $y)"; sleep 0.2; done # the first is for tmux where the drag began, and one that has not moved is none
 out send-keys -t o:0 -l "$(printf '\033[<0;%s;%sm' "$x" $y)"; sleep 0.5
[ "$(order)" = "third w1 here2 " ] || { order; false; }; ok $? "dragging a tab that somebody looks at: it is dragged here"
redraw; out send-keys -t o:view -l y; sleep 1.2; redraw
out send-keys -t o:0 -l "$(printf '\033[<2;%s;%sM\033[<2;%s;%sm' "$(x_of '1 third')" $y "$(x_of '1 third')" $y)"; sleep 0.7; out send-keys -t o:0 '>'; sleep 0.7
[ "$(order)" = "w1 third here2 " ] || { order; false; }; ok $? "and swapping it by the menu: here"
in_ kill-session -t =_dnl_7; sleep 0.3; [ "$(order)" = "w1 third here2 " ]; ok $? "the view is closed: every window is still there"

# ---- what is done is not seen by a view that nobody looks at
state() { TMUX="$T/in,$(in_ display -p '#{pid}'),0" TMUX_PANE=$pane PATH="$PATH" sh "$repo/.claude/hooks/tmux-claude-state.sh" "$1" </dev/null; in_ show -pqv -t "$pane" @claude; }
out kill-window -t o:view 2>/dev/null; in_ select-window -t main:1; pane=$(in_ display -p -t main:2 '#{pane_id}'); in_ new-session -d -s _dnl_7 sleep 1000; in_ link-window -k -s main:2 -t '_dnl_7:^'; in_ set -t '=_dnl_7:' prefix None; view
[ "$(state 'done')" = "" ]; ok $? "done, and the view has the focus: seen"
out send-keys -t o:view -l "$(printf '\033[O')"; sleep 0.5
[ "$(state 'done')" = 'done' ]; ok $? "done, and it has not: not seen"
in_ kill-session -t =_dnl_7; sleep 0.3; in_ set -pu -t "$pane" @claude; [ "$(state 'done')" = 'done' ]; ok $? "done in a tab that is not the current one: not seen"
in_ select-window -t main:2; [ "$(state 'done')" = "" ]; ok $? "done in the current one: seen"

# ---- the service and prefix g: the real program on this private server
start "$new/on.conf" "$T/claude -c 'read -r x'"; in_ set -p -t main:1 @claude ask
attach 160
"${env_[@]}" "$daneel" client run >"$T/service.log" 2>&1 & service=$!
for _ in $(seq 40); do lines | grep -q '!1 ✗0 ✓0 ⧗0' && break; sleep 0.25; done
lines | head -1 | grep -q '!1 ✗0 ✓0 ⧗0'; ok $? "the service: a question that waits is in the counts"
lines | tail -1 | grep -q 'hosts  host-a here  ! 1 asks'; ok $? "and with its machine"
[ "$(lines | head -1 | sed 's/│.*//' | wc -m)" = 18 ]; ok $? "as wide as the rows script takes them to be"
out send-keys -t o C-o g; for _ in $(seq 40); do out capture-pane -p -t o | grep -q '╭─' && break; sleep 0.25; done; sleep 1
out capture-pane -p -t o | grep '│.*host-a' >/dev/null; ok $? "prefix g: the panel"
out send-keys -t o q; sleep 1; out capture-pane -p -t o >"$T/screen"; grep -q 'hosts  host-a here' "$T/screen" && ! grep -q '╭─' "$T/screen"; ok $? "q: and it is gone"
# a click of the other button on the tab
lines >"$T/screen"; x=$(head -1 "$T/screen" | sed 's/1 w1.*//' | wc -m); out send-keys -t o -l "$(printf '\033[<2;%s;%sM\033[<2;%s;%sm' "$x" $((H - 1)) "$x" $((H - 1)))"; sleep 0.7
out capture-pane -p -t o >"$T/screen"; grep -q 'host-a · w1 — asks' "$T/screen" && grep -q 'Mark seen' "$T/screen" && grep -q 'Kill  *(X)' "$T/screen"; ok $? "the menu of a tab"
out send-keys -t o q; sleep 0.5
# its items are about the tab that was clicked, and what its name says is not a command
in_ new-window -d -t main -n t2 /bin/sh; in_ new-window -d -t main -n t3 /bin/sh; in_ rename-window -t main:t3 "z\"; run 'touch $T/pwned'"; redraw
on_tab() { # TEXT: a right click on the tab that says this
  local bar; bar=$(lines); bar=$(head -1 <<<"$bar"); bar=${bar%%"$1"*}; [ "$bar" != "$(head -1 <<<"$(lines)")" ] || return 1
  out send-keys -t o -l "$(printf '\033[<2;%s;%sM\033[<2;%s;%sm' "$((${#bar} + 1))" $((H - 1)) "$((${#bar} + 1))" $((H - 1)))"; sleep 0.7; }
on_tab '3 z"'; out send-keys -t o r; sleep 0.5; out capture-pane -p -t o >"$T/screen"; out send-keys -t o Enter; sleep 0.7
{ [ ! -e "$T/pwned" ] && grep -qF "z\"; run 'touch" "$T/screen" && [ "$(in_ display -p -t main:3 '#{window_name}')" = "z\"; run 'touch $T/pwned'" ]; }; ok $? "the menu, rename: an odd name is no command, and stays"
on_tab '3 z"'; out send-keys -t o '<'; sleep 0.7
[ "$(in_ list-windows -t main -F '#{window_name}' | cut -c1-2 | tr '\n' ' ')$(in_ display -p -t main '#{window_index}')" = 'w1 z" t2 1' ]; ok $? "the menu, swap left: the tab that was clicked, and the current one stays"
on_tab '1 w1'; out send-keys -t o '>'; sleep 0.7
[ "$(in_ list-windows -t main -F '#{window_name}' | cut -c1-2 | tr '\n' ' ')$(in_ display -p -t main '#{window_name}')" = 'z" w1 t2 w1' ]; ok $? "the menu, swap right: the current one goes along"
on_tab '2 w1'; out send-keys -t o '<'; sleep 0.7
on_tab '1 w1'; out send-keys -t o '<'; sleep 0.7; out send-keys -t o q; sleep 0.3; in_ list-windows -t main -F '#{window_name}' | head -1 | grep -qx w1; ok $? "the menu, swap left: not the first one"
in_ kill-window -t main:t2; in_ kill-window -t main:2
# Enter in the panel goes to the pane, on the screen that the panel is on
in_ new-window -d -t main -n other "$T/claude -c 'read -r x'"; in_ set -p -t main:1 -u @claude; in_ set -p -t main:other @claude done; sleep 4
out send-keys -t o C-o g; sleep 2; out send-keys -t o Enter; sleep 1
[ "$(in_ display -p -t main '#{window_name}')" = other ]; ok $? "Enter: to what waits"
kill $service; wait $service 2>/dev/null
stop
[ "$resurrect" = "$(stat -c %Y "$HOME/.tmux/resurrect" 2>/dev/null)" ] || echo "note: ~/.tmux/resurrect changed while this ran (the live server saves every 5 minutes)"
echo "$pass passed, $fail failed"; [ "$fail" = 0 ]
