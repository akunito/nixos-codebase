# test-host — which machine runs the tests now (AINF-703). Candidates: DESK, LAPTOP_X13, DESK_A, DESK_A_DEV (TH_HOSTS).
#   test-host status                                   every host: reachability, load, memory, gaming, sway, Realme, leases
#   test-host pick [--need web|android|desktop|gpu]... [--project P]
#                                                      prints ONE host name on stdout (reasons on stderr)
#   test-host lease P [HOST] [--need N]... [--ttl HOURS]   pick (or take HOST) and record the lease; prints the host
#   test-host release P                                drop P's lease
# Busy-ness, measured on each host by test-host-probe.sh (locally for this machine, `ssh` for the others): other
# projects' leases, 1-min load / nproc, MemAvailable, a game (/run/llama-gaming/lock = gamemode's local-LLM lock,
# gamescope, gamemoded active), a Sway session (desktop), the Realme in `adb devices` (android). Reachability: the
# tailnet's Online flag (`tailscale status --json`), then the ssh probe itself, then (when the host has a HOSTNAME) the
# probe's kernel hostname: DESK_A and DESK_A_DEV are two OSes on one box, so only the booted one may answer as itself
# (another OS = state other-os, never tested on).
# Leases live in ONE file on the VPS (test-host-leases.sh, flock): every machine reaches it with the `vps` key over the
# tailnet, and a read-modify-write under flock is one ssh round trip. Not the claude-sync hub git repo: it syncs on hooks
# and a 15-min timer and merges conflicts by keeping both copies — wrong for a lock.
# A lease is advisory and TTL-bound (default 4 h, renew = lease again); several projects may share a host, a lease only
# weighs against it in `pick`. The Realme itself is exclusive: `realme-check --lease P`; the probe reports its live
# holder (realme_holder/realme_until), which status prints and `pick --need android` names, never refusing the host.
# Score (lower wins): 100 per other project's lease + load% + 50 when MemAvailable < 4 GiB; P's own leased host wins
# while it qualifies; ties go to this machine, then TH_HOSTS order. A gaming host never qualifies.
# `--need gpu` also refuses a host whose amdgpu gpu_busy_percent is >= 60 (an LLM or a game on the GPU).
# Exit: 0 ok, 1 no host qualifies, 3 lease store (VPS) unreachable (ssh 255 / timeout; lease/release fail, status/pick go
#   on without leases), 5 lease store answered with an error (`ERR …`, printed), 64 usage.
# ONLY_NEEDS (non-empty): the host is a candidate only when at least one --need is given and all of them are in its
#   caps; otherwise it is neither probed nor picked (status: not probed). `lease P HOST` names it explicitly and works.
# Config (env): TA_SELF, TH_HOSTS ("NAME|SSH|TAILNET_IP|CAPS|BLOCKED_REASON[|HOSTNAME[|ONLY_NEEDS]]" per line), TH_LEASE_SSH,
#   TH_LEASE_PORT, TH_PROBE, TH_LEASES (script paths), RC_SERIAL.
set -u
usage() {
  echo "usage: test-host status | pick [--need web|android|desktop|gpu]... [--project P] | lease P [HOST] [--need N]... [--ttl HOURS] | release P" >&2
  exit 64
}
self=${TA_SELF:-unknown}
serial=${RC_SERIAL:-603a358f}
hosts_spec=${TH_HOSTS:-}
[ -n "$hosts_spec" ] || { echo "test-host: TH_HOSTS is empty" >&2; exit 64; }
lease_ssh=${TH_LEASE_SSH:-}
lease_port=${TH_LEASE_PORT:-22}
probe=${TH_PROBE:?TH_PROBE unset}
leases_sh=${TH_LEASES:?TH_LEASES unset}
user=$(id -un)
valid() { case $1 in '' | *[!A-Za-z0-9._-]*) return 1 ;; esac; [ ${#1} -le 64 ]; }

names=() ; declare -A H_SSH H_IP H_CAPS H_BLOCK H_HOSTNAME H_ONLY
while IFS='|' read -r n s ip caps block hn only; do
  [ -n "$n" ] || continue
  names+=("$n"); H_SSH[$n]=$s; H_IP[$n]=$ip; H_CAPS[$n]=$caps; H_BLOCK[$n]=$block; H_HOSTNAME[$n]=$hn; H_ONLY[$n]=$only
done <<< "$hosts_spec"
only_skip() { # only_skip HOST NEEDS -> why an ONLY_NEEDS host is no candidate for NEEDS; empty = candidate (or not ONLY_NEEDS)
  local n=$1 need miss=""
  [ -n "${H_ONLY[$n]}" ] || return 0
  [ -n "${2// /}" ] || { echo "no --need"; return 0; }
  for need in $2; do case ",${H_CAPS[$n]}," in *",$need,"*) ;; *) miss+=" $need" ;; esac; done
  [ -z "$miss" ] || echo "lacks$miss"
}
canon() { # accept the profile name or a short alias
  local a; a=$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')
  case $a in X13) a=LAPTOP_X13 ;; DESKA) a=DESK_A ;; DESKADEV | DEVBOX) a=DESK_A_DEV ;; esac
  [ -n "${H_SSH[$a]+x}" ] && { echo "$a"; return 0; }
  return 1
}
sshq() { # sshq TARGET PORT ARGS… — -F /dev/null: the gpg-connect-agent Match exec stalls the first ssh ~9 s (claude-sync)
  local t=$1 p=$2; shift 2
  timeout "${TH_SSH_TIMEOUT:-20}" ssh -F /dev/null -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -p "$p" "$t" "$@"
}
store() { # store OP ARGS… -> the remote script's stdout; 3 = unreachable (ssh 255, timeout 124), 5 = store error (ERR …)
  [ -n "$lease_ssh" ] || return 3
  local out rc=0
  out=$(sshq "$lease_ssh" "$lease_port" sh -s -- "$@" < "$leases_sh" 2>/dev/null) || rc=$?
  [ -z "$out" ] || printf '%s\n' "$out"
  case $rc in 0) case $out in ERR*) return 5 ;; esac; return 0 ;; 255 | 124 | 137) return 3 ;; *) return 5 ;; esac
}

W=$(mktemp -d "${TMPDIR:-/tmp}/test-host.XXXXXX")
trap 'rm -rf "$W"' EXIT

# --- gather -------------------------------------------------------------------------------------------------------
leases_ok=0
gather_leases() {
  local rc=0
  store list > "$W/leases" || rc=$?
  if [ "$rc" = 0 ]; then : > "$W/leases.ok"; else head -c 300 "$W/leases" > "$W/leases.err"; : > "$W/leases"; echo "$rc" >> "$W/leases.err"; fi
}
lease_problem() { # one phrase for status/pick when the leases are unknown
  if [ -s "$W/leases.err" ] && [ "$(tail -n 1 "$W/leases.err")" = 5 ]; then
    echo "VPS lease store error: $(head -n 1 "$W/leases.err")"
  else
    echo "VPS lease store unreachable (${lease_ssh:-unset})"
  fi
}
online() { # tailnet Online flag of an IP from the local tailscaled ("" = unknown)
  [ -s "$W/ts.json" ] || return 0
  jq -r --arg ip "$1" '[.Peer[]? | select(any(.TailscaleIPs[]?; . == $ip))] | if length == 0 then "" else (.[0].Online | tostring) end' "$W/ts.json" 2>/dev/null
}
gather_hosts() { # gather_hosts NEEDS
  timeout 5 tailscale status --json > "$W/ts.json" 2>/dev/null || : > "$W/ts.json"
  local n r
  for n in "${names[@]}"; do
    if [ -n "${H_BLOCK[$n]}" ]; then printf 'state=blocked\nts=%s\n' "$(online "${H_IP[$n]}")" > "$W/h.$n"; continue; fi
    # no ssh unless the request needs it: on DESK_A each akunito login (no linger) starts+stops user@1002, whose gamesaves-sync-on-exit ExecStop syncs to the NAS
    r=$(only_skip "$n" "${1:-}")
    if [ -n "$r" ]; then printf 'state=not-probed\nwhy=%s\nts=%s\n' "$r" "$(online "${H_IP[$n]}")" > "$W/h.$n"; continue; fi
    if [ "$n" = "$self" ]; then
      { echo "state=ok"; sh -s -- "$serial" < "$probe" 2>/dev/null; } > "$W/h.$n" &
      continue
    fi
    if [ "$(online "${H_IP[$n]}")" = false ]; then echo "state=offline" > "$W/h.$n"; continue; fi
    (
      if out=$(sshq "${H_SSH[$n]}" 22 sh -s -- "$serial" < "$probe" 2>/dev/null) && [ -n "$out" ]; then
        got=$(printf '%s\n' "$out" | awk -F= '$1 == "hostname" { print $2; exit }')
        if [ -n "${H_HOSTNAME[$n]}" ] && [ "$got" != "${H_HOSTNAME[$n]}" ]; then
          printf 'state=other-os\ngot_hostname=%s\n' "${got:-none}"
        else
          printf 'state=ok\n%s\n' "$out"
        fi
      else
        echo "state=unreachable"
      fi
    ) > "$W/h.$n" &
  done
  gather_leases &
  wait
  # gather_leases ran in a subshell: its result is the marker file
  [ -e "$W/leases.ok" ] && leases_ok=1
  return 0
}
val() { awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$W/h.$1"; }
hhmm() { case $1 in '' | *[!0-9]*) echo "?" ;; *) date -d "@$1" +%H:%M ;; esac; }
lease_of() { awk -v p="$1" '$1 == p { print $2; exit }' "$W/leases"; }
others_on() { awk -v h="$1" -v p="$2" '$2 == h && $1 != p { printf "%s%s", sep, $1; sep = "," }' "$W/leases"; }

# --- commands -----------------------------------------------------------------------------------------------------
cmd_status() {
  gather_hosts ""
  printf '%-11s %-12s %5s %7s %4s %-10s %-5s %-8s %-24s %s\n' HOST STATE LOAD MEM_GB GPU% GAMING SWAY REALME LEASES CAPS
  local n st load mem g gb sw r l
  for n in "${names[@]}"; do
    st=$(val "$n" state)
    if [ "$st" = blocked ]; then
      printf '%-11s %-12s tailnet %s; cannot be a test host: %s\n' "$n" blocked "$(val "$n" ts | sed 's/^true$/online/; s/^false$/offline/; s/^$/unknown/')" "${H_BLOCK[$n]}"
      continue
    fi
    if [ "$st" = not-probed ]; then
      printf '%-11s %-12s tailnet %s; not probed (onlyNeeds: only for --need %s)\n' "$n" "$st" "$(val "$n" ts | sed 's/^true$/online/; s/^false$/offline/; s/^$/unknown/')" "${H_CAPS[$n]}"
      continue
    fi
    if [ "$st" = other-os ]; then
      printf '%-11s %-12s answered as %s, not %s: the box runs its other OS\n' "$n" "$st" "$(val "$n" got_hostname)" "${H_HOSTNAME[$n]}"
      continue
    fi
    if [ "$st" != ok ]; then printf '%-11s %-12s\n' "$n" "$st"; continue; fi
    load=$(awk -v l="$(val "$n" load1)" -v c="$(val "$n" nproc)" 'BEGIN { if (c < 1) c = 1; printf "%d%%", l * 100 / c }')
    mem=$(awk -v k="$(val "$n" memavail_kb)" 'BEGIN { printf "%.1f", k / 1048576 }')
    g=$(val "$n" gaming); sw=$(val "$n" sway); r=$(val "$n" realme)
    l=$(others_on "$n" "")
    [ "$n" = "$self" ] && st="ok(self)"
    gb=$(val "$n" gpu_busy)
    printf '%-11s %-12s %5s %7s %4s %-10s %-5s %-8s %-24s %s\n' "$n" "$st" "$load" "$mem" "${gb:--}" "${g:--}" "$sw" "$r" "${l:--}" "${H_CAPS[$n]}"
  done
  for n in "${names[@]}"; do
    r=$(val "$n" realme_holder)
    [ -z "$r" ] || echo "Realme on $n: held by $r until $(hhmm "$(val "$n" realme_until)") (realme-check --lease P --wait SECS queues)"
  done
  if [ "$leases_ok" = 1 ]; then
    echo "leases (VPS): $(wc -l < "$W/leases")"
    awk '{ printf "  %-20s %-11s until %s  by %s\n", $1, $2, strftime("%Y-%m-%d %H:%M", $3), $4 }' "$W/leases"
  else
    echo "leases: $(lease_problem): status shows load only"
  fi
}

# choose NEEDS PROJECT -> prints the host, reasons to stderr; 1 = none
choose() {
  local needs=${1# } project=$2 n need st g gb score best="" bestscore=999999 own why="" olist rh r
  own=$(lease_of "$project")
  for n in "${names[@]}"; do
    st=$(val "$n" state)
    if [ "$st" = not-probed ]; then why+="  $n: $(val "$n" why) (onlyNeeds: only for --need ${H_CAPS[$n]}; not probed)"$'\n'; continue; fi
    if [ "$st" != ok ]; then why+="  $n: ${st}${H_BLOCK[$n]:+ (${H_BLOCK[$n]})}"$'\n'; continue; fi
    local miss=""
    for need in $needs; do
      case ",${H_CAPS[$n]}," in *",$need,"*) ;; *) miss+=" $need"; continue ;; esac
      [ "$need" = desktop ] && [ "$(val "$n" sway)" != yes ] && miss+=" desktop(no Sway session)"
      [ "$need" = android ] && [ "$(val "$n" realme)" != device ] && miss+=" android(Realme $(val "$n" realme))"
      if [ "$need" = gpu ]; then gb=$(val "$n" gpu_busy); if [ -n "$gb" ] && [ "$gb" -ge 60 ]; then miss+=" gpu(busy $gb%)"; fi; fi
    done
    if [ -n "$miss" ]; then why+="  $n: lacks$miss"$'\n'; continue; fi
    g=$(val "$n" gaming)
    if [ -n "$g" ]; then why+="  $n: gaming ($g)"$'\n'; continue; fi
    olist=$(others_on "$n" "$project")
    score=$(awk -v l="$(val "$n" load1)" -v c="$(val "$n" nproc)" -v m="$(val "$n" memavail_kb)" -v o="$olist" \
      'BEGIN { if (c < 1) c = 1; s = (o == "" ? 0 : split(o, a, ",")) * 100 + l * 100 / c; if (m < 4194304) s += 50; printf "%d", s }')
    [ -n "$own" ] && [ "$own" = "$n" ] && score=-1
    rh=""
    case " $needs " in *" android "*) r=$(val "$n" realme_holder); [ -z "$r" ] || rh=", Realme held by $r until $(hhmm "$(val "$n" realme_until)"): realme-check --wait" ;; esac
    why+="  $n: score $score (load $(val "$n" load1)/$(val "$n" nproc), other leases: ${olist:-none}$rh)"$'\n'
    if [ "$score" -lt "$bestscore" ] || { [ "$score" -eq "$bestscore" ] && [ "$n" = "$self" ]; }; then best=$n; bestscore=$score; fi
  done
  [ "$leases_ok" = 1 ] || why+="  (leases unknown: $(lease_problem))"$'\n'
  if [ -z "$best" ]; then
    printf 'test-host: no host qualifies for [%s]\n%s' "${needs:-any}" "$why" >&2
    return 1
  fi
  printf 'test-host: %s for [%s]%s\n%s' "$best" "${needs:-any}" "${project:+ project $project}" "$why" >&2
  echo "$best"
}

parse_needs() { # sets needs, project, ttl, host_arg from the remaining args
  needs="" project="${project:-}" ttl=4 host_arg=""
  while [ $# -gt 0 ]; do
    case $1 in
      --need) [ $# -ge 2 ] || usage
        case $2 in web | android | desktop | gpu) needs+=" $2" ;; *) echo "test-host: --need is web|android|desktop|gpu" >&2; exit 64 ;; esac
        shift 2 ;;
      --project) [ $# -ge 2 ] || usage; project=$2; shift 2 ;;
      --ttl) [ $# -ge 2 ] || usage; ttl=$2; shift 2 ;;
      -*) usage ;;
      *) [ -z "$host_arg" ] || usage; host_arg=$1; shift ;;
    esac
  done
  case $ttl in '' | *[!0-9]* | 0*) echo "test-host: --ttl is whole hours >= 1" >&2; exit 64 ;; esac
  [ -z "$project" ] || valid "$project" || { echo "test-host: project names are [A-Za-z0-9._-], <= 64" >&2; exit 64; }
}

cmd=${1:-}
[ $# -gt 0 ] && shift
case $cmd in
  status) [ $# -eq 0 ] || usage; cmd_status ;;
  pick)
    parse_needs "$@"; [ -z "$host_arg" ] || usage
    gather_hosts "$needs"; choose "$needs" "$project" ;;
  lease)
    [ $# -ge 1 ] || usage
    project=$1; shift
    valid "$project" || { echo "test-host: project names are [A-Za-z0-9._-], <= 64" >&2; exit 64; }
    parse_needs "$@"
    if [ -n "$host_arg" ]; then
      h=$(canon "$host_arg") || { echo "test-host: unknown host $host_arg (${names[*]})" >&2; exit 64; }
      if [ -n "${H_BLOCK[$h]}" ]; then echo "test-host: $h cannot be a test host: ${H_BLOCK[$h]}" >&2; exit 1; fi
    else
      gather_hosts "$needs"
      if [ "$leases_ok" != 1 ]; then
        echo "test-host: $(lease_problem), no lease taken" >&2
        if [ -s "$W/leases.err" ] && [ "$(tail -n 1 "$W/leases.err")" = 5 ]; then exit 5; fi
        exit 3
      fi
      h=$(choose "$needs" "$project") || exit 1
    fi
    holder=$(printf '%s@%s' "$user" "$self" | tr -c 'A-Za-z0-9._:@-' '_')
    rc=0; out=$(store lease "$project" "$h" $((ttl * 3600)) "$holder") || rc=$?
    case $rc in 0) ;; 3) echo "test-host: VPS lease store unreachable (${lease_ssh:-unset}), no lease taken" >&2; exit 3 ;;
      *) echo "test-host: lease store error, no lease taken: $out" >&2; exit 5 ;; esac
    case $out in OK*) ;; *) echo "test-host: lease store said: $out" >&2; exit 5 ;; esac
    echo "test-host: $project leased $h for $ttl h" >&2
    echo "$h" ;;
  release)
    if [ $# -ne 1 ] || ! valid "$1"; then usage; fi
    rc=0; out=$(store release "$1") || rc=$?
    case $rc in 0) ;; 3) echo "test-host: VPS lease store unreachable (${lease_ssh:-unset})" >&2; exit 3 ;;
      *) echo "test-host: lease store error: $out" >&2; exit 5 ;; esac
    echo "test-host: $1 ${out#OK }" ;;
  *) usage ;;
esac
