{ config, pkgs, systemSettings, lib, utils, ... }:

let
  # drivePermFixups (AINF-715): one root oneshot per mount, bound to its mount unit, so a nofail mount that fails
  # (dirty NTFS) skips it. ntfs3 stores the result as $LX* EAs on the volume; this keeps it from drifting.
  # Root, because since AINF-708 akunito is not in qemu-libvirtd (libvirtPolkitAuth) and cannot chgrp to it. Every
  # path component under the mount is opened O_NOFOLLOW|O_DIRECTORY relative to the previous fd, and the change is
  # fchown(uid, gid)/fchmod on that fd (owner pinned too: a `virsh pool-build` chowns the pool dir, see DESK). One
  # failing entry is logged and the rest still run; the unit then exits 1. A dir swapped for a symlink by the owner
  # (or a game running as akunito) fails the open instead of re-moding the link target. The mount root must be a different st_dev than its parent (mounted).
  fixupScript = pkgs.writeText "drive-perms.py" ''
    import grp, json, os, pwd, stat, sys
    mount = sys.argv[1]
    with open(sys.argv[2]) as fh:
        fixes = json.load(fh)
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
    root = os.open(mount, flags)
    if os.fstat(root).st_dev == os.stat(os.path.dirname(mount.rstrip("/")) or "/").st_dev:
        sys.exit(mount + " is not mounted")
    failed = False
    for f in fixes:
        rel = os.path.relpath(f["path"], mount)
        parts = [] if rel == "." else rel.split("/")
        if any(p in ("", ".", "..") for p in parts):
            print("bad path " + f["path"], file=sys.stderr)
            failed = True
            continue
        fd = os.dup(root)
        try:
            for p in parts:
                nfd = os.open(p, flags, dir_fd=fd)
                os.close(fd)
                fd = nfd
            os.fchown(fd, pwd.getpwnam(f["user"]).pw_uid, grp.getgrnam(f["group"]).gr_gid)
            os.fchmod(fd, int(f["mode"], 8))
            st = os.fstat(fd)
            print("%s %o %d:%d" % (f["path"], stat.S_IMODE(st.st_mode), st.st_uid, st.st_gid))
        except FileNotFoundError:
            print(f["path"] + " missing, skipped")
        except (OSError, KeyError, ValueError) as e:
            print("%s: %s" % (f["path"], e), file=sys.stderr)
            failed = True
        finally:
            os.close(fd)
    sys.exit(1 if failed else 0)
  '';
  fixups = systemSettings.drivePermFixups or [ ];
  fixupsByMount = lib.groupBy (f: f.mount) fixups;
  fixupValid = f:
    let
      rel = if f.path == f.mount then "" else lib.removePrefix "${f.mount}/" f.path;
      parts = lib.splitString "/" rel;
    in
    lib.all (k: builtins.isString (f.${k} or null) && f.${k} != "") [ "mount" "path" "user" "group" "mode" ]
    && lib.hasPrefix "/" f.mount
    && (f.path == f.mount || lib.hasPrefix "${f.mount}/" f.path)
    && (rel == "" || lib.all (x: x != "" && x != "." && x != "..") parts)
    && builtins.match "0?[0-7]{3,4}" f.mode != null;
  fixupService = mount: fixes:
    let unit = "${utils.escapeSystemdPath mount}.mount";
    in lib.nameValuePair "drive-perms-${utils.escapeSystemdPath mount}" {
      description = "Pin owner/group/mode of dirs on ${mount}";
      after = [ unit ];
      bindsTo = [ unit ];
      wantedBy = [ unit ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = utils.escapeSystemdExecArgs [ "${pkgs.python3}/bin/python3" "-I" fixupScript mount
          (pkgs.writeText "drive-perms-${utils.escapeSystemdPath mount}.json" (builtins.toJSON fixes)) ];
        CapabilityBoundingSet = [ "CAP_CHOWN" "CAP_FOWNER" "CAP_DAC_READ_SEARCH" ];
        NoNewPrivileges = true;
        PrivateNetwork = true;
      };
    };
in
{
  systemd.services = lib.mapAttrs' fixupService fixupsByMount;
  assertions = map (f: {
    assertion = fixupValid f;
    message = "drivePermFixups: needs mount, path (= mount or below it, no empty/./.. component), user, group and an octal mode: ${builtins.toJSON f}";
  }) fixups;

  # (bootSSH removed 2026-10-25: scripted-only root shell, asserted under systemd stage 1; replaced by
  # system/hardware/initrd-ssh-unlock.nix + initrdSshUnlock* flags, AINF-514)

  fileSystems = lib.mkMerge [
    (lib.mkIf (systemSettings.disk1_enabled) {
      "${systemSettings.disk1_name}" = lib.mkForce {
        device = systemSettings.disk1_device;
        fsType = systemSettings.disk1_fsType;
        options = systemSettings.disk1_options;
      };
    })
    (lib.mkIf (systemSettings.disk2_enabled) {
      "${systemSettings.disk2_name}" = lib.mkForce {
        device = systemSettings.disk2_device;
        fsType = systemSettings.disk2_fsType;
        options = systemSettings.disk2_options;
      };
    })
    (lib.mkIf (systemSettings.disk3_enabled) {
      "${systemSettings.disk3_name}" = lib.mkForce {
        device = systemSettings.disk3_device;
        fsType = systemSettings.disk3_fsType;
        options = systemSettings.disk3_options;
      };
    })
    (lib.mkIf (systemSettings.disk4_enabled) {
      "${systemSettings.disk4_name}" = lib.mkForce {
        device = systemSettings.disk4_device;
        fsType = systemSettings.disk4_fsType;
        options = systemSettings.disk4_options;
      };
    })
    (lib.mkIf (systemSettings.disk5_enabled) {
      "${systemSettings.disk5_name}" = lib.mkForce {
        device = systemSettings.disk5_device;
        fsType = systemSettings.disk5_fsType;
        options = systemSettings.disk5_options;
      };
    })
    (lib.mkIf (systemSettings.disk6_enabled) {
      "${systemSettings.disk6_name}" = lib.mkForce {
        device = systemSettings.disk6_device;
        fsType = systemSettings.disk6_fsType;
        options = systemSettings.disk6_options;
      };
    })
    (lib.mkIf (systemSettings.disk7_enabled) {
      "${systemSettings.disk7_name}" = lib.mkForce {
        device = systemSettings.disk7_device;
        fsType = systemSettings.disk7_fsType;
        options = systemSettings.disk7_options;
        neededForBoot = false;  # Not needed for boot, allows systemd unit generation even if device missing
      };
    })
    (lib.mkIf (systemSettings.disk8_enabled) {
      "${systemSettings.disk8_name}" = lib.mkForce {
        device = systemSettings.disk8_device;
        fsType = systemSettings.disk8_fsType;
        options = systemSettings.disk8_options;
      };
    })
    (lib.mkIf (systemSettings.disk9_enabled) {
      "${systemSettings.disk9_name}" = lib.mkForce {
        device = systemSettings.disk9_device;
        fsType = systemSettings.disk9_fsType;
        options = systemSettings.disk9_options;
      };
    })
  ];
}
