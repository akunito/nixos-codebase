#!/usr/bin/env bash
# Write the initrd Wi-Fi config for the SSH unlock (AINF-514) from a NetworkManager connection, without the PSK
# ever being printed or passed as an argument: only the derived 64-hex PMK lands in the file (root 0600).
# Usage (on the laptop): sudo scripts/initrd-wifi-secret.sh "<NM connection name>" [country]   e.g. MyHomeWifi-5G PL
# Re-run after the home PSK changes, then deploy (the bootloader install re-appends the secret to every generation).
set -euo pipefail
con=${1:?NetworkManager connection name}; country=${2:-PL}
out=/etc/secrets/initrd/wpa_supplicant-initrd.conf
[ "$(id -u)" = 0 ] || { echo "run as root"; exit 1; }
umask 077
install -d -m 0700 /etc/secrets/initrd
ssid=$(nmcli -g 802-11-wireless.ssid connection show "$con")
psk=$(nmcli -s -g 802-11-wireless-security.psk connection show "$con")
pmk=$(printf '%s\n' "$psk" | wpa_passphrase "$ssid" | sed -n 's/^[[:space:]]*psk=\([0-9a-f]\{64\}\)$/\1/p')
unset psk
[ "${#pmk}" = 64 ] || { echo "could not derive the PMK (WPA2-PSK connection?)"; exit 1; }
tmp=$(mktemp "$out.XXXXXX")
printf 'country=%s\nnetwork={\n  ssid="%s"\n  key_mgmt=WPA-PSK\n  proto=RSN\n  pairwise=CCMP\n  psk=%s\n}\n' "$country" "$ssid" "$pmk" > "$tmp"
unset pmk
chmod 0600 "$tmp"; mv "$tmp" "$out"
stat -c '%n %a %U %s bytes' "$out"
