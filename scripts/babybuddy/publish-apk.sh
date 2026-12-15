#!/usr/bin/env bash
# Publish our build of Baby Buddy for Android at https://babybuddy.local.akunito.com/android/ (AINF-567), behind the
# same Pocket ID gate as Baby Buddy (nginx-local gatedAliases). Refuses an APK not signed by OUR key.
# usage: scripts/babybuddy/publish-apk.sh [--same] ~/Projects/babybuddy-android/dist/babybuddy-akunito-<ver>.apk
# AINF-590: also writes latest.json, which the app reads through /api/android/latest/ (server fork evolution/android_update.py,
# AKUNITO_ANDROID_DIR) to offer a one-tap update. versionCode must grow (--same re-publishes the current one).
set -euo pipefail
same=0; [ "${1:-}" = --same ] && { same=1; shift; }
apk=$(readlink -f "${1:?usage: publish-apk.sh [--same] <apk>}")
[ -s "$apk" ] || { echo "no such apk: $apk" >&2; exit 1; }
# Certificate of secrets/babybuddy-android-release.keystore (alias babybuddy), recorded when it was generated.
cert=9bd7a735f08d07f6eaac2f85127bba005d66aab5286dbff6dd6358907dee214b
app=${BB_ANDROID_REPO:-$HOME/Projects/babybuddy-android}
img=babybuddy-android-build:$(sha256sum "$app/tools/akunito/Dockerfile" | cut -c1-12)
docker image inspect "$img" >/dev/null 2>&1 || { echo "build image $img missing: run tools/akunito/build.sh in $app" >&2; exit 1; }
bt=/opt/android-sdk/build-tools/35.0.0
# apksigner and aapt2 run SEPARATELY and the signer line is matched anchored: aapt2's versionName is text the APK
# author controls, so grepping the combined output let any key pass (Opus audit 2026-11-22).
certs=$(docker run --rm --network none -v "${apk}:/a.apk:ro" "$img" $bt/apksigner verify --print-certs /a.apk)
badging=$(docker run --rm --network none -v "${apk}:/a.apk:ro" "$img" sh -c "$bt/aapt2 dump badging /a.apk | head -1")
if ! printf '%s\n' "$certs" | grep -qx "Signer #1 certificate SHA-256 digest: $cert" || printf '%s\n' "$certs" | grep -q -E '^(Signer #2|Source Stamp)'; then
  echo "REFUSED: not signed by exactly our key" >&2; printf '%s\n' "$certs" | grep -i digest >&2; exit 1
fi
pkg=$(printf '%s\n' "$badging" | grep -oP "^package: name='\K[^']+")
ver=$(printf '%s\n' "$badging" | grep -oP "versionName='\K[^']+")
code=$(printf '%s\n' "$badging" | grep -m1 -oP " versionCode='\K[0-9]+(?=')" | head -1)
# the server (evolution/android_update.py) caps versionCode at 2100000000 and would answer 204 above it
[[ $code =~ ^[1-9][0-9]{0,9}$ ]] && [ "$code" -le 2100000000 ] || { echo "REFUSED: odd versionCode '$code'" >&2; exit 1; }
[ "$pkg" = com.akunito.babybuddy ] || { echo "REFUSED: package is '$pkg'" >&2; exit 1; }
# Goes into a file name and into index.html on the Baby Buddy origin: no markup, no slashes.
[[ $ver =~ ^[0-9A-Za-z._-]+$ ]] || { echo "REFUSED: odd versionName" >&2; exit 1; }
sha=$(sha256sum "$apk" | cut -d' ' -f1)
size=$(stat -c %s "$apk")
# The phones offer an update only for a higher versionCode; publishing a lower or equal one would strand them silently.
# Only a MISSING latest.json means "first publish"; an unreadable one or an ssh error stops here: $(…) under
# set -e + pipefail (a <(…) process substitution's status would be ignored).
out=$(ssh -A -p 56777 akunito@100.64.0.6 'f=/var/www/babybuddy-android/latest.json; if [ -e "$f" ]; then cat "$f"; else echo "{}"; fi' | python3 -I -c 'import json,sys
m=json.load(sys.stdin)
c=m.get("versionCode", 0)
assert type(c) is int and c >= 0, c
print(c, m.get("sha256", "-"), m.get("file", "-"))')
read -r cur cursha curfile <<<"$out"
[[ $cur =~ ^[0-9]+$ ]] || { echo "REFUSED: cannot read the published versionCode ('$cur')" >&2; exit 1; }
if [ "$same" = 1 ]; then
  [ "$code" -eq "$cur" ] || { echo "REFUSED: --same but versionCode $code != published $cur" >&2; exit 1; }
  # same name, same code: different bytes would be served under the old manifest's sha ("download damaged")
  [ "$sha" = "$cursha" ] || { echo "REFUSED: --same with different bytes; bump versionCode instead" >&2; exit 1; }
elif [ "$code" -le "$cur" ]; then echo "REFUSED: versionCode $code <= published $cur (bump it, or --same to re-publish)" >&2; exit 1
# the file is named by versionName: same name + new code would overwrite the served APK before latest.json moves
elif [ "babybuddy-akunito-$ver.apk" = "$curfile" ]; then echo "REFUSED: versionName $ver is already published; bump it too" >&2; exit 1; fi
name=babybuddy-akunito-$ver.apk
w=$(mktemp -d); trap 'rm -rf "$w"' EXIT
cp "$apk" "$w/$name"; printf '%s  %s\n' "$sha" "$name" > "$w/$name.sha256"
python3 -I -c 'import json,sys; c,n,f,h,s,k=sys.argv[1:]; print(json.dumps({"versionCode":int(c),"versionName":n,"file":f,"sha256":h,"size":int(s),"cert":k}))' \
  "$code" "$ver" "$name" "$sha" "$size" "$cert" > "$w/latest.json.new"
cat > "$w/index.html" <<HTML
<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Baby Buddy for Android</title><style>body{font:16px/1.5 system-ui,sans-serif;max-width:40rem;margin:2rem auto;padding:0 16px;background:#fff;color:#111}
@media (prefers-color-scheme:dark){body{background:#111;color:#eee}a{color:#8cf}}code{word-break:break-all}a.b{display:inline-block;padding:.8rem 1.2rem;border-radius:.5rem;background:#2a6;color:#fff;text-decoration:none}</style></head>
<body><h1>Baby Buddy for Android</h1>
<p>Our own build of the official app, hardened (no backups, HTTPS only, no "Contact developer"), signed with our key.</p>
<p><a class="b" href="$name">Download $name</a></p>
<p>Version <b>$ver</b> · package <code>$pkg</code><br>SHA-256 <code>$sha</code><br>Signing certificate SHA-256 <code>$cert</code></p>
<ol><li>Tap the download, then open it. Allow "Install unknown apps" for the browser the first time.</li>
<li>Open the app, choose the QR code login and scan the QR shown on the laptop (<code>scripts/babybuddy/device-qr.sh</code>).</li>
<li>Check it shows <code>https://babybuddy.local.akunito.com/</code> before pressing login.</li></ol>
</body></html>
HTML
chmod 0644 "$w"/*
tar -C "$w" -cf - . | ssh -A -p 56777 akunito@100.64.0.6 'set -e; t=$(mktemp -d); tar -C "$t" -xf -; sudo install -m 0644 -o root -g root "$t"/*.apk "$t"/*.sha256 /var/www/babybuddy-android/; (cd /var/www/babybuddy-android && sha256sum -c --quiet "$(basename "$t"/*.apk).sha256"); sudo install -m 0644 -o root -g root "$t"/latest.json.new /var/www/babybuddy-android/latest.json.new; sudo mv -f /var/www/babybuddy-android/latest.json.new /var/www/babybuddy-android/latest.json; sudo install -m 0644 -o root -g root "$t"/index.html /var/www/babybuddy-android/; sudo find /var/www/babybuddy-android -mindepth 1 -maxdepth 1 -type f ! -name index.html ! -name latest.json ! -name "$(basename "$t"/*.apk)" ! -name "$(basename "$t"/*.apk).sha256" -delete; rm -rf "$t"; ls -l /var/www/babybuddy-android/'
echo "published $name versionCode $code ($sha)"
