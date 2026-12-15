# headscale-node-admin — the bot's narrow handle on tailnet nodes (AINF-496, 2026-11-04)
#
# Diego's rule: his and family devices NEVER expire and are never removed automatically
# (some connect once a month; re-registering by hand is unacceptable). Only guests expire:
# nodes tagged `tag:mc-guest` (Minecraft invites) get a 30-day expiry stamp and are deleted
# 14 days after it passes (daily guest-sweep). A lost/stolen device is expired on demand
# from Telegram (/lost in infra-bot), with Undo (= --disable) and a separately confirmed Delete.
#
# infra-bot runs as the primary user; one NOPASSWD rule for this wrapper only — never
# general headscale access. Headscale 0.29.7 JSON omits empty fields (online, expiry, tags).
# `nodes expire --disable` makes an expired node usable again without a re-login.
#
# Flag: headscaleNodeAdminEnable (VPS_PROD).

{ config, lib, pkgs, systemSettings, userSettings, ... }:

let
  enabled = systemSettings.headscaleNodeAdminEnable or false;
  protected = systemSettings.headscaleNodeAdminProtected or [ "vps-prod" ];
  guestTag = systemSettings.headscaleGuestTag or "tag:mc-guest";
  guestDays = toString (systemSettings.headscaleGuestExpiryDays or 30);
  guestDeleteDays = toString (systemSettings.headscaleGuestDeleteAfterDays or 14);

  script = pkgs.writeShellApplication {
    name = "headscale-node-admin";
    runtimeInputs = [ pkgs.jq pkgs.coreutils config.services.headscale.package ];
    text = ''
      PROTECTED="${lib.concatStringsSep " " protected}"
      GUEST_TAG="${guestTag}"
      GUEST_DAYS=${guestDays}
      GUEST_DELETE_DAYS=${guestDeleteDays}
      [ "$(id -u)" = 0 ] || { echo "headscale-node-admin: must run as root (sudo -n headscale-node-admin ...)"; exit 2; }
      usage() { echo "usage: headscale-node-admin list | expire|restore|delete <id> | guest-sweep [--dry-run]"; exit 2; }

      nodes() { headscale nodes list -o json; }
      # Only public facts: no keys, no addresses beyond what the bot shows.
      list() {
        nodes | jq -c '[.[] | {id: (.id|tonumber), name: (.given_name // .name), user: .user.name,
          online: (.online // false), last_seen: (.last_seen.seconds // null),
          expiry: (.expiry.seconds // null), created: (.created_at.seconds // null),
          tags: ((.tags // []) + (.forced_tags // []) + (.valid_tags // []) | unique)}]'
      }

      cmd=''${1:-}
      case "$cmd" in
        list) list ;;
        expire|restore|delete)
          id=''${2:-}
          [[ "$id" =~ ^[0-9]+$ ]] || usage
          name=$(list | jq -r --argjson i "$id" '.[] | select(.id == $i) | .name')
          [ -n "$name" ] || { echo "no node with id $id"; exit 3; }
          for p in $PROTECTED; do
            [ "$name" = "$p" ] && { echo "refused: $name is protected (expiring it cuts the bot off)"; exit 4; }
          done
          case "$cmd" in
            expire) headscale nodes expire -i "$id" ;;
            restore) headscale nodes expire -i "$id" --disable ;;
            delete) headscale nodes delete -i "$id" --force ;;
          esac >/dev/null
          echo "$cmd $id ($name): ok" ;;
        guest-sweep)
          dry=''${2:-}
          now=$(date +%s)
          list | jq -c --arg t "$GUEST_TAG" '.[] | select(.tags | index($t))' | while read -r n; do
            id=$(jq -r .id <<<"$n"); name=$(jq -r .name <<<"$n")
            exp=$(jq -r '.expiry // empty' <<<"$n"); created=$(jq -r '.created // 0' <<<"$n")
            if [ -z "$exp" ]; then
              until=$(date -u -d "@$((created + GUEST_DAYS * 86400))" +%Y-%m-%dT%H:%M:%SZ)
              echo "guest $name ($id): expiry -> $until"
              [ "$dry" = --dry-run ] || headscale nodes expire -i "$id" -e "$until" >/dev/null
            elif [ "$exp" -gt 0 ] && [ $((now - exp)) -gt $((GUEST_DELETE_DAYS * 86400)) ]; then
              echo "guest $name ($id): expired > ''${GUEST_DELETE_DAYS}d ago -> delete"
              [ "$dry" = --dry-run ] || headscale nodes delete -i "$id" --force >/dev/null
            fi
          done ;;
        *) usage ;;
      esac
    '';
  };
in
lib.mkIf enabled {
  environment.systemPackages = [ script ];

  # Stable /run/current-system path (what `sudo headscale-node-admin` resolves to).
  security.sudo.extraRules = [{
    users = [ userSettings.username ];
    commands = map (c: { command = "/run/current-system/sw/bin/headscale-node-admin ${c}"; options = [ "NOPASSWD" ]; })
      [ "list" "expire *" "restore *" "delete *" ];
  }];

  systemd.services.headscale-guest-sweep = {
    description = "Expire tailnet guest nodes after ${guestDays} days, delete them ${guestDeleteDays} days later";
    after = [ "headscale.service" ];
    serviceConfig = { Type = "oneshot"; ExecStart = "${script}/bin/headscale-node-admin guest-sweep"; };
  };
  systemd.timers.headscale-guest-sweep = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "daily"; Persistent = true; RandomizedDelaySec = "1h"; };
  };
}
