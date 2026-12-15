# Nix access-tokens without leaking the PAT into the world-readable Nix store.
#
# WHY THIS EXISTS
# ---------------
# The obvious way to set a GitHub PAT for flake-input fetches is:
#
#   nix.extraOptions = "access-tokens = github.com=${systemSettings.githubAccessToken}";
#
# but `nix.extraOptions` is rendered into /etc/nix/nix.conf, which is a
# /nix/store file with mode 0444. The store is world-readable, so that puts the
# PAT in plain sight of every local user and every process on the machine.
#
# Instead we never interpolate the token value into anything Nix builds. The
# activation script below reads it at RUNTIME out of the (git-crypt'd)
# secrets/domains.nix that already lives on disk, and writes it to per-user
# nix.conf files with mode 0600:
#
#   /root/.config/nix/nix.conf          -> used by `sudo nixos-rebuild` / install.sh
#   /home/<user>/.config/nix/nix.conf   -> used by the user's own `nix` commands
#
# Nix merges ~/.config/nix/nix.conf over /etc/nix/nix.conf, so behaviour is
# unchanged — only the storage location and permissions differ.
#
# The token only lifts GitHub's anonymous rate limit; anonymous fetches still
# work. If the secrets file is missing or locked (e.g. a partner's laptop with
# git-crypt locked) the script is a no-op and the machine simply fetches
# anonymously.
#
# Gating on `githubAccessToken != ""` is safe: mkIf only tests the value, it
# never emits it into a store path.
{
  config,
  lib,
  pkgs,
  systemSettings,
  userSettings,
  ...
}:

let
  enabled = (systemSettings.githubAccessToken or "") != "";

  username = userSettings.username;
  dotfilesDir = userSettings.dotfilesDir;
  secretsFile = "${dotfilesDir}/secrets/domains.nix";

  nixBin = "${config.nix.package}/bin/nix";
  home = "/home/${username}";
  # The secrets file and the home are the user's: what is in them is only evaluated, read and written as them (AINF-675).
  # No PAM (at boot this runs before any service) and nothing of root's environment.
  asUser = "${pkgs.util-linux}/bin/setpriv --reuid=${username} --regid=users --init-groups ${pkgs.coreutils}/bin/env -i HOME=${home} PATH=${pkgs.coreutils}/bin";

  # Written 0600, and kept minimal on purpose: this file exists only to carry the secret, everything else stays in
  # /etc/nix/nix.conf. In a subshell: the umask must not reach the rest of the activation.
  write = pkgs.writeScript "write-nix-access-token" ''
    #!${pkgs.runtimeShell}
    umask 077
    mkdir -p "$HOME/.config/nix" && chmod 0700 "$HOME/.config/nix" && cd "$HOME/.config/nix" && rm -f nix.conf.tmp && cat > nix.conf.tmp && mv -f nix.conf.tmp nix.conf
  '';
  # make sure we don't leave a stale one behind
  remove = pkgs.writeScript "remove-nix-access-token" ''
    #!${pkgs.runtimeShell}
    rm -f "$HOME/.config/nix/nix.conf"
  '';
  asRoot = "${pkgs.coreutils}/bin/env -i HOME=/root PATH=${pkgs.coreutils}/bin";
in
{
  system.activationScripts.nixAccessToken = lib.mkIf enabled {
    deps = [ "users" ];
    text = ''
      # Read the PAT at runtime so it never lands in a store path. No store: there is no daemon yet at boot, and the user
      # cannot open the store without one.
      token="$(${asUser} timeout 20 ${nixBin} --extra-experimental-features nix-command eval --store dummy:// --impure --raw \
        --expr '(import ${secretsFile}).githubAccessToken or ""' 2>/dev/null || true)"
      # It goes into root's nix.conf: one word, or a line of it would be a setting.
      case "$token" in *[!A-Za-z0-9_]*) token="" ;; esac

      # No token available (locked repo / rotated to empty): neither file.
      for as in "${asRoot}" "${asUser}"; do
        if [ -n "$token" ]; then
          printf 'access-tokens = github.com=%s\n' "$token" | $as ${write} || true
        else
          $as ${remove} || true
        fi
      done
      unset token as
    '';
  };
}
