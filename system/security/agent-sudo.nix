# agent-sudo (AINF-717): the root steps Claude runs on DESK without Diego's password, until Claude has a uid of its own
# (AINF-716). Each rule is a fixed command line or a Nix-built helper that checks its own argv; nothing here takes a
# command, a path or an environment from the caller. akunito keeps `ALL` with a password (sudo.nix): sudoers takes the
# last matching rule, and these come after the wheel rule.
#
# `dotfiles-deploy-root rebuild` and `render-secrets` evaluate/build the checkout as root. The helper
# announces them itself through infra-notify (rebuild always; render-secrets when it wrote or refused a file or failed),
# as it does rollback and every refused rollback/delete-generation; sudo logs every call. Bounded, i.e. NOT a root
# primitive without editing the repo: rebuild's nix.conf (allowlisted lines, substituters only from /etc/nix/nix.conf),
# render-secrets' targets (flat names under /etc/secrets, no symlinks), rollback (only to the generation this helper's
# last rebuild replaced, once), delete-generation (only the generation that rollback just left, once),
# prune-generations (fixed +8), notify-deploy (checked fields, fixed profile/via/by), every other verb (fixed argv).
#
# Measured 2026-12-14 over 3701 transcripts (local `sudo`, ssh'd commands excluded): virsh ~50 (→ win11-vmctl, or
# `virsh -r`), `sudo -n true` probes 19 (not allowed: "password required" is the true answer), journalctl 11 (not
# needed: wheel reads the system journal), systemctl start/stop 10, nft/iptables listings 8, systemd-tmpfiles dry run 7,
# exportfs 6, bootctl list 6; install.sh run locally 217 times, sync-user.sh 95 (its builder probe is a sudo).
# Left out on purpose (root-equivalent or writes): mount/umount, qemu-nbd, ntfsfix, cp/mv/chown/rm/tee, sh -c, kill,
# docker, raw virsh, exportfs -u/-ra, journalctl --rotate/--vacuum, find.
#
# Flags: agentSudoEnable, agentSudoUnits (systemctl start/stop/restart/reset-failed of exactly these units).
{ config, lib, pkgs, systemSettings, userSettings, ... }:

let
  user = userSettings.username;
  repo = "/home/${user}/.dotfiles";
  profile = systemSettings.envProfile;
  units = systemSettings.agentSudoUnits or [ ];
  bin = "/run/current-system/sw/bin";

  # Run from the store, not from the user-writable checkout: what root runs here is what the running system was built
  # with (as autoSystemDeploy, AINF-675). The checkout's copies take effect one deploy later.
  scripts = lib.fileset.toSource {
    root = ../../scripts;
    fileset = ../../scripts/render-secret-files.py;
  };
  stopDrives = ../../stop_external_drives.sh;

  # One verb per root step of install.sh (plus the builder probe of sync-user.sh / remote-build-preflight.sh and the
  # generation prune of maintenance.sh). sudo keeps the caller's PATH (NixOS sets no secure_path): PATH and HOME first.
  helper = pkgs.writeShellApplication {
    name = "dotfiles-deploy-root";
    text = ''
      export PATH=/run/wrappers/bin:${bin}:${lib.makeBinPath [ pkgs.git pkgs.git-crypt pkgs.coreutils pkgs.gnugrep pkgs.gawk ]}
      export HOME=/root LANG=C.UTF-8
      unset NIX_CONFIG NIX_PATH NIX_REMOTE NIX_SSHOPTS SSH_AUTH_SOCK NIXOS_NO_CHECK TERMINFO TERMINFO_DIRS SECRETS_ROOT # what this sudoers (or sshAgentSudo) lets through env_reset; the renderer's test override
      umask 022
      cd /
      REPO=${lib.escapeShellArg repo}
      PROFILE=${lib.escapeShellArg profile}
      SP=/nix/var/nix/profiles/system
      # root-only state of rebuild → rollback → delete-generation; /run: gone at reboot with everything it describes
      ST=/run/dotfiles-deploy-root
      usage() {
        echo "usage: dotfiles-deploy-root check REPO PROFILE | initrd-key-present | stop-drives true|false | hwconfig | render-secrets" >&2
        echo "       | probe-builder | rebuild switch|boot [-- NIXCONF_LINE...] | rollback | delete-generation N | boot-entries" >&2
        echo "       | prune-generations | notify-deploy --status S [--opt V]... | flatpak-update | home-backup" >&2
        exit 2
      }
      refuse() { echo "dotfiles-deploy-root: refused: $*" >&2; announce failed "" "" "refused $verb: $*"; exit 3; }
      # generation number the system profile points at (its link is relative: system-1032-link)
      gen_now() { local l; l=$(readlink "$SP") || return 1; l=''${l#system-}; l=''${l%-link}; [[ $l =~ ^[0-9]+$ ]] && echo "$l"; }
      announce() { # status gen-before gen-after note: direct calls are announced too, not only install.sh's
        [ -x ${bin}/infra-notify ] || return 0
        timeout 120 ${bin}/infra-notify deploy --status "$1" --profile "$PROFILE" --gen-before "$2" --gen-after "$3" \
          --by "''${SUDO_USER:-root}" --via dotfiles-deploy-root --note "$4" >/dev/null 2>&1 || true
      }
      [ "$(id -u)" = 0 ] || { echo "dotfiles-deploy-root: run it through sudo -n" >&2; exit 2; }
      install -d -m 0700 "$ST"
      verb=''${1:-}
      [ $# -gt 0 ] && shift
      case "$verb" in
        check)
          # install.sh asks first; another checkout or profile takes the plain-sudo path
          [ $# = 2 ] && [ "$1" = "$REPO" ] && [ "$2" = "$PROFILE" ] ;;
        initrd-key-present)
          [ $# = 0 ] || usage
          mkdir -p /etc/secrets/initrd
          test -f /etc/secrets/initrd/ssh_host_rsa_key ;;
        stop-drives)
          [ $# = 1 ] || usage
          case "$1" in true|false) ;; *) usage ;; esac
          SKIP_DOCKER=$1 exec ${pkgs.bash}/bin/sh ${stopDrives} ;;
        hwconfig)
          [ $# = 0 ] || usage
          exec nixos-generate-config --show-hardware-config ;;
        render-secrets)
          [ $# = 0 ] || usage
          set -o pipefail
          rc=0
          out=$(nix --extra-experimental-features 'nix-command flakes' --option warn-dirty false eval --json --impure \
            --expr "(builtins.getFlake \"git+file://$REPO\").nixosConfigurations.\"$PROFILE\".config.homelab.secretFiles or { }" \
            | ${pkgs.python3}/bin/python3 -I ${scripts}/render-secret-files.py) || rc=$?
          [ -z "$out" ] || printf '%s\n' "$out"
          # announced when it wrote a file, fixed an owner/mode, refused a name or failed (an unchanged render is every deploy's)
          sum=$(grep -oE '[0-9]+ written, [0-9]+ unchanged, [0-9]+ fixed, [0-9]+ refused' <<< "$out" || true)
          if [ "$rc" != 0 ] || [[ ! $sum =~ ^0\ written,\ [0-9]+\ unchanged,\ 0\ fixed,\ 0\ refused$ ]]; then
            if [ "$rc" != 0 ]; then s=failed; elif [[ $sum =~ \ 0\ refused$ ]]; then s=ok; else s=warn; fi
            announce "$s" "" "" "render-secrets: ''${sum:-no summary}, exit $rc"
          fi
          exit "$rc" ;;
        probe-builder)
          # exit 0 reachable, 3 unreachable or not configured; anything else = this helper/sudo failed (caller falls back)
          [ $# = 0 ] || usage
          line=$(grep -s '^ssh-ng://nix-ssh@vps-builder ' /etc/nix/machines) || exit 3
          key=$(printf '%s\n' "$line" | awk '{print $3}')
          [[ "$key" =~ ^/[A-Za-z0-9._/-]+$ ]] || exit 3
          timeout 15 nix store info --store "ssh-ng://nix-ssh@vps-builder?ssh-key=$key" >/dev/null 2>&1 || exit 3 ;;
        rebuild)
          op=''${1:-}
          case "$op" in switch|boot) ;; *) usage ;; esac
          shift
          if [ $# -gt 0 ]; then [ "$1" = -- ] || usage; shift; fi
          # The nix.conf lines install.sh computes (scripts/warm-binary-caches.sh, remote-build-preflight.sh --config),
          # each matched whole: an arbitrary NIX_CONFIG line as root is a program run as root (build-hook, post-build-hook,
          # diff-hook, a trusted key...), and a substituter is taken only if this host's nix.conf already lists it. A line
          # off the list is dropped with a warning, never fatal: a failed rebuild sends install.sh into its rollback.
          # bash =~ without REG_NEWLINE: $ is the end of the string, and no class below takes a newline.
          ok='^(connect-timeout = [0-9]{1,4}|builders = @/etc/nix/machines|builders-use-substitutes = (true|false)|max-jobs = [0-9]{1,3}|cores = [0-9]{1,3}|warn-dirty = false)$'
          known=" $({ grep -E '^(extra-)?substituters[[:space:]]*=' /etc/nix/nix.conf || true; } | cut -d= -f2- | tr -s '[:space:]' ' ') "
          conf=""
          for l in "$@"; do
            [ -n "$l" ] || continue
            good=0
            if [[ $l =~ $ok ]]; then good=1
            elif [[ $l =~ ^substituters\ =(\ [A-Za-z0-9._~:/=%@+-]+)+$ ]]; then
              good=1
              read -ra urls <<< "''${l#substituters =}"
              for u in "''${urls[@]}"; do [[ $known == *" $u "* ]] || good=0; done
            fi
            if [ "$good" = 1 ]; then conf+="$l"$'\n'
            else echo "dotfiles-deploy-root: nix.conf line dropped (not on the allowlist): $l" >&2; fi
          done
          [ -z "$conf" ] || export NIX_CONFIG="$conf"
          rm -f "$ST/rollback" "$ST/deletable"
          before=$(gen_now) || before=""
          rc=0
          nixos-rebuild "$op" --flake "$REPO#$PROFILE" --show-trace --impure || rc=$?
          after=$(gen_now) || after=""
          # the one generation `rollback` may later undo: the one this rebuild put on top
          if [ -n "$before" ] && [ -n "$after" ] && [ "$after" != "$before" ]; then
            printf '%s %s %s\n' "$before" "$after" "$op" > "$ST/rollback"
          fi
          case "$rc" in 0) s=ok ;; 4) s=warn ;; *) s=failed ;; esac
          announce "$s" "$before" "$after" "rebuild $op, exit $rc (check taken before home-manager; install.sh reports after it)"
          exit "$rc" ;;
        rollback)
          # Only to the generation the last `rebuild` replaced, only while the profile (and for a switch the running
          # system) is still the one it made, and once.
          [ $# = 0 ] || usage
          [ -f "$ST/rollback" ] || refuse "nothing to roll back: the last rebuild through this helper made no new generation"
          read -r before after op < "$ST/rollback"
          [[ $before =~ ^[0-9]+$ && $after =~ ^[0-9]+$ && $op =~ ^(switch|boot)$ ]] || refuse "bad stamp"
          [ "$(gen_now)" = "$after" ] || refuse "the system profile is no longer generation $after"
          [ -e "$SP-$before-link" ] || refuse "generation $before no longer exists"
          if [ "$op" = switch ]; then
            [ "$(readlink -f /run/current-system)" = "$(readlink -f "$SP-$after-link")" ] || refuse "the running system is not generation $after"
          fi
          rm -f "$ST/rollback"
          # to the stamped generation by number, not "one below" (a generation left between them by a manual rollback
          # must not become the target); activation in a unit of its own, as the rebuild tool does it, so a session
          # restart cannot kill it half-way
          rc=0
          nix-env -p "$SP" --switch-generation "$before" || rc=$?
          if [ "$rc" = 0 ]; then
            # a unit name per rollback: a failed earlier one may still be loaded under the old name
            systemd-run --collect --no-ask-password --pipe --quiet --service-type=exec \
              --unit="dotfiles-deploy-root-rollback-$after-$(date +%s)" "$SP/bin/switch-to-configuration" "$op" || rc=$?
          fi
          # deletable only after a clean rollback: a half-activated "after" may be what is running
          if [ "$rc" = 0 ] && [ "$(gen_now)" = "$before" ]; then printf '%s\n' "$after" > "$ST/deletable"; fi
          announce rollback "$after" "$(gen_now || true)" "rollback ($op), exit $rc"
          exit "$rc" ;;
        delete-generation)
          # only the generation `rollback` just left (install.sh: the poisoned one), once
          [ $# = 1 ] && [[ "$1" =~ ^[0-9]{1,9}$ ]] || usage
          [ -f "$ST/deletable" ] && [ "$(cat "$ST/deletable")" = "$1" ] || refuse "generation $1 was not just rolled back from"
          [ "$(gen_now)" != "$1" ] || refuse "generation $1 is the current one"
          [ "$(readlink -f "$SP-$1-link")" != "$(readlink -f /run/current-system)" ] || refuse "generation $1 is the running system"
          rm -f "$ST/deletable"
          exec nix-env -p "$SP" --delete-generations "$1" ;;
        prune-generations)
          # maintenance.sh's prune, fixed count (install.sh runs it with --system-generations 8); the newest 8 always
          # include the one a pending rollback goes back to
          [ $# = 0 ] || usage
          b=$(nix-env -p "$SP" --list-generations | wc -l)
          nix-env -p "$SP" --delete-generations +8 >&2
          echo "before=$b"
          echo "after=$(nix-env -p "$SP" --list-generations | wc -l)" ;;
        boot-entries)
          [ $# = 0 ] || usage
          exec "$SP/bin/switch-to-configuration" boot ;;
        notify-deploy)
          # install.sh's own announcement, deploy only (infra-notify's `send` takes raw HTML). Every field checked;
          # profile and via fixed; --by dropped and replaced with the sudo caller.
          [ -x ${bin}/infra-notify ] || exit 0
          args=()
          while [ $# -gt 0 ]; do
            [ $# -ge 2 ] || usage
            case "$1" in
              --status) [[ $2 =~ ^(ok|warn|failed|rollback)$ ]] || usage ;;
              --gen-before|--gen-after|--duration) [[ $2 =~ ^[0-9]{0,9}$ ]] || usage ;;
              --commit) [[ $2 =~ ^[0-9a-f]{0,40}$ ]] || usage ;;
              --profile) [ "$2" = "$PROFILE" ] || usage ;;
              --via) [ "$2" = install.sh ] || usage ;;
              --note) ;;
              --by) shift 2; continue ;;
              *) usage ;;
            esac
            args+=("$1" "$2"); shift 2
          done
          exec ${bin}/infra-notify deploy "''${args[@]}" --by "''${SUDO_USER:-root}" ;;
        flatpak-update)
          [ $# = 0 ] || usage
          exec flatpak update --system -y --noninteractive ;;
        home-backup)
          [ $# = 0 ] || usage
          exec systemctl start --wait home_backup.service ;;
        *) usage ;;
      esac
    '';
  };

  nopw = command: { inherit command; options = [ "NOPASSWD" ]; };
  unitRules = lib.concatMap (u:
    let names = [ u ] ++ lib.optional (lib.hasSuffix ".service" u) (lib.removeSuffix ".service" u);
    in lib.concatMap (n: map (v: nopw "${bin}/systemctl ${v} ${n}") [ "start" "stop" "restart" "reset-failed" ]) names) units;
in
{
  assertions = [
    {
      assertion = profile != "unknown" && builtins.match "[A-Z0-9_]+" profile != null;
      message = "agentSudoEnable: envProfile must name this profile (it is the only flake attribute dotfiles-deploy-root builds)";
    }
    {
      # sudoers: an argument list is matched literally except for * ? [ ] , : = \ and spaces; a unit name with them would match more than itself
      assertion = lib.all (u: builtins.match "[A-Za-z0-9@_.-]+\\.(service|socket|timer|path|mount)" u != null) units;
      message = "agentSudoUnits: full unit names only ([A-Za-z0-9@_.-] + .service/.socket/.timer/.path/.mount), no patterns";
    }
  ];

  environment.systemPackages = [ helper ];

  # Measured 2026-12-14 on DESK (sudo 1.9.17p2): a rule on the store path does NOT match `sudo /run/current-system/sw/bin/X`
  # ("a password is required"), only the store path itself, so both are listed. /run/current-system is root's: the
  # second line names the same file and is no wider.
  security.sudo.extraRules = [{
    users = [ user ];
    commands = [ (nopw "${helper}/bin/dotfiles-deploy-root") (nopw "${bin}/dotfiles-deploy-root") ]
      ++ unitRules
      ++ map (c: nopw "${bin}/${c}") [
        # read-only listings, exact argument lists (sudoers: a command without arguments takes ANY arguments; "" = none)
        "bootctl list"
        "bootctl list --json\\=short" # sudoers: comma, colon, = and backslash in arguments are escaped
        "bootctl list --json\\=pretty"
        "bootctl status"
        "iptables -S"
        "iptables -L -n -v"
        "ip6tables -S"
        "iptables-save \"\""
        "exportfs -v"
        "systemd-tmpfiles --remove --boot --dry-run --prefix\\=/tmp"
      ];
  }];
}
