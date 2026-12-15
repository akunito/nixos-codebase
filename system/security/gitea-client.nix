# Fleet-side trust for the dotfiles origin on Gitea (AINF-505 phase 0, 2026-10-24).
#
# deploy.sh's remote chain runs `git fetch` with BatchMode=yes: an unknown host key is a hard
# "Host key verification failed" (measured on NAS and VPS 2026-10-23), so Gitea's host keys are
# pinned declaratively on every node BEFORE origin switches to Gitea. Keys are public; they were
# read with `ssh-keyscan -T 5 -p 2223 100.64.0.6` (RSA-4096 SHA256:x9lQmyem7F/dmTBXe0fFxj7DZqzPTqzUyJs+cLcxsm4,
# ED25519 SHA256:0Mrq0+Z8HFLzqbZcoQV7Hrp85LdtBbxrUlh6J86h+ks). Measured gotcha: Gitea 1.27.3 does NOT generate
# a key listed in SSH_SERVER_HOST_KEYS when the file is missing — it was created by hand on the VPS
# (`sudo -u gitea ssh-keygen -t ed25519 -N "" -f /var/lib/gitea/data/ssh/gitea.ed25519`, 2026-10-24) and
# lives in the Gitea state dir under data/ssh/ (restic "services" set): /var/lib/gitea28 since the AINF-638 cutover,
# copied with the data — a new state dir must carry both key files or Gitea 28 generates new ones (fleet breaks).
# The same aliases cover the tailnet IP, loopback (the VPS talks to its own Gitea via a Host alias
# with HostKeyAlias) and the WireGuard IP.
{ lib, systemSettings, ... }:
let
  host = systemSettings.giteaClientHost or "gitea.local.akunito.com";
  port = toString (systemSettings.giteaClientPort or 2223);
  # Measured 2026-10-24 on the VPS: with `HostKeyAlias` OpenSSH looks the key up under the BARE alias
  # (sshconnect.c only appends ":port" when no alias is set) → "Host key verification failed" although
  # "[gitea.local.akunito.com]:2223" was pinned. Both spellings are listed.
  names = [ host ] ++ map (h: "[${h}]:${port}") ([ host ] ++ (systemSettings.giteaClientHostAliases or [ "100.64.0.6" "127.0.0.1" "172.26.5.155" ]));
in
lib.mkIf (systemSettings.giteaClientEnable or false) {
  programs.ssh.knownHosts = {
    "gitea-ed25519" = {
      hostNames = names;
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBzd186Tt3qdijzF851SOXaH5YMr/G4raAv5RqkcnEOr";
    };
    "gitea-rsa" = {
      hostNames = names;
      publicKey = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQDMlopKIlKNnHDTt/bAmk4AWv70ns6EiPmExm0aOG1sPMOS4xo+VON7XBvveMwCOEKBPtIzH2c3z7fhN3WaA6FYC0aZ9EKlvHzmhaXl7DWV7f5rmG2PR2MTvzlfBBhH4KzJqmJd6YALL+YF0EukbU/yJKNdzbHVjH7a4OgVdTA7Gv4InmqzHiyEzp8YZZn2Jb3/c22yWGknaBLYu06Oj5h3LYHXR8vrxS7H5DWJJfmcpepsQFubP2p8eqdCqpNVCa83DBuvZ4yQDbB+SrZz4It6/GyJAODuGCdY6QuJhRCIqhHoYYbpU70oPhJg1A+iyN35Fzen78KyFMl0N3d/56AszKr25JNflLAuqjKVlZ+oAKlmVauO3+NJk9B0jrQwIhSScO06SkAf38TYViXJqnPKTcrpHm71FlWjKeKVqqxMrLrTQQ5gllJyCQdTXriS7OYpHVP1rdRIOhTg6MIC2NuLsXqaZ6RjhUDpCk3Wy+nr6ZUhZ4OW/xRvdJPMykozC8ATGegX88vuDOsOi1Y1uVDhFsyNB/5BEEMI568mHOhoiPNAvc8Bgz/PBT0Orir2DZHSz/EN+qxpao5lHoZbaH3e2cVpMaKrYv2xeBjmDr2ctRIrzFUrKAt5PAbOIYSUpgPjKRmBrUDC07/5bdm2a2OmV8cOxlj5QXQXOTjVIKHtrw==";
    };
  };
}
