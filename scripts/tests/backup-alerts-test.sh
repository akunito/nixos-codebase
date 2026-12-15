#!/usr/bin/env bash
# promtool tests of the backup alerts (AINF-631/629): builds VPS_PROD's Prometheus rule file from the
# flake, runs `promtool check rules` on it, then `promtool test rules` with backup-alerts-test.yml
# (synthetic series: machine + NAS overlap, gated laptops, NAS asleep, never-succeeded, prune failure).
# Not covered: Alertmanager routing of the alerts, real scrape intervals and staleness.
# Usage: scripts/tests/backup-alerts-test.sh   (exit 0 = all pass)
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
# git+file, never path: — a path: flake copies the WHOLE checkout into the world-readable store, .git (with
# .git/git-crypt/keys/default) and every untracked file included. git+file copies the tracked files only.
cfg="(builtins.getFlake \"git+file://$here\").nixosConfigurations.VPS_PROD"
rules=$(nix build --no-link --print-out-paths --impure --expr "builtins.head $cfg.config.services.prometheus.ruleFiles") || exit 2
promtool=$(nix build --no-link --print-out-paths --impure --expr "$cfg.pkgs.prometheus.cli")/bin/promtool
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
cp "$rules" "$T/rules.json"
cp "$here/scripts/tests/backup-alerts-test.yml" "$T/"
"$promtool" check rules "$T/rules.json" || exit 1
cd "$T" && "$promtool" test rules backup-alerts-test.yml
