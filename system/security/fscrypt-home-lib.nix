# AINF-628: imported by fscrypt-home.nix (which also adds the ExecConditions to home_backup_<user> and
# steam-shared-autoupdate-<user>) and auto-deploy.nix.
# encUsers = extraLoginUsers entries with `encryptedHome = true`, only while fscryptEnable is on (fscrypt-home.nix asserts
# the flag when an entry sets it). Every consumer adds nothing when encUsers is empty, so other profiles keep their drvs.
{ pkgs, systemSettings }:
let
  enabled = systemSettings.fscryptEnable or false;
  encUsers = if enabled then builtins.filter (u: u.encryptedHome or false) (systemSettings.extraLoginUsers or [ ]) else [ ];
in
{
  inherit enabled encUsers;
  isEnc = name: builtins.any (u: u.name == name) encUsers;
  # ExecCondition (run with "+", as root) for a job that reads USER's home: exit 0 = readable (fscrypt "Unlocked: Yes",
  # or the directory is not encrypted at all), exit 1 = locked, partially locked or home-lock is locking it → systemd
  # skips the job, it does not fail. "Partially" must skip too: cached paths still open while most of the tree returns
  # ENOKEY, and restic saves that partial snapshot even when it exits 3 (design 4.2).
  unlockedCheck = pkgs.writeShellScript "home-unlocked" ''
    export PATH=${pkgs.lib.makeBinPath [ pkgs.coreutils pkgs.e2fsprogs pkgs.fscrypt pkgs.gnused ]}
    user=$1 home=$2
    if [ -e "/run/home-lock/$user.locking" ]; then echo "home of $user is being locked: skipped"; exit 1; fi
    attrs=$(lsattr -d "$home" 2>/dev/null) || { echo "cannot read the attributes of $home: skipped"; exit 1; }
    case ''${attrs%% *} in *E*) ;; *) exit 0 ;; esac
    st=$(fscrypt status "$home" 2>/dev/null | sed -n 's/^Unlocked: //p')
    [ "$st" = Yes ] && exit 0
    echo "home of $user is locked (fscrypt Unlocked: ''${st:-?}): skipped"; exit 1
  '';
}
