# diego-notify [--urgent] TITLE BODY — tell Diego something that needs him (AINF-703): a desktop notification on DESK
# AND a Telegram message, from whichever machine runs it.
#   Desktop: notify-send on this machine's session bus (best effort, any machine with a notification daemon), plus, when
#     this machine is not DESK, notify-send on DESK over `ssh` (Headscale lets DESK/X13 reach DESK:22; VPS/NAS -> DESK:22
#     is closed since AINF-500, so from there only Telegram arrives and the desktop line says so).
#     The remote command carries TITLE/BODY base64-encoded and decodes them on DESK: DESK's login shell is zsh, and
#     bash's %q does not protect a leading `=` (zsh EQUALS expansion: `=foo` -> "foo not found").
#   Telegram: POST to infra-bot's relay on the VPS tailnet address, /notify (plain text, the bot escapes it; urgent ->
#     the Alerts topic, else 🚀 Deploys). A bot without /notify yet (404) gets the old /deploy form (Deploys topic,
#     escaped here). No token on this side: the bot token is root 0400 (/etc/secrets/infra-notify.env) and the router's
#     sudo rule (AINF-685) only allows fixed texts, so caller text cannot go through infra-notify. Identity = the
#     tailnet source IP, as for /deploy. Telegram is a third party: never put secrets or private task content in TITLE/BODY.
# Same TITLE+BODY+urgency within DN_DEDUPE_SECS (600) is sent once; at most DN_MAX_PER_HOUR (30) sends per hour per user
# and machine (the bot token is shared with the Grafana alerts: a loop must not get it 429'd).
# Exit: 0 every channel delivered (or deduplicated), 3 partial (one channel), 1 nothing delivered, 4 hourly cap hit,
#   64 usage.
# Config (env, set by test-automation.nix): TA_SELF (this profile), DN_DESKTOP_PROFILE, DN_DESKTOP_SSH, DN_RELAY_URL,
#   DN_STATE (default $XDG_STATE_HOME/diego-notify).
set -u
usage() { echo "usage: diego-notify [--urgent] TITLE BODY" >&2; exit 64; }
urgent=0
while [ $# -gt 0 ]; do
  case $1 in
    --urgent) urgent=1; shift ;;
    --) shift; break ;;
    -h | --help) usage ;;
    -*) echo "diego-notify: unknown option $1" >&2; usage ;;
    *) break ;;
  esac
done
if [ $# -ne 2 ] || [ -z "$1" ]; then usage; fi
title=${1:0:200} body=${2:0:3000}
self=${TA_SELF:-unknown}
desk=${DN_DESKTOP_PROFILE:-DESK}
desk_ssh=${DN_DESKTOP_SSH:-}
relay=${DN_RELAY_URL:-}
host=$(hostname 2>/dev/null || echo "$self")
state=${DN_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/diego-notify}
mkdir -p "$state" 2>/dev/null || true
now=$(date +%s)

key=$(printf '%s\n%s\n%s' "$urgent" "$title" "$body" | sha256sum | cut -c1-16)
last=$(cat "$state/$key" 2>/dev/null || true)
case $last in '' | *[!0-9]*) last=0 ;; esac
if [ $((now - last)) -lt "${DN_DEDUPE_SECS:-600}" ]; then
  echo "diego-notify: same notice sent $((now - last)) s ago, not sent again"
  exit 0
fi
sent=0
if [ -f "$state/sent" ]; then
  sent=$(awk -v t=$((now - 3600)) '$1 > t' "$state/sent" | wc -l)
fi
if [ "$sent" -ge "${DN_MAX_PER_HOUR:-30}" ]; then
  echo "diego-notify: $sent notices in the last hour (cap ${DN_MAX_PER_HOUR:-30}), not sent: $title" >&2
  exit 4
fi

urg=normal
[ "$urgent" = 1 ] && urg=critical
dbody=$body
[ "$self" = "$desk" ] || dbody="$body"$'\n'"— $self"

local_desktop() {
  local bus=${DBUS_SESSION_BUS_ADDRESS:-}
  if [ -z "$bus" ] && [ -S "/run/user/$(id -u)/bus" ]; then bus="unix:path=/run/user/$(id -u)/bus"; fi
  [ -n "$bus" ] || return 1
  # 5-s cap: a bus with no notification daemon (server, session over SSH) must not stall the caller
  DBUS_SESSION_BUS_ADDRESS=$bus timeout 5 notify-send -u "$urg" -a Claude -i dialog-information -- "$title" "$dbody" >/dev/null 2>&1
}
remote_desktop() {
  [ -n "$desk_ssh" ] || return 1
  local cmd t64 b64
  t64=$(printf '%s' "$title" | base64 -w0) b64=$(printf '%s' "$dbody" | base64 -w0)
  # single-quoted base64 is inert in zsh and sh alike; $urg is normal|critical
  # shellcheck disable=SC2016 # $(id -u) and the decoders expand on DESK, not here
  cmd=$(printf 'env DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u)/bus timeout 5 notify-send -u %s -a Claude -i dialog-information -- "$(printf %%s '"'"'%s'"'"' | base64 -d)" "$(printf %%s '"'"'%s'"'"' | base64 -d)"' "$urg" "$t64" "$b64")
  # -F /dev/null: /etc/ssh/ssh_config's gpg-connect-agent Match exec stalls the first ssh ~9 s (claude-sync, measured 2026-10-20)
  timeout 15 ssh -F /dev/null -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new "$desk_ssh" "$cmd" </dev/null >/dev/null 2>&1
}
esc() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
post() { # post PATH < json -> HTTP status on stdout (000 = no answer)
  local code
  code=$(curl -sS --max-time 15 -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data-binary @- "$relay$1" 2>/dev/null) || code=000
  printf '%s' "${code:-000}"
}
t_via=""
telegram() {
  [ -n "$relay" ] || return 1
  local code icon="🔔" text
  code=$(jq -n --arg title "$title" --arg body "$body" --argjson urgent "$([ "$urgent" = 1 ] && echo true || echo false)" \
    --arg hostname "$host" '{title:$title, body:$body, urgent:$urgent, hostname:$hostname}' | post /notify)
  [ "$code" = 200 ] && return 0
  [ "$code" = 404 ] || return 1
  [ "$urgent" = 1 ] && icon="🚨"
  text="$icon <b>$(printf '%s' "$title" | esc)</b> · $(printf '%s' "$self" | esc)"$'\n'"$(printf '%s' "$body" | esc)"
  code=$(jq -n --arg text "$text" --arg hostname "$host" '{text:$text, hostname:$hostname}' | post /deploy)
  t_via=" (via /deploy: bot without /notify)"
  [ "$code" = 200 ]
}

d_ok=0 t_ok=0
if [ "$self" = "$desk" ]; then
  if local_desktop; then d_ok=1; d_msg="desktop $desk ok"; else d_msg="desktop $desk FAILED (no session bus or notification daemon)"; fi
else
  l_msg=""
  if local_desktop; then l_msg=" (+ local)"; fi
  if remote_desktop; then d_ok=1; d_msg="desktop $desk ok via ssh$l_msg"; else d_msg="desktop $desk FAILED (ssh ${desk_ssh:-unset}: unreachable, no agent key or asleep)$l_msg"; fi
fi
if telegram; then t_ok=1; t_msg="telegram ok$t_via"; else t_msg="telegram FAILED (relay ${relay:-unset})"; fi
echo "diego-notify: $d_msg | $t_msg"

if [ $((d_ok + t_ok)) -gt 0 ]; then
  { printf '%s\n' "$now" > "$state/$key.tmp" && mv -f "$state/$key.tmp" "$state/$key"; } 2>/dev/null || true
  { printf '%s\n' "$now" >> "$state/sent"; } 2>/dev/null || true
  # keep the stamp dir small: stamps older than a day go
  find "$state" -maxdepth 1 -type f ! -name sent -mmin +1440 -delete 2>/dev/null || true
  if [ "$(wc -l < "$state/sent" 2>/dev/null || echo 0)" -gt 500 ]; then
    tail -n 100 "$state/sent" > "$state/sent.tmp" 2>/dev/null && mv -f "$state/sent.tmp" "$state/sent"
  fi
fi
[ $((d_ok + t_ok)) -eq 2 ] && exit 0
[ $((d_ok + t_ok)) -eq 1 ] && exit 3
exit 1
