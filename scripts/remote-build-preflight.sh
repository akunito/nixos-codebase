#!/bin/sh
# Print nix.conf lines that send this run's builds to the VPS builder (system/app/nix-remote-build.nix),
# for the caller to append to NIX_CONFIG — the same contract as warm-binary-caches.sh. Prints nothing
# when the machine has no builder configured. Exit 3 = builder configured but unreachable: the caller
# decides (interactive: ask; -s / waybar click: build locally and warn).
#   usage: remote-build-preflight.sh [sudo-command]   probe + print (sync-user.sh)
#          remote-build-preflight.sh --uri             print the probe store URI only (install.sh probes
#          remote-build-preflight.sh --config          with its own sudo_exec: a shell FUNCTION, which a
#                                                      child `sh` cannot run — X13 2026-11-04 "unreachable")
#          remote-build-preflight.sh --user-trusted    exit 0 if nix-daemon trusts the caller (install.sh: HM builds
#                                                      locally when not)
# Does nix-daemon trust the CALLING user (trusted-users; nixTrustAdminUsers)? An untrusted client's `builders` is dropped
# ("restricted setting") while its max-jobs = 0 is applied, so every build fails "local builds are disabled (max-jobs = 0)"
# (Nix 2.34.9 daemon.cc ClientSettings::apply; reproduced on X13 2026-12-02 through a --force-untrusted daemon).
# Fails closed (no answer = untrusted = local build).
user_trusted() { timeout 20 nix store info --json 2>/dev/null | grep -q '"trusted":true'; }
[ "${1:-}" = --user-trusted ] && { user_trusted; exit; }
line=$(grep -s '^ssh-ng://nix-ssh@vps-builder ' /etc/nix/machines) || exit 0
key=$(printf '%s\n' "$line" | awk '{print $3}')
# The store URI must carry the builder key: root's own ssh identities are not authorized there.
uri="ssh-ng://nix-ssh@vps-builder?ssh-key=$key"
config() { printf '%s\n' "builders = @/etc/nix/machines" "builders-use-substitutes = true" "max-jobs = 0" "cores = 4"; }
case "${1:-}" in
  --uri) echo "$uri"; exit 0 ;;
  --config) config; exit 0 ;;
esac
if ! user_trusted; then
  echo "remote build: nix-daemon does not trust $(id -un) (or did not answer) — building locally" >&2
  exit 0
fi
SUDO=${1:-sudo}
# AINF-717: hosts with agentSudoEnable probe through the NOPASSWD helper (0 reachable, 3 not); any other answer = no helper
# or no rule, and the probe below asks sudo as before.
H=/run/current-system/sw/bin/dotfiles-deploy-root
hrc=1
[ -x "$H" ] && { sudo -n "$H" probe-builder >/dev/null 2>&1; hrc=$?; }
if [ "$hrc" = 0 ] || { [ "$hrc" != 3 ] && $SUDO timeout 15 nix store info --store "$uri" >/dev/null 2>&1; }; then
  echo "remote build: VPS builder reachable — building there" >&2
  config
  exit 0
fi
echo "remote build: VPS builder NOT reachable" >&2
exit 3
