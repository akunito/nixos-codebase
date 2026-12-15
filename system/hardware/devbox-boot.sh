# devbox-boot MODE ESP_PARTUUID — the firmware boot entry of this install's ESP, found in `efibootmgr -v` by the
# PARTUUID in its HD(…,GPT,<uuid>,…) device path (three OSes on one box = three ESPs, all "Linux Boot Manager").
#   entry   print the entry number (exit 2 when there is none)
#   first   move it first in BootOrder (devBoxBootOrderFirst); no entry = a message and exit 0, as a boot oneshot
#   next    one-shot BootNext = it, then `systemctl reboot` (DEVBOX_NO_REBOOT=1: set only); exit 3 unless it is the ESP
#           mounted at /boot. A reboot of the dev OS comes
#           back to it while BootOrder keeps another OS first (DESK_A_DEV: Aga's DESK_A decides power-on, power loss,
#           watchdog and every plain reboot).
# Firmware hand-off between OSes is BootNext, never `bootctl set-oneshot`: bootctl only sees its own ESP's entries.
# Tests: scripts/tests/devbox-boot-test.sh (stub efibootmgr/systemctl).
[ $# -eq 2 ] || { echo "usage: devbox-boot entry|first|next ESP_PARTUUID" >&2; exit 64; }
mode=$1
uuid=$(printf '%s' "$2" | tr 'A-F' 'a-f')
case $uuid in '' | *[!0-9a-f-]*) echo "devbox-boot: bad PARTUUID '$2'" >&2; exit 64 ;; esac
out=$(efibootmgr -v)
entry=$(printf '%s\n' "$out" | tr '[:upper:]' '[:lower:]' | grep "hd([0-9a-f]*,gpt,$uuid," | sed -n 's/^boot\([0-9a-f]\{4\}\).*/\1/p' | head -n 1 || true)
entry=$(printf '%s' "$entry" | tr 'a-f' 'A-F')
if [ -z "$entry" ]; then
  echo "devbox-boot: no firmware entry for ESP $uuid" >&2
  [ "$mode" = first ] && exit 0
  exit 2
fi
case $mode in
  entry) echo "$entry" ;;
  first)
    order=$(printf '%s\n' "$out" | sed -n 's/^BootOrder: //p' | tr 'a-f' 'A-F')
    rest=$(printf '%s\n' "$order" | tr ',' '\n' | grep -vx "$entry" | paste -sd, - || true)
    new="$entry${rest:+,$rest}"
    if [ "$order" != "$new" ]; then efibootmgr -o "$new" > /dev/null; echo "devbox-boot: BootOrder $order -> $new"; fi ;;
  next)
    # a PARTUUID of another OS's ESP (Aga's) would reboot silently into that OS: only BootNext to the ESP mounted here
    own=$(findmnt -no PARTUUID /boot 2> /dev/null | tr '[:upper:]' '[:lower:]' || true)
    if [ "$own" != "$uuid" ]; then echo "devbox-boot: $uuid is not the ESP mounted at /boot (${own:-none}); refusing" >&2; exit 3; fi
    efibootmgr -n "$entry" > /dev/null
    echo "devbox-boot: BootNext = $entry"
    [ "${DEVBOX_NO_REBOOT:-}" = 1 ] || systemctl reboot ;;
  *) echo "devbox-boot: unknown mode $mode" >&2; exit 64 ;;
esac
