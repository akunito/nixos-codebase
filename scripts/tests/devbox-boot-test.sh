#!/usr/bin/env bash
# Tests of system/hardware/devbox-boot.sh under bash -euo pipefail (what writeShellApplication wraps it in), with stub
# efibootmgr (canned `-v` output of a 3-ESP box shaped like efibootmgr 18, records -o/-n) and systemctl (records argv).
# Not covered: real firmware NVRAM writes.
# Usage: scripts/tests/devbox-boot-test.sh   (exit 0 = all pass)
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
src=${DEVBOX_SRC:-$here/system/hardware/devbox-boot.sh}
W=$(mktemp -d "${TMPDIR:-/tmp}/devbox-boot-test.XXXXXX")
trap 'rm -rf "$W"' EXIT
pass=0 fail=0
ok() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "  FAIL $1: got '$2' want '$3'"; fi; }
mkdir -p "$W/bin"
cat > "$W/bin/efibootmgr" <<EOF
#!/usr/bin/env bash
case \$1 in
  -v) cat "$W/efi" ;;
  -o|-n) printf '%s %s\n' "\$1" "\$2" >> "$W/efi.log" ;;
  *) exit 9 ;;
esac
EOF
cat > "$W/bin/findmnt" <<EOF
#!/usr/bin/env bash
cat "$W/boot.partuuid"
EOF
cat > "$W/bin/systemctl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$W/systemctl.log"
EOF
chmod +x "$W/bin/"*
AGA=0b1c2d3e-0000-4000-8000-00000000000a
DEV=5E6F7A8B-1111-4111-8111-11111111111d
WIN=9a8b7c6d-2222-4222-8222-222222222222
efi() { # efi BOOTORDER
  cat > "$W/efi" <<EOF
BootCurrent: 0001
Timeout: 1 seconds
BootOrder: $1
Boot0000* Windows Boot Manager	HD(1,GPT,$WIN,0x800,0x32000)/\\EFI\\Microsoft\\Boot\\bootmgfw.efi
Boot0001* Linux Boot Manager	HD(1,GPT,$AGA,0x800,0x200000)/\\EFI\\systemd\\systemd-bootx64.efi
Boot0003* Linux Boot Manager	HD(1,GPT,$(echo $DEV | tr 'A-F' 'a-f'),0x800,0x200000)/\\EFI\\systemd\\systemd-bootx64.efi
Boot0004* UEFI OS	HD(1,GPT,$AGA,0x800,0x200000)/\\EFI\\BOOT\\BOOTX64.EFI
EOF
}
run() { : > "$W/efi.log"; : > "$W/systemctl.log"; PATH="$W/bin:$PATH" bash -euo pipefail "$src" "$@" > "$W/out" 2> "$W/err"; echo $?; }

echo "$DEV" > "$W/boot.partuuid"
efi 0001,0003,0000
ok "entry by PARTUUID (upper-case arg, lower-case firmware)" "$(run entry $DEV; cat "$W/out")" "0"$'\n'"0003"
ok "entry: Aga's first match, not the fallback 0004" "$(run entry $AGA; cat "$W/out")" "0"$'\n'"0001"
ok "next sets BootNext only" "$(run next $DEV; cat "$W/efi.log")" "0"$'\n'"-n 0003"
ok "next reboots" "$(cat "$W/systemctl.log")" "reboot"
ok "next never touches BootOrder" "$(grep -c '^-o' "$W/efi.log")" 0
ok "next without reboot" "$(DEVBOX_NO_REBOOT=1 run next $DEV; wc -c < "$W/systemctl.log")" "0"$'\n'"0"
echo "$AGA" > "$W/boot.partuuid"
ok "next to an ESP not mounted here (Aga's) = 3" "$(run next $DEV)" 3
ok "  ... no BootNext, no reboot" "$(cat "$W/efi.log" "$W/systemctl.log" | wc -c)" 0
: > "$W/boot.partuuid"
ok "next with no /boot ESP = 3" "$(run next $DEV)" 3
echo "$DEV" > "$W/boot.partuuid"
ok "first moves it first" "$(run first $DEV; cat "$W/efi.log")" "0"$'\n'"-o 0003,0001,0000"
efi 0003,0001,0000
ok "first when already first writes nothing" "$(run first $DEV; wc -c < "$W/efi.log")" "0"$'\n'"0"
ok "unknown PARTUUID: entry = 2" "$(run entry 00000000-0000-0000-0000-000000000000)" 2
ok "unknown PARTUUID: next = 2, no reboot" "$(run next 00000000-0000-0000-0000-000000000000; wc -c < "$W/systemctl.log")" "2"$'\n'"0"
ok "unknown PARTUUID: first = 0 (boot oneshot)" "$(run first 00000000-0000-0000-0000-000000000000; wc -c < "$W/efi.log")" "0"$'\n'"0"
ok "a partial PARTUUID never matches" "$(run entry ${DEV%-*})" 2
ok "bad PARTUUID" "$(run entry 'x;reboot')" 64
ok "usage" "$(run entry)" 64
ok "bad mode" "$(run sideways $DEV)" 64
echo
echo "devbox-boot-test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
