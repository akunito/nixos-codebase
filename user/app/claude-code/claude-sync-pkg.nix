# claude-sync package builder — shared by claude-code.nix (hooks need the
# store path) and claude-sync.nix (packages, wrapper, timer).
#
# Returns { enable, package, wrapper, machine, claudeCode }.
{ pkgs, pkgs-unstable, lib, systemSettings, userSettings }:

let
  enable = systemSettings.claudeSyncEnable or false;
  isDesktop = (systemSettings.developmentToolsEnable or false)
    && (systemSettings.gpuType or "none") != "none";
  machine = systemSettings.envProfile or systemSettings.hostname;
  hubUser = systemSettings.claudeSyncHubUser or "akunito";
  hubHost = systemSettings.claudeSyncHubHost or "100.64.0.6";
  hubPort = toString (systemSettings.claudeSyncHubPort or 56777);
  hubDir = systemSettings.claudeSyncHubDir or "claude-sync";
  retentionDays = toString (systemSettings.claudeSyncRetentionDays or 90);
  # AINF-447 (2026-10-22): nixpkgs wraps claude with `--prefix LD_LIBRARY_PATH <unstable
  # alsa-lib>` for its own audio (bun-ant-audio-out: the spoken notifications Diego uses
  # while gaming). Every child (Bash tool, hooks, MCP) inherits it and stable binaries that
  # load libasound died (ffmpeg-full: `GLIBC_2.43 not found`). Fix: same prefix, STABLE
  # alsa-lib — an older libasound loads fine inside the newer-glibc claude process, and
  # stable children get their own glibc's alsa. Dropping the prefix (first attempt) killed
  # the spoken notifications; RPATH via autoPatchelf breaks the bun single-file binary.
  claudeCode =
    let
      cc = pkgs-unstable.claude-code;
      unstableAlsa = "${pkgs-unstable.alsa-lib}/lib";
      stableAlsa = "${pkgs.alsa-lib}/lib";
    in
    if !pkgs.stdenv.hostPlatform.isLinux || unstableAlsa == stableAlsa then cc
    else cc.overrideAttrs (old: {
      installPhase =
        let new = builtins.replaceStrings [ unstableAlsa ] [ stableAlsa ] old.installPhase; in
        if new != old.installPhase then new
        else throw "claude-code: the nixpkgs wrapper no longer prefixes LD_LIBRARY_PATH with alsa-lib; re-check AINF-447 in claude-sync-pkg.nix";
    });
  realClaude = "${claudeCode}/bin/claude";

  package = pkgs.writeShellApplication {
    name = "claude-sync";
    runtimeInputs = with pkgs; [
      coreutils gnused gnugrep findutils gawk
      git openssh rsync jq util-linux # flock, setsid
    ] ++ lib.optional isDesktop pkgs.libnotify
      ++ lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.systemd; # systemctl --user is-system-running (shutdown fast path)
    # the script handles its own error paths; -e would abort hooks mid-way
    bashOptions = [ "nounset" "pipefail" ];
    text = ''
      # ---- configuration (claude-sync-pkg.nix) ----
      HUB_USER="${hubUser}"
      HUB_HOST="${hubHost}"
      HUB_PORT="${hubPort}"
      HUB_DIR="${hubDir}"
      MACHINE="${machine}"
      REAL_CLAUDE="${realClaude}"
      RETENTION_DAYS="${retentionDays}"
      export HUB_USER HUB_HOST HUB_PORT HUB_DIR MACHINE REAL_CLAUDE RETENTION_DAYS
      # ---- script ----
    '' + builtins.readFile ./claude-sync.sh;
  };

  # `claude` → pull first, fork foreign sessions, exec the real binary.
  # hiPrio wins the bin/claude collision against pkgs-unstable.claude-code.
  wrapper = lib.hiPrio (pkgs.writeShellScriptBin "claude" ''
    exec ${package}/bin/claude-sync wrap "$@"
  '');
in
{
  inherit enable package wrapper machine claudeCode;
}
