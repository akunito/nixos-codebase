# secnews-inventory — read-only "what actually runs here" for the security news pipeline (AINF-533)
#
# The pipeline runs on DESK/X13 from a systemd user timer, without Diego's ssh agent. It reaches the
# servers with its own key, forced to this command (restrict + from=). Commands (SSH_ORIGINAL_COMMAND):
#   inventory      JSON: host, running/booted kernel, store paths of /run/current-system, docker images
#                  (rootless + root via a no-argument sudo wrapper), non-loopback TCP listeners
#   claim <date>   atomic per-day run lock (mkdir) so DESK and X13 never both run: prints won|taken
#   done <date> <host> <status> <token-days>   run result, read by the VPS host-health metrics
#   state get | state put   shared pipeline state (≤ 4 MB JSON object) so DESK/X13 runs continue each other
# Locally (DESK/X13) the same binary is called directly. Nothing here changes system state except the
# claim directory. Plan: docs/akunito/plans/security-news-pipeline.md.
#
# Flags: secnewsInventoryEnable (install + sudo wrapper), secnewsInventoryKeys (authorized keys; put
# from="<tailnet IPs>" inside each entry), secnewsClaimEnable (the host that holds the run locks).

{ config, lib, pkgs, systemSettings, userSettings, ... }:

let
  enabled = systemSettings.secnewsInventoryEnable or false;
  keys = systemSettings.secnewsInventoryKeys or [ ];
  user = userSettings.username;
  stateDir = "/var/lib/secnews";

  # Runs as root through sudo: every binary by store path. sudo keeps the caller's PATH here (no
  # secure_path for this user), so a bare `docker` would let akunito run any program as root (Opus audit).
  rootImages = pkgs.writeShellScript "secnews-root-images" ''
    [ -S /run/docker.sock ] || exit 0
    exec ${config.virtualisation.docker.package}/bin/docker -H unix:///run/docker.sock --config /var/empty ps --format '{{.Image}}\t{{.Names}}'
  '';

  script = pkgs.writeShellApplication {
    name = "secnews-inventory";
    runtimeInputs = [ pkgs.coreutils pkgs.jq pkgs.iproute2 pkgs.nix pkgs.gnugrep pkgs.gnused pkgs.gawk pkgs.hostname ];
    text = ''
      cmd=''${SSH_ORIGINAL_COMMAND:-''${*:-inventory}}
      set -f # the command comes from the ssh client: no globbing
      # shellcheck disable=SC2086
      set -- $cmd
      case "''${1:-}" in
        inventory)
          running=$(uname -r)
          booted=$(readlink -f /run/booted-system/kernel | sed -nE 's#^/nix/store/[a-z0-9]{32}-linux-([0-9][^/]*)/.*#\1#p')
          current=$(readlink -f /run/current-system/kernel | sed -nE 's#^/nix/store/[a-z0-9]{32}-linux-([0-9][^/]*)/.*#\1#p')
          paths=$({ nix-store -qR /run/current-system 2>/dev/null || true; } | sed -E 's#^/nix/store/[a-z0-9]{32}-##' | sort -u)
          imgs=$(if command -v docker >/dev/null 2>&1; then
                   DOCKER_HOST=''${DOCKER_HOST:-unix:///run/user/$(id -u)/docker.sock} docker ps --format '{{.Image}}\t{{.Names}}' 2>/dev/null | sed 's/^/rootless\t/'
                 fi
                 sudo -n /run/current-system/sw/bin/secnews-root-images 2>/dev/null | sed 's/^/root\t/' || true)
          listen=$(ss -Hltn 2>/dev/null | awk '{print $4}' | { grep -vE '^(127\.|\[::1\]|\[::ffff:127\.)' || true; } | sort -u)
          jq -n --arg host "$(hostname)" --arg running "$running" --arg booted "$booted" --arg current "$current" \
                --arg paths "$paths" --arg imgs "$imgs" --arg listen "$listen" '{
            host: $host, kernel: {running: $running, booted: $booted, configured: $current},
            store: ($paths | split("\n") | map(select(. != ""))),
            images: ($imgs | split("\n") | map(select(. != "") | split("\t") | {daemon: .[0], image: .[1], name: .[2]})),
            listen: ($listen | split("\n") | map(select(. != "")))
          }' ;;
        claim)
          d=''${2:-}
          [[ "$d" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { echo "usage: claim YYYY-MM-DD"; exit 2; }
          [ -d ${stateDir}/runs ] || { echo "no claim store on this host"; exit 3; }
          if mkdir "${stateDir}/runs/$d" 2>/dev/null; then echo won; else echo taken; fi ;;
        done)
          # Run result for the VPS health metrics (AINF-533): done <day> <host> <status> <token-days-left>
          d=''${2:-}; h=''${3:-}; st=''${4:-}; td=''${5:-}
          [[ "$d" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ && "$h" =~ ^[a-z0-9-]{1,32}$ && "$st" =~ ^[a-z-]{1,24}$ && "$td" =~ ^-?[0-9]{1,4}$ ]] \
            || { echo "usage: done YYYY-MM-DD host status token-days"; exit 2; }
          [ -d "${stateDir}/runs/$d" ] || { echo "no claim for $d"; exit 3; }
          printf '%s %s %s\n' "$st" "$td" "$(date +%s)" > "${stateDir}/runs/$d/done.$h"; echo ok ;;
        state)
          # Shared pipeline state (seen CVEs, planned tickets) so DESK and X13 never repeat each other's alerts.
          [ -d ${stateDir}/runs ] || { echo "no state store on this host"; exit 3; }
          case "''${2:-}" in
            get) cat ${stateDir}/runs/state.json 2>/dev/null || echo '{}' ;;
            put)
              t=$(mktemp ${stateDir}/runs/.state.XXXXXX)
              trap 'rm -f "$t"' EXIT  # a cut connection or full disk must not leave 4 MB leftovers
              head -c 4194304 > "$t"
              if jq -e 'type == "object"' "$t" >/dev/null 2>&1; then mv -f "$t" ${stateDir}/runs/state.json; echo ok
              else rm -f "$t"; echo "rejected: not a JSON object"; exit 4; fi ;;
            *) echo "usage: state get|put"; exit 2 ;;
          esac ;;
        *) echo "usage: secnews-inventory inventory | claim YYYY-MM-DD | done YYYY-MM-DD host status token-days | state get|put"; exit 2 ;;
      esac
    '';
  };
in
lib.mkIf enabled {
  environment.systemPackages = [ script (pkgs.runCommand "secnews-root-images" { } "mkdir -p $out/bin; ln -s ${rootImages} $out/bin/secnews-root-images") ];

  # Read-only listing of the root daemon's containers. `""` = no arguments accepted (a bare command
  # in sudoers allows any).
  security.sudo.extraRules = [{
    users = [ user ];
    commands = [{ command = "/run/current-system/sw/bin/secnews-root-images \"\""; options = [ "NOPASSWD" ]; }];
  }];

  # Each entry is `from="<ip>" ssh-ed25519 …`; the options are joined with commas (a space would end the
  # option list and sshd would reject the line).
  assertions = map (k: {
    assertion = lib.hasPrefix "from=" k;
    message = "secnewsInventoryKeys entries must start with from=\"<tailnet IP>\": ${k}";
  }) keys;
  users.users.${user}.openssh.authorizedKeys.keys =
    map (k: "restrict,command=\"${script}/bin/secnews-inventory\",${k}") keys;

  systemd.tmpfiles.rules = lib.optionals (systemSettings.secnewsClaimEnable or false) [
    "d ${stateDir} 0755 root root -"
    "d ${stateDir}/runs 0700 ${user} users 90d"
  ];
}
