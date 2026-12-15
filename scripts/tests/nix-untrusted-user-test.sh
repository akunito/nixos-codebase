#!/usr/bin/env bash
# Every way our machines use Nix, run as an UNTRUSTED nix-daemon client (nixTrustAdminUsers = false, lib/defaults.nix).
# Run as the normal user (aga/akunito), never root. PASS/FAIL/SKIP per check with the reason; exit 1 on any FAIL.
#
#   bash scripts/tests/nix-untrusted-user-test.sh               after the change is deployed (the daemon must NOT trust you)
#   bash scripts/tests/nix-untrusted-user-test.sh --pre-check   before it: the same checks through a private
#        `nix daemon --force-untrusted` proxy (socket in $XDG_RUNTIME_DIR, forwards to the real daemon as you)
#   --quick           skip the Home Manager build (minutes of eval/build)
#   --with-sync-user  also run ./sync-user.sh (switches your HM generation for real)
#   --dotfiles DIR    checkout to test (default ~/.dotfiles); profile from DIR/.active-profile
#
# Why a proxy for --pre-check: trust comes from SO_PEERCRED uid/gid vs the daemon's trusted-users; NIX_CONFIG cannot
# lower it. The proxy applies the same ClientSettings::apply filter (Nix 2.34.9 libstore/daemon.cc) and forwards checkSigs,
# so warnings, refused settings, max-jobs and unsigned imports behave as on a deployed machine. Differences (measured on
# X13 2026-12-02): the proxy does not forward an ACCEPTED `substituters` subset (assignment does not mark it overridden),
# so the real daemon then uses its full list — substitution checks prove "accepted + works", not "came from that cache".
set -u
DOT=$HOME/.dotfiles PRE=0 QUICK=0 SYNC=0
while [ $# -gt 0 ]; do
  case "$1" in
    --pre-check) PRE=1 ;; --quick) QUICK=1 ;; --with-sync-user) SYNC=1 ;;
    --dotfiles) DOT=$2; shift ;;
    *) sed -n 2,11p "$0"; exit 2 ;;
  esac; shift
done
[ "$(id -u)" != 0 ] || { echo "run as the normal user, not root"; exit 2; }
PROFILE=$(cat "$DOT/.active-profile" 2>/dev/null || true)
SYS=$(nix eval --impure --raw --expr builtins.currentSystem 2>/dev/null || echo x86_64-linux)
T=$(mktemp -d "${TMPDIR:-/tmp}/nix-untrusted-test.XXXXXX")
PX="" PXPID=""
cleanup() {
  [ -n "$PXPID" ] && kill "$PXPID" 2>/dev/null
  [ -n "$PX" ] && [ -d "$PX" ] && rm -rf -- "$PX"
  [ -n "$T" ] && [ -d "$T" ] && rm -rf -- "$T"
}
trap cleanup EXIT
pass=0 fail=0 skip=0
PASS() { pass=$((pass + 1)); printf 'PASS %-4s %s\n' "$1" "$2"; }
FAIL() { fail=$((fail + 1)); printf 'FAIL %-4s %s\n' "$1" "$2"; }
SKIP() { skip=$((skip + 1)); printf 'SKIP %-4s %s\n' "$1" "$2"; }
has() { grep -qF -- "$1" "$T/out"; }
last() { grep -v '^\s*$' "$T/out" | tail -n 2 | tr '\n' ' ' | cut -c1-220; }
# A unique, input-addressed, dependency-free derivation (builder = the sandbox /bin/sh): records whether it ran sandboxed.
probe() { echo "derivation { name = \"untrusted-probe-$1-$(date +%s%N)\"; system = \"$SYS\"; builder = \"/bin/sh\";
  args = [ \"-c\" \"if [ -d /home ]; then echo nosandbox; else echo sandbox; fi > \$out\" ]; }"; }

# ---- trust state ----------------------------------------------------------------------------------------------------
REAL=$(env -u NIX_REMOTE nix store info --json 2>/dev/null)
case "$REAL" in *'"trusted":true'*) REAL_T=1 ;; *'"trusted":false'*) REAL_T=0 ;; *) REAL_T=? ;; esac
if [ "$PRE" = 1 ]; then
  PX=$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/nixut.XXXXXX")
  env -u NIX_CONFIG -u NIX_REMOTE NIX_USER_CONF_FILES=/dev/null NIX_DAEMON_SOCKET_PATH="$PX/s" \
    nix --extra-experimental-features 'nix-command daemon-trust-override' daemon --force-untrusted \
    --store unix:///nix/var/nix/daemon-socket/socket >"$PX/daemon.log" 2>&1 &
  PXPID=$!
  for _ in $(seq 50); do [ -S "$PX/s" ] && break; sleep 0.1; done
  [ -S "$PX/s" ] || { echo "proxy daemon did not start:"; cat "$PX/daemon.log"; exit 1; }
  export NIX_REMOTE="unix://$PX/s"
  echo "MODE pre-check (proxy, --force-untrusted); real daemon trusts $(id -un): $REAL_T; profile ${PROFILE:-?}"
else
  echo "MODE deployed; profile ${PROFILE:-?}"
fi
NOW=$(nix store info --json 2>/dev/null)
case "$NOW" in *'"trusted":false'*) PASS U00 "nix-daemon reports this client untrusted" ;;
  *) FAIL U00 "nix-daemon still TRUSTS $(id -un) (${NOW:-no answer}): change not deployed, or run --pre-check" ;; esac

# ---- expected refusals ----------------------------------------------------------------------------------------------
nix build --no-link --print-out-paths --impure --option sandbox false --expr "$(probe sbx)" >"$T/p" 2>"$T/out"
if has "ignoring the client-specified setting 'sandbox'" && [ "$(cat "$(tail -n1 "$T/p")" 2>/dev/null)" = sandbox ]; then
  PASS U01 "--option sandbox false refused; the build still ran sandboxed"
else FAIL U01 "sandbox not refused or build unsandboxed: $(cat "$(tail -n1 "$T/p")" 2>/dev/null) $(last)"; fi

nix store info --option post-build-hook /run/current-system/sw/bin/true >/dev/null 2>"$T/out"
has "ignoring the client-specified setting 'post-build-hook'" && PASS U02 "--option post-build-hook refused" \
  || FAIL U02 "post-build-hook not refused: $(last)"

nix store info --option extra-substituters http://127.0.0.1:9 >/dev/null 2>"$T/out"
has "ignoring untrusted substituter 'http://127.0.0.1:9'" && PASS U03 "substituter outside the daemon's list refused" \
  || FAIL U03 "untrusted substituter accepted: $(last)"

P=$(nix build --no-link --print-out-paths --impure --expr "$(probe imp)" 2>/dev/null | tail -n1)
if [ -n "$P" ] && nix copy --to "file://$T/bc" "$P" 2>"$T/out" && nix store delete "$P" >/dev/null 2>>"$T/out"; then
  PASS U17 "nix copy --to file:// as the user (rea vendor cache shape) + nix store delete of a dead path"
  if nix copy --from "file://$T/bc" --no-check-sigs "$P" 2>"$T/out"; then FAIL U04 "unsigned import ACCEPTED ($P)"
  elif has "lacks a signature by a trusted key"; then PASS U04 "unsigned import (--no-check-sigs) refused: lacks a signature"
  else FAIL U04 "import failed for another reason: $(last)"; fi
else FAIL U17 "could not build/export/delete the probe path: $(last)"; SKIP U04 "needs U17"; fi

nix build --no-link --repair --impure --expr "$(probe rep)" >/dev/null 2>"$T/out"
{ has "not privileged to repair" || has "repairing is not allowed"; } && PASS U05 "--repair refused (sudo nix-store --verify --repair keeps working: root)" \
  || FAIL U05 "--repair not refused: $(last)"

# ---- settings our scripts send as the user --------------------------------------------------------------------------
if ! nix store info --option connect-timeout 30 >/dev/null 2>"$T/out"; then FAIL U06 "nix store info failed: $(last)"
elif has "connect-timeout"; then FAIL U06 "connect-timeout refused: $(last)"
else PASS U06 "connect-timeout accepted (warm-binary-caches.sh)"; fi

SUBS=$(grep -E '^(extra-)?substituters[[:space:]]*=' /etc/nix/nix.conf | sed 's/^[^=]*=//' | tr ' ' '\n' | grep -v '^$')
ALLSUBS=$(echo "$SUBS" | tr '\n' ' ')
if ! NIX_CONFIG="substituters = $ALLSUBS
connect-timeout = 30" nix store info >/dev/null 2>"$T/out"; then FAIL U07 "nix store info failed: $(last)"
elif has "untrusted substituter"; then FAIL U07 "the daemon's own list refused as NIX_CONFIG substituters: $(last)"
else PASS U07 "NIX_CONFIG 'substituters = <daemon list or subset>' accepted (warm-binary-caches.sh contract)"; fi

# ---- remote builder (nixRemoteBuildEnable: DESK, X13) ---------------------------------------------------------------
RB=$DOT/scripts/remote-build-preflight.sh
if grep -qs '^ssh-ng://nix-ssh@vps-builder ' /etc/nix/machines; then
  NIX_CONFIG="$(sh "$RB" --config)" nix build --no-link --impure --expr "$(probe rb)" >/dev/null 2>"$T/out"
  if has "local builds are disabled" || has "max-jobs = 0"; then
    PASS U08 "KNOWN: a user-run build with the remote-builder NIX_CONFIG fails (builders refused, max-jobs 0 kept) — guarded below"
  else FAIL U08 "remote-builder config did not fail as expected (untrusted?): $(last)"; fi
  if sh "$RB" --user-trusted; then FAIL U09 "preflight --user-trusted says trusted"
  else out=$(sh "$RB" true 2>"$T/out"); [ -z "$out" ] && has "does not trust" \
    && PASS U09 "remote-build-preflight.sh hands no builder config to an untrusted caller (sync-user/install HM build locally)" \
    || FAIL U09 "preflight still prints builder config: $out $(last)"; fi
else SKIP U08 "no VPS builder in /etc/nix/machines (nixRemoteBuildEnable off)"; SKIP U09 "same"; fi

# ---- a small flake: build / shell / run / develop / out-link --------------------------------------------------------
NP=$(python3 -I - "$DOT/flake.lock" <<'EOF' 2>/dev/null
import json, sys, urllib.parse
d = json.load(open(sys.argv[1])); n = d["nodes"][d["root"]]["inputs"]["nixpkgs"]
n = n if isinstance(n, str) else n[-1]; l = d["nodes"][n]["locked"]
q = "narHash=" + urllib.parse.quote(l["narHash"], safe="")
if l["type"] == "tarball": print(l["url"] + ("&" if "?" in l["url"] else "?") + q)
elif l["type"] == "github": print(f'github:{l["owner"]}/{l["repo"]}/{l["rev"]}?{q}')
EOF
)
mkflake() { # $1 dir, $2 extra flake attrs; git repo so the ref is git+file:// (never path:)
  mkdir -p "$1" && cat > "$1/flake.nix" <<EOF
{
  inputs.nixpkgs.url = "$NP";
  $2
  outputs = { nixpkgs, ... }: let pkgs = nixpkgs.legacyPackages.$SYS; in {
    packages.$SYS.default = pkgs.runCommand "untrusted-flake-$(date +%s%N)" { } "echo ok > \$out";
    packages.$SYS.hello = pkgs.hello;
    devShells.$SYS.default = pkgs.mkShell { packages = [ pkgs.hello ]; };
  };
}
EOF
  git -C "$1" init -q && git -C "$1" add flake.nix
}
F="--no-write-lock-file"
if [ -z "$NP" ]; then FAIL U10 "could not read nixpkgs from $DOT/flake.lock (pass --dotfiles <readable checkout>): flake checks not run"
else
  mkflake "$T/f" ""; R="git+file://$T/f"
  o=$(nix build $F --no-link --print-out-paths "$R" 2>"$T/out" | tail -n1)
  [ "$(cat "$o" 2>/dev/null)" = ok ] && PASS U10 "nix build of a flake (local build)" || FAIL U10 "nix build: $(last)"
  nix shell $F "$R#hello" -c hello >"$T/o2" 2>"$T/out" && grep -q Hello "$T/o2" && PASS U11 "nix shell" || FAIL U11 "nix shell: $(last)"
  nix run $F "$R#hello" >"$T/o2" 2>"$T/out" && grep -q Hello "$T/o2" && PASS U12 "nix run" || FAIL U12 "nix run: $(last)"
  nix develop $F "$R" -c hello >"$T/o2" 2>"$T/out" && grep -q Hello "$T/o2" && PASS U13 "nix develop" || FAIL U13 "nix develop: $(last)"
  nix build $F --out-link "$T/root" "$R#hello" 2>"$T/out" && [ -L "$T/root" ] && nix-store -r "$(readlink "$T/root")" --add-root "$T/root2" >/dev/null 2>>"$T/out" \
    && PASS U14 "--out-link / nix-store --add-root GC roots (wine-pins, rea)" || FAIL U14 "gc root: $(last)"
  hp=$(nix build $F --no-link --print-out-paths "$R#hello" 2>/dev/null | tail -n1)
  if nix profile add --profile "$T/prof" "$R#hello" >/dev/null 2>"$T/out" && [ -x "$T/prof/bin/hello" ] \
     && nix-env -p "$T/prof2" --set "$hp" >/dev/null 2>>"$T/out" && [ -x "$T/prof2/bin/hello" ]; then
    PASS U20 "nix profile add + nix-env --set into a profile (Home Manager activation shape)"
  else FAIL U20 "profile install/set: $(last)"; fi
  # nixConfig: without --accept-flake-config the client ignores it (same as trusted); with it, the daemon must drop
  # the extra substituter + key and the build still succeed.
  mkflake "$T/nc" 'nixConfig = { extra-substituters = [ "http://127.0.0.1:9" ]; extra-trusted-public-keys = [ "untrusted-test-1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" ]; };'
  if nix build $F --no-link "git+file://$T/nc" 2>"$T/out" && has "ignoring untrusted flake configuration setting"; then
    PASS U15 "flake nixConfig without --accept-flake-config: ignored with a warning, build works"
  else FAIL U15 "nixConfig flake: $(last)"; fi
  if nix build $F --no-link --accept-flake-config "git+file://$T/nc" 2>"$T/out" && has "ignoring untrusted substituter 'http://127.0.0.1:9'"; then
    PASS U16 "flake nixConfig WITH --accept-flake-config: daemon drops its substituter/key, build works"
  else FAIL U16 "nixConfig accepted flake: $(last)"; fi
fi

# ---- substitution from every configured cache -----------------------------------------------------------------------
# Sample = a path the cache has, missing locally, all of its references already local (one small download).
# Candidates: dead store paths (deleted first, GC would drop them anyway) and a few small nixpkgs packages.
DEAD=$(timeout 180 nix-store --gc --print-dead 2>/dev/null | grep -v '\.drv$' | shuf -n 300 2>/dev/null)
CAND=$( [ -n "$NP" ] && nix eval --json "$NP#legacyPackages.$SYS" --apply 'p: map (n: p.${n}.outPath) [ "figlet" "cowsay" "sl" "toilet" "lolcat" "fortune" "cmatrix" "boxes" "pv" "units" "tree" "ncdu" "jo" "rlwrap" "lzip" "dos2unix" ]' 2>/dev/null | tr -d '[]"' | tr ',' '\n')
i=0
for C in $SUBS; do
  i=$((i + 1)); id="S$i"
  if ! timeout 20 nix store info --store "$C" >/dev/null 2>&1; then SKIP "$id" "$C unreachable now (asleep/offline)"; continue; fi
  pick=""
  # One batched narinfo query per cache; candidates the cache has, with their references.
  for line in $(timeout 120 nix path-info --store "$C" --json --json-format 1 $DEAD $CAND 2>/dev/null | python3 -I -c '
import json, sys
for p, i in (json.load(sys.stdin) or {}).items():
    if i: print(p + "," + ",".join(r if r.startswith("/") else "/nix/store/" + r for r in i.get("references") or [] if r != p.rsplit("/", 1)[-1] and r != p))
' 2>/dev/null | head -n 40); do
    p=${line%%,*} refs=$(echo "${line#*,}" | tr ',' ' ')
    # shellcheck disable=SC2086
    [ -z "$refs" ] || [ -z "$(nix-store --check-validity --print-invalid $refs 2>/dev/null)" ] || continue
    if nix path-info "$p" >/dev/null 2>&1; then nix store delete "$p" >/dev/null 2>&1 || continue; fi
    pick=$p; break
  done
  if [ -z "$pick" ]; then
    nix store info --option substituters "$C" >/dev/null 2>"$T/out"
    has "untrusted substituter" && FAIL "$id" "$C refused by the daemon" \
      || SKIP "$id" "$C accepted by the daemon and reachable, but no sample path to fetch (not proven end to end)"
    continue
  fi
  if nix-store -r "$pick" --option substituters "$C" >/dev/null 2>"$T/out" && nix path-info "$pick" >/dev/null 2>&1; then
    has "untrusted substituter" && FAIL "$id" "$C: $(last)" || PASS "$id" "substituted $(basename "$pick") from $C"
  else FAIL "$id" "$C: could not substitute $(basename "$pick"): $(last)"; fi
done

# ---- Home Manager / sync-user ---------------------------------------------------------------------------------------
if [ "$QUICK" = 1 ] || [ -z "$PROFILE" ]; then SKIP U18 "Home Manager build (--quick or no .active-profile)"
elif nix build --no-link --no-write-lock-file --impure "git+file://$DOT#homeConfigurations.\"$PROFILE\".activationPackage" >/dev/null 2>"$T/out"; then
  PASS U18 "Home Manager activationPackage of $PROFILE builds"
else FAIL U18 "HM build of $PROFILE: $(last)"; fi
if [ "$SYNC" = 1 ]; then
  (cd "$DOT" && ./sync-user.sh) >"$T/out" 2>&1 && PASS U19 "sync-user.sh switched Home Manager" || FAIL U19 "sync-user.sh: $(last)"
else SKIP U19 "sync-user.sh (pass --with-sync-user; it switches HM for real)"; fi

echo "== $pass PASS, $fail FAIL, $skip SKIP"
[ "$fail" = 0 ]
