# Shared SSH host definitions for workstations
# Generates ~/.ssh/config via Home Manager programs.ssh
# Controlled by systemSettings.sshHostsManaged flag
{ lib, userSettings, systemSettings, ... }:
{
  programs.ssh = {
    enable = true;
    enableDefaultConfig = false;
    # programs.ssh.settings (HM 26.05): upstream ssh_config directive names; matchBlocks/extraOptions are deprecated.
    settings = {
      "homelab" = {
        HostName = "192.168.8.80";
        User = "akunito";
        ForwardAgent = true;
      };
      "vps" = {
        HostName = "100.64.0.6"; # VPS Tailscale IP: "vps-prod" needs MagicDNS, off at home (accept-dns=false, pfSense DNS does not know it)
        User = "akunito";
        Port = 56777;
        ForwardAgent = true;
        AddKeysToAgent = "yes";
      };
      # Tailscale IPs: reachable from every workstation, including DESK_A on Wi-Fi (no route to the storage VLAN). AINF-608.
      "desk" = {
        HostName = "100.64.0.5";
        User = "akunito";
        ForwardAgent = true;
        AddKeysToAgent = "yes";
      };
      # AINF-663: Daneel's lab account on DESK_A (system/app/daneel-lab.nix), with X13's view key only (it is the only one there with a
      # shell; the poller's key is Daneel's own, given by ssh.identity). A machine without the key file just cannot log in there.
      "daneel-lab" = {
        HostName = "100.64.0.11";
        User = "daneellab";
        IdentityFile = "~/.ssh/daneel_lab_view";
        IdentitiesOnly = "yes";
        ForwardAgent = "no";
      };
      "x13" = {
        HostName = "100.64.0.8";
        User = "akunito";
        ForwardAgent = true;
        AddKeysToAgent = "yes";
      };
      "nas" = {
        HostName = "100.64.0.1";
        User = "akunito";
        ForwardAgent = true;
        AddKeysToAgent = "yes";
      };
      "planePROD-nixos" = {
        HostName = "192.168.8.86";
        User = "akunito";
        ForwardAgent = true;
      };
      "mailerWatcher" = {
        HostName = "192.168.8.89";
        User = "akunito";
        ForwardAgent = true;
      };
      "pve" = {
        HostName = "192.168.8.82";
        User = "root";
        ForwardAgent = true;
      };
      "aga-laptop" = {
        HostName = "192.168.8.78";
        User = "aga";
        ForwardAgent = true;
      };
      "truenas" = {
        HostName = "192.168.20.200";
        User = "akunito";  # NixOS NAS uses akunito (was truenas_admin)
        ForwardAgent = true;
      };
      # IdentitiesOnly, here and on gitea below: OpenSSH defaults it to "no", so naming our key is
      # not enough — every key the shared ssh-agent holds is offered too, and the forge accepts the
      # FIRST one that authenticates. A deploy key authenticates fine but is scoped to its own repo,
      # so a push dies with "Permission to akunito/<repo>.git denied to deploy key" even though
      # `ssh -T git@github.com` greets you correctly. Measured 2026-11-04: another session added a
      # babydocs deploy key to the agent mid-session and every push to the plane-up fork started
      # failing, with nothing changed in either repo.
      "github.com" = {
        HostName = "github.com";
        User = "akunito";
        IdentitiesOnly = true;
        IdentityFile = "~/.ssh/id_ed25519";
        AddKeysToAgent = "yes";
      };
      # Private Gitea on VPS_PROD (Tailscale only); built-in SSH server on 2223.
      "gitea.local.akunito.com" = {
        User = "git";
        Port = 2223;
        IdentitiesOnly = true;
        IdentityFile = "~/.ssh/id_ed25519";
        AddKeysToAgent = "yes";
      };
      # LUKS unlock in the initrd (AINF-514): `ssh nas-unlock` / `ssh desk-unlock` → passphrase prompt. LAN only; from outside
      # home it goes through the pfSense subnet route (X13 accepts routes when away). Own known_hosts + HostKeyAlias:
      # the initrd key is not the stage-2 host key (with HostKeyAlias OpenSSH looks up the bare alias, no :port).
      "nas-unlock" = {
        HostName = "192.168.8.110";
        Port = 2222;
        User = "root";
        HostKeyAlias = "nas-initrd";
        UserKnownHostsFile = "~/.ssh/known_hosts_initrd";
        RequestTTY = "yes";
        ForwardAgent = false;
      };
      "desk-unlock" = {
        HostName = "192.168.8.111";
        Port = 2222;
        User = "root";
        HostKeyAlias = "desk-initrd";
        UserKnownHostsFile = "~/.ssh/known_hosts_initrd";
        RequestTTY = "yes";
        ForwardAgent = false;
      };
      "x13-unlock" = {        # Wi-Fi in X13's initrd (home only)
        HostName = "192.168.8.114";
        Port = 2222;
        User = "root";
        HostKeyAlias = "x13-initrd";
        UserKnownHostsFile = "~/.ssh/known_hosts_initrd";
        RequestTTY = "yes";
        ForwardAgent = false;
      };
      "x13-unlock-wired" = {  # built-in or dock ethernet in X13's initrd
        HostName = "192.168.8.112";
        Port = 2222;
        User = "root";
        HostKeyAlias = "x13-initrd";
        UserKnownHostsFile = "~/.ssh/known_hosts_initrd";
        RequestTTY = "yes";
        ForwardAgent = false;
      };
      # leftyworkoutTest and portfolioprod LXCs (192.168.8.87, 192.168.8.88)
      # migrated to VPS — use "ssh vps" instead
    };
  };
  # initrd host keys (generated on each node 2026-10-25: /etc/secrets/initrd/ssh_host_ed25519_key.pub)
  home.file.".ssh/known_hosts_initrd".text = ''
    nas-initrd ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDt4RGIWqrJ/ur8muNfrj6jRpJXy0f/n8FCRygOiyStJ nas-initrd
    desk-initrd ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDh+MQUobsNp4V/B8Ol/e6uDNd86LgqS3pV0/KlGuKr0 desk-initrd
    x13-initrd ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDXx4jvUIEE23ueid3iq2IE6NTVd/cU3nmGKE2J9t1aE x13-initrd
  '';
}
