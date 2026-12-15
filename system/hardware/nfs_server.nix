{ config, pkgs, systemSettings, lib, ... }:

let
  shareAcls = systemSettings.nfsShareAcls or [ ];
  aclSpec = s: lib.concatMapStringsSep "," (u: "u:${toString u}:rwX,d:u:${toString u}:rwX") s.uids;
in
{
  # NFS
  services.nfs.server = lib.mkIf (systemSettings.nfsServerEnable == true) {
    enable = true;
    exports = systemSettings.nfsExports;
    # fixed rpc.statd port; for firewall
    lockdPort = 4001;
    mountdPort = 4002;
    statdPort = 4000;
    extraNfsdConfig = lib.mkDefault '''';
  };

  # all_squash exports map every client to anonuid, but containers on the server write as other
  # uids (a rootful container's PUID=100999 to match rootless ones) -> clients lost delete
  # rights on 2026-05-01. Named-user + default ACLs give each listed uid rwX on existing and future
  # entries without merging identities. Default ACLs make the kernel ignore the creator's umask, so
  # new dirs keep mask rwx; a tool that chmods explicitly narrows the mask -> re-run at every boot.
  # mask is forced to rwx on purpose: it is what the named entries are capped by.
  systemd.services.nfs-share-acls = lib.mkIf (systemSettings.nfsServerEnable == true && shareAcls != [ ]) {
    description = "POSIX ACLs on NFS-shared trees";
    wantedBy = [ "multi-user.target" ];
    after = [ "zfs-mount.service" "local-fs.target" ];
    before = [ "nfs-server.service" ];
    path = [ config.boot.zfs.package pkgs.acl ];
    # extpool is fstab nofail (not ordered before local-fs.target) and unlocked by passphrase: wait for the real mount.
    unitConfig.RequiresMountsFor = map (s: s.path) shareAcls;
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = lib.concatMapStringsSep "\n" (s: ''
      [ "$(zfs get -H -o value acltype ${lib.escapeShellArg s.dataset})" = posix ] || zfs set acltype=posix ${lib.escapeShellArg s.dataset}
      [ "$(zfs get -H -o value xattr ${lib.escapeShellArg s.dataset})" = sa ] || zfs set xattr=sa ${lib.escapeShellArg s.dataset}
      setfacl -R -P -m ${aclSpec s},m::rwx,d:m::rwx ${lib.escapeShellArg s.path} || echo "nfs-share-acls: setfacl ${s.path} partial (entry vanished mid-walk?)" >&2
    '') shareAcls;
  };
}
