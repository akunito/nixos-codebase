# games-launcher polkit-probe: as the games uid, OUTSIDE any sandbox (in its system slice). Read-only calls only. The
# system-bus policy must refuse every one with the error NAME org.freedesktop.DBus.Error.AccessDenied (dbus-send
# prints it; busctl only maps it to "Access denied", as it does for other errno-mapped errors). Anything else = FAIL.
# The polkit rule itself needs root to exercise; the gate checks that 00-games-deny.rules sorts first.
fail=0
while read -r dest path method args; do
  # shellcheck disable=SC2086
  out=$(timeout 10 dbus-send --system --print-reply --reply-timeout=5000 --dest="$dest" "$path" "$method" $args 2>&1); rc=$?
  if [ $rc -ne 0 ] && printf '%s' "$out" | grep -q '^Error org\.freedesktop\.DBus\.Error\.AccessDenied:'; then echo "PASS denied: $dest $method"
  else echo "FAIL $dest $method: rc=$rc ${out:0:120}"; fail=1; fi
done <<'CALLS'
org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus.ListNames
org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager.CanReboot
org.freedesktop.UDisks2 /org/freedesktop/UDisks2/Manager org.freedesktop.UDisks2.Manager.GetBlockDevices dict:string:variant:
org.freedesktop.NetworkManager /org/freedesktop/NetworkManager org.freedesktop.NetworkManager.GetDevices
org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager.ListUnits
CALLS
exit $fail
