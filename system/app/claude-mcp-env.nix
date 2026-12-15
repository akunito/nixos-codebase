# /etc/secrets/claude-mcp.env: the Claude Code MCP credentials outside the world-readable store (AINF-504).
# Rendered by install.sh / autoSystemDeploy through homelab.secretFiles; the HM side
# (claude-code.nix, flag claudeMcpEnvFromSecrets) symlinks it as ~/.claude/mcp-env, which
# `claude-mcp` (mcp-launcher.nix) reads; shells no longer source it (2026-11-13). Also read by
# scripts/secnews/secnews.py and the archived claude-matrix-bot unit (EnvironmentFile).
# Values stay unquoted and must avoid $, ~, quotes, spaces and backslashes (they used to be
# parsed by sh `.` and environment.d too) — enforced by the assertion, which fails the build
# (old generation kept) instead of aborting the render.
{ lib, systemSettings, userSettings, ... }:
let
  vars = import ../../user/app/claude-code/mcp-env-vars.nix systemSettings;
  bad = lib.filter (k: builtins.match "[A-Za-z0-9._:/@%+=,-]*" vars.${k} == null) (lib.attrNames vars);
in
lib.mkIf (vars != { }) {
  assertions = [{
    assertion = bad == [ ];
    message = "claude-mcp.env: values with characters outside [A-Za-z0-9._:/@%+=,-] would parse differently in sh / EnvironmentFile / environment.d: ${lib.concatStringsSep ", " bad}";
  }];
  homelab.secretFiles."claude-mcp.env" = {
    text = lib.concatStrings (lib.mapAttrsToList (k: v: "${k}=${v}\n") vars);
    user = userSettings.username;
    mode = "0400";
  };
}
