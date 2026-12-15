# win11-vmctl (AINF-717): drive the win11 test guest as root with no password, and nothing else of libvirt.
# Since AINF-708 qemu:///system read-write costs an admin password (libvirtPolkitAuth); this wrapper connects as root,
# so it never reaches polkit, and virt-manager / plain `virsh -c qemu:///system` still ask. Domain fixed; every
# argument is validated and rebuilt (ints, KEY_ names, fixed HMP/QMP text): no caller text reaches virsh or the monitor.
# What it still gives any akunito process: typing/clicking into the guest and reading its screen (Diego accepted, AINF-717).
#
#   sudo -n win11-vmctl send-key KEY_LEFTMETA KEY_R      1-8 linux key names, pressed together then released
#   sudo -n win11-vmctl abs X Y                          usb-tablet absolute move, 0-32767 each (QMP input-send-event)
#   sudo -n win11-vmctl button 0|1|2|4                   HMP mouse_button mask (QMP btn events never reach this guest, measured 2026-10-16)
#   sudo -n win11-vmctl screenshot > f                   image bytes to stdout (PPM or PNG, as libvirt gives it; type on stderr)
#   sudo -n win11-vmctl start|shutdown|reboot|destroy|status
#
# Flag: win11VmctlEnable (needs virtualizationEnable).
{ config, lib, pkgs, userSettings, ... }:

let
  virsh = "${config.virtualisation.libvirtd.package}/bin/virsh";
  vmctl = pkgs.writeTextFile {
    name = "win11-vmctl";
    executable = true;
    destination = "/bin/win11-vmctl";
    # -I: no PYTHON* variables, no user site, no script directory on sys.path
    text = ''
      #!${pkgs.python3}/bin/python3 -I
      import json, os, re, shutil, subprocess, sys, tempfile

      DOM = "win11"
      VIRSH = "${virsh}"
      # sudo keeps the caller's PATH and SSH_AUTH_SOCK; virsh gets none of the caller's environment
      ENV = {"PATH": "/var/empty", "HOME": "/root", "LANG": "C"}
      # \Z, not $: $ also matches before a trailing newline
      KEY = re.compile(r"KEY_[A-Z0-9_]{1,24}\Z", re.ASCII)
      NUM = re.compile(r"[0-9]{1,5}\Z", re.ASCII)
      USAGE = ("usage: win11-vmctl send-key KEY_X [KEY_Y...] (<=8) | abs X Y (0-32767) | button 0|1|2|4\n"
               "       | screenshot (to stdout) | start | shutdown | reboot | destroy | status\n")

      def die(msg, rc=2):
          sys.stderr.write("win11-vmctl: %s\n" % msg)
          sys.exit(rc)

      def virsh(*args, out=None):
          return subprocess.run([VIRSH, "-q", "-c", "qemu:///system", *args], env=ENV,
                                stdin=subprocess.DEVNULL, stdout=out).returncode

      def num(s, hi):
          if not NUM.match(s) or int(s) > hi:
              die("not an integer 0-%d: %r" % (hi, s))
          return int(s)

      def screenshot():
          if sys.stdout.isatty():
              die("screenshot writes image bytes: redirect stdout to a file or a pipe")
          d = tempfile.mkdtemp(prefix="win11-vmctl.", dir="/run")  # root-only tmpfs, 0700, fresh name
          try:
              f = os.path.join(d, "shot")
              p = subprocess.run([VIRSH, "-c", "qemu:///system", "screenshot", DOM, f], env=ENV,
                                 stdin=subprocess.DEVNULL, capture_output=True, text=True)
              if p.returncode != 0:
                  sys.stderr.write(p.stderr)
                  return p.returncode
              sys.stderr.write(p.stdout)  # "Screenshot saved to ..., with type of image/..."
              with open(f, "rb") as fh:
                  shutil.copyfileobj(fh, sys.stdout.buffer)
              sys.stdout.buffer.flush()
              return 0
          finally:
              shutil.rmtree(d, ignore_errors=True)

      def main(a):
          if os.geteuid() != 0:
              die("run it through sudo -n")
          if not a:
              sys.stderr.write(USAGE); return 2
          v, r = a[0], a[1:]
          if v == "send-key":
              if not 1 <= len(r) <= 8 or not all(KEY.match(k) for k in r):
                  die("send-key takes 1-8 names KEY_[A-Z0-9_]")
              return virsh("send-key", DOM, "--codeset", "linux", *r)
          if v == "abs":
              if len(r) != 2:
                  die("abs X Y")
              x, y = num(r[0], 32767), num(r[1], 32767)
              cmd = {"execute": "input-send-event", "arguments": {"events": [
                  {"type": "abs", "data": {"axis": "x", "value": x}},
                  {"type": "abs", "data": {"axis": "y", "value": y}}]}}
              return virsh("qemu-monitor-command", DOM, json.dumps(cmd), out=subprocess.DEVNULL)
          if v == "button":
              if len(r) != 1 or r[0] not in ("0", "1", "2", "4"):
                  die("button 0|1|2|4 (none, left, middle, right)")
              return virsh("qemu-monitor-command", DOM, "--hmp", "mouse_button %d" % int(r[0]), out=subprocess.DEVNULL)
          if r:
              die("%s takes no arguments" % v)
          if v == "screenshot":
              return screenshot()
          if v == "start":
              return virsh("start", DOM)
          if v in ("shutdown", "reboot"):
              # the guest agent if it answers, ACPI otherwise
              return virsh(v, DOM, "--mode", "agent,acpi")
          if v == "destroy":
              return virsh("destroy", DOM)
          if v == "status":
              return virsh("domstate", DOM, "--reason")
          sys.stderr.write(USAGE)
          return 2

      sys.exit(main(sys.argv[1:]))
    '';
  };
in
{
  assertions = [{
    assertion = userSettings.virtualizationEnable or false;
    message = "win11VmctlEnable needs virtualizationEnable (libvirtd)";
  }];

  environment.systemPackages = [ vmctl ];

  # Both paths: a store-path rule does not match `sudo win11-vmctl` through /run/current-system/sw/bin (measured
  # 2026-12-14, sudo 1.9.17p2); /run/current-system is root's, so the second names the same file and is no wider.
  security.sudo.extraRules = [{
    users = [ userSettings.username ];
    commands = map (c: { command = c; options = [ "NOPASSWD" ]; })
      [ "${vmctl}/bin/win11-vmctl" "/run/current-system/sw/bin/win11-vmctl" ];
  }];
}
