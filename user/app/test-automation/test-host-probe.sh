# test-host probe: runs on each candidate host (`sh -s -- SERIAL < this`, locally or over ssh) and prints key=value lines.
# Plain POSIX sh: the remote login shell is zsh, `sh -s` is bash on NixOS. Read-only and cheap (a few pgrep and sysfs
# reads): nothing here starts a server or activates a D-Bus service.
serial=${1:-}
read -r l1 _ < /proc/loadavg
echo "load1=$l1"
echo "nproc=$(nproc 2>/dev/null || echo 1)"
echo "memavail_kb=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)"
# kernel hostname: test-host refuses a host whose box booted another OS (DESK_A vs DESK_A_DEV share the hardware)
read -r hn < /proc/sys/kernel/hostname
echo "hostname=$hn"
g=""
# /run/llama-gaming/lock: touched by gamemode's start hook on hosts with the local-LLM gaming lock (system/app/gamemode.nix)
# TH_GAMING_LOCK: the tests point it at a stub (only a local run sees it; over ssh the default applies)
[ -e "${TH_GAMING_LOCK:-/run/llama-gaming/lock}" ] && g="gaming-lock"
pgrep -x gamescope >/dev/null 2>&1 && g="${g:+$g,}gamescope"
pgrep -x gamescope-wl >/dev/null 2>&1 && g="${g:+$g,}gamescope"
# Steam does not wrap its games in gamemoderun: every Steam game runs under `reaper SteamLaunch AppId=N -- …`
pgrep -f 'reaper SteamLaunch AppId=' >/dev/null 2>&1 && g="${g:+$g,}steam-game"
# Lutris/umu/Proton games outside Steam: a running wineserver
pgrep -x wineserver >/dev/null 2>&1 && g="${g:+$g,}wine"
# only ask gamemoded when OUR uid runs one: `gamemoded -s` goes to our session bus and would D-Bus-activate it there.
# Another uid's gamemoded (Aga on DESK_A) cannot be asked, and its presence means nothing: once activated it stays up
# with no game (akunito's ran 10 h with no game, DESK_A 2026-12-14). Her games show up as steam-game/wine/gamescope.
if pgrep -u "$(id -u)" -x gamemoded >/dev/null 2>&1; then
  if gamemoded -s 2>/dev/null | grep -q 'is active'; then g="${g:+$g,}gamemode"; fi
fi
echo "gaming=$g"
# highest amdgpu busy % over the cards (sysfs, no tool); empty on GPUs without the file
gb=""
for f in /sys/class/drm/card*/device/gpu_busy_percent; do
  [ -r "$f" ] || continue
  read -r v < "$f" 2>/dev/null || continue
  case $v in '' | *[!0-9]*) continue ;; esac
  if [ -z "$gb" ] || [ "$v" -gt "$gb" ]; then gb=$v; fi
done
echo "gpu_busy=$gb"
s=no
for f in /run/user/"$(id -u)"/sway-ipc.*.sock; do [ -S "$f" ] && s=yes; done
echo "sway=$s"
r=unknown
# the system adb = the same pkgs.android-tools as adb-server.service (system/app/adb.nix); only when a server runs
a=/run/current-system/sw/bin/adb
[ -x "$a" ] || a=$(command -v adb 2>/dev/null)
if [ -n "$serial" ] && [ -n "$a" ] && pgrep -x adb >/dev/null 2>&1; then
  r=$(timeout 5 "$a" devices 2>/dev/null | tr -d '\r' | awk -v s="$serial" '$1 == s { print $2 }')
  r=${r:-absent}
fi
echo "realme=$r"
# realme-check's device lease on this host (hold.SERIAL, realme-check.sh): live = not expired and, when a PID:START is
# recorded, that process still runs with that start time. Shown by test-host, never a reason to refuse the host
# (realme-check --wait queues for the phone). The same fixed path as realme-check; RC_HOLD_DIR only with RC_TEST=1.
case $serial in '' | *[!A-Za-z0-9._:-]*) ;; *)
  hd=/run/user/$(id -u)/realme-check
  if [ "${RC_TEST:-}" = 1 ] && [ -n "${RC_HOLD_DIR:-}" ]; then hd=$RC_HOLD_DIR; fi
  hf=$hd/hold.$serial
  [ -f "$hf" ] || hf=$hd/hold
  if [ -r "$hf" ] && read -r hp hu hpid _ < "$hf"; then
    case $hu in '' | *[!0-9]*) hu=0 ;; esac
    live=0
    [ "$hu" -gt "$(date +%s)" ] && live=1
    case $hpid in *:*)
      p=${hpid%%:*}
      case $p in '' | *[!0-9]*) ;; *)
        st=$(awk '{ sub(/.*\) /, ""); print $20 }' "/proc/$p/stat" 2>/dev/null)
        [ "$st" = "${hpid#*:}" ] || live=0 ;;
      esac ;;
    esac
    if [ "$live" = 1 ]; then echo "realme_holder=$hp"; echo "realme_until=$hu"; fi
  fi ;;
esac
