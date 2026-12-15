{ pkgs, pkgs-unstable, systemSettings, userSettings, lib, ... }:

# Homelab Docker Stacks - Systemd service to start docker-compose stacks on boot
# Enable with homelabDockerEnable = true in profile config
#
# Two modes:
# 1. Hardcoded stacks (homelabDockerStacks = []): Legacy LXC_HOME/LXC_matrix behavior
# 2. Configurable stacks (homelabDockerStacks != []): VPS and new profiles
#
# Two Docker modes:
# 1. Root Docker (dockerRootlessEnable = false): Runs as root, requires docker.service
# 2. Rootless Docker (dockerRootlessEnable = true): Runs as user, requires user@1000.service

let
  homelabDir = "/home/${userSettings.username}/.homelab";
  isRootless = userSettings.dockerRootlessEnable or false;
  configStacks = systemSettings.homelabDockerStacks or [];
  useConfigStacks = configStacks != [];

  dockerCompose = "${pkgs.docker-compose}/bin/docker-compose";

  # Rootless Docker environment
  rootlessEnv = [
    "DOCKER_HOST=unix:///run/user/1000/docker.sock"
    "XDG_RUNTIME_DIR=/run/user/1000"
    "PATH=${pkgs-unstable.docker}/bin:${pkgs.docker-compose}/bin:/run/wrappers/bin:/run/current-system/sw/bin"
  ];

  # === Configurable stacks mode ===
  # Waits for the docker daemon, retries a failed stack once, exits 1 if one stays down (scripts/homelab-docker-start.sh:
  # the 2026-12-03 reboot started portfolio and plane before the rootless daemon had its socket).
  configStartScript = pkgs.writeShellScript "homelab-docker-start" ''
    export HOMELAB_DOCKER=${pkgs-unstable.docker}/bin/docker HOMELAB_COMPOSE=${dockerCompose}
    exec ${pkgs.bash}/bin/bash ${../../scripts/homelab-docker-start.sh} ${homelabDir} ${lib.escapeShellArgs (map (st: "${st.name}:${st.path}") configStacks)}
  '';
  # Read by scripts/post-deploy-check.sh: every service of each stack must have a running container ("crit" stacks are a
  # rollback when they ran before the switch, the others a warn). name <TAB> dir <TAB> crit|warn
  stacksFile = lib.concatMapStrings (st: "${st.name}\t${homelabDir}/${st.path}\t${if (st.critical or false) then "crit" else "warn"}\n") configStacks;

  configStopScript = pkgs.writeShellScript "homelab-docker-stop" ''
    echo "Stopping homelab docker stacks..."
    ${lib.concatMapStringsSep "\n" (stack: ''
      ${dockerCompose} -f ${homelabDir}/${stack.path}/docker-compose.yml down || true
    '') (lib.reverseList configStacks)}
    echo "All homelab docker stacks stopped."
  '';

  # === Hardcoded stacks mode (backward compat) ===
  hardcodedStartScript = pkgs.writeShellScript "homelab-docker-start" ''
    set -e
    echo "Starting homelab docker stacks..."

    # Homelab stack - start dependencies first, then services
    echo "Starting homelab stack (nextcloud, syncthing, freshrss, etc.)..."
    ${dockerCompose} -f ${homelabDir}/homelab/docker-compose.yml up -d

    # Media stack
    echo "Starting media stack..."
    ${dockerCompose} -f ${homelabDir}/media/docker-compose.yml up -d

    # Nginx proxy
    echo "Starting nginx-proxy stack..."
    ${dockerCompose} -f ${homelabDir}/nginx-proxy/docker-compose.yml up -d

    # Unifi
    echo "Starting unifi stack..."
    ${dockerCompose} -f ${homelabDir}/unifi/docker-compose.yml up -d

    echo "All homelab docker stacks started."
  '';

  hardcodedStopScript = pkgs.writeShellScript "homelab-docker-stop" ''
    echo "Stopping homelab docker stacks..."
    ${dockerCompose} -f ${homelabDir}/unifi/docker-compose.yml down || true
    ${dockerCompose} -f ${homelabDir}/nginx-proxy/docker-compose.yml down || true
    ${dockerCompose} -f ${homelabDir}/media/docker-compose.yml down || true
    ${dockerCompose} -f ${homelabDir}/homelab/docker-compose.yml down || true
    echo "All homelab docker stacks stopped."
  '';

  startScript = if useConfigStacks then configStartScript else hardcodedStartScript;
  stopScript = if useConfigStacks then configStopScript else hardcodedStopScript;
in
{
  config = lib.mkIf (systemSettings.homelabDockerEnable or false) {
    # finance-tagger credentials: rendered by install.sh into /etc/secrets (AINF-503 — the
    # activation script below is a store file, so the values must not be interpolated here).
    homelab.secretFiles."finance-tagger.env" = lib.mkIf ((systemSettings.financeUser or "") != "") {
      text = ''
        FINANCE_USER=${systemSettings.financeUser}
        FINANCE_PASSWORD=${systemSettings.financePassword}
      '';
      mode = "0400";
      user = "root";
      group = "root";
    };

    # Provision finance-tagger .env (copy of the rendered secret + a host-generated SECRET_KEY)
    # and keep every compose .env in the homelab dir at 0600 (AINF-499: 12 of 19 were 0644).
    system.activationScripts.financeEnv = {
      text = ''
        for f in ${homelabDir}/*/.env; do
          [ -f "$f" ] && ${pkgs.coreutils}/bin/chmod 0600 "$f"
        done
      '' + lib.optionalString ((systemSettings.financeUser or "") != "") ''
        FINANCE_DIR="${homelabDir}/finance-tagger"
        ENV_FILE="$FINANCE_DIR/.env"
        ${pkgs.coreutils}/bin/mkdir -p "$FINANCE_DIR"
        # Generate SECRET_KEY if not already present
        if [ -f "$ENV_FILE" ] && ${pkgs.gnugrep}/bin/grep -q '^SECRET_KEY=' "$ENV_FILE"; then
          EXISTING_KEY=$(${pkgs.gnugrep}/bin/grep '^SECRET_KEY=' "$ENV_FILE" | ${pkgs.coreutils}/bin/cut -d= -f2)
        else
          EXISTING_KEY=$(${pkgs.openssl}/bin/openssl rand -hex 32)
        fi
        if [ -s /etc/secrets/finance-tagger.env ]; then
          cat /etc/secrets/finance-tagger.env > "$ENV_FILE"
          echo "SECRET_KEY=$EXISTING_KEY" >> "$ENV_FILE"
          ${pkgs.coreutils}/bin/chown 1000:1000 "$ENV_FILE"
          ${pkgs.coreutils}/bin/chmod 0600 "$ENV_FILE"
        fi
      '';
      deps = [ "etc" ];
    };

    environment.etc."homelab-docker/stacks" = lib.mkIf useConfigStacks { text = stacksFile; };

    systemd.services.homelab-docker = {
      description = "Homelab Docker Stacks";
      # Never restart this unit during system activation: ExecStop = `compose down` of
      # EVERY stack, so a changed stack list bounced all prod containers on each deploy
      # (journal: 2026-09-09 17:57, 18:22, 2026-09-10 18:06). A removed stack is taken
      # down by hand; an added one is started by hand (`docker compose up -d`) or at boot.
      restartIfChanged = false;
      stopIfChanged = false;
      after = if isRootless
        then [ "user@1000.service" "network-online.target" ]
        else [ "docker.service" "network-online.target" ];
      wants = [ "network-online.target" ];
      requires = if isRootless
        then [ "user@1000.service" ]
        else [ "docker.service" ];
      wantedBy = [ "multi-user.target" ];
      unitConfig.OnFailure = lib.mkIf (systemSettings.notificationOnFailureEnable or false) "notify-failure@%n.service";

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = startScript;
        ExecStop = stopScript;
        User = if isRootless then userSettings.username else "root";
        TimeoutStartSec = "10min"; # up to 120 s for the daemon + the stacks + one retry
        TimeoutStopSec = "2min";
      } // lib.optionalAttrs isRootless {
        Environment = rootlessEnv;
        # SEC-DOCKER-HARD-002: Systemd hardening for rootless Docker service
        ProtectSystem = "strict";
        ReadWritePaths = [ homelabDir "/run/user/1000" "/home/${userSettings.username}/.local/share/docker" "/home/${userSettings.username}/.config/docker" "/tmp" ];
        PrivateTmp = true;
        NoNewPrivileges = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        LockPersonality = true;
        RestrictRealtime = true;
      };
    };
  };
}
