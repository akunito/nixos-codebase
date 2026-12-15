# xhci-watchdog — rebind an xHCI controller the kernel declared dead.
#
# DESK 2026-10-26 13:04: the Elgato 4K X (usb 2-1, chipset controller 0000:0f:00.0, AMD 600
# Series 1022:43f7) stopped answering (UVC probe -110, then setup address -71) and took the
# controller with it: "xHCI host controller not responding, assume dead … HC died; cleaning up".
# Keychron Link, K11 Max, DeathAdder, C920 and an Xbox pad sit on the same controller. The kernel
# never recovers a dead HC: replugging and suspend(deep)/resume did NOT bring it back; unbind+bind
# of the driver on the PCI address did (everything re-enumerated in ~4 s, Elgato included).
#
# Trigger = the "HC died" kernel line: no uevent exists for a dead HC (per-device removes only,
# indistinguishable from an unplug). Read from /dev/kmsg (dmesg -w), not journalctl: survives
# journald restarts/rotation, replays the boot's ring buffer so a death before the service started
# (or during a restart gap) is still handled; /run/xhci-watchdog/last-<addr> (monotonic usec)
# skips already handled lines — /run is wiped at reboot, same as the monotonic clock.
# Driver is read from sysfs: 800-series chipsets bind xhci_pci_prom21, not xhci_hcd (kernel.nix).
# /run/xhci-watchdog/pending survives a SIGTERM between unbind and bind (deploy, restart) and is
# re-bound at start — otherwise a restart mid-reset leaves keyboard and mouse dead.
# Rate limit per controller: xhciWatchdogMaxResets per xhciWatchdogWindowSec, then it gives up
# for good (a dead HC logs nothing more; re-arm = bind by hand).
#
# Second failure mode, no "HC died" (DESK 2026-11-16 15:08, AINF-549): a failed reset of the Razer
# (1-4.3.4) left 0f:00.0's command ring desynced — "ERROR unknown event type 2" 0.55 s after the last
# reset attempt, then "ERROR mismatched command completion event" x5. Open endpoints kept streaming (Elgato), but
# enumeration, unplug teardown and suspend hung (kworkers in D state; "Freezing … wq_busy=1" twice,
# killing harmonia among others), and the reboot stalled 4m45s on keyd/ffmpeg/wireplumber until
# Ctrl+Alt+Del x8. Unbind would hang on the locks the stuck workers hold (Opus audit), so: notify
# only ("reboot"), block sleep with a logind inhibitor in the transient unit xhci-wedged, and
# shorten user@.service's stop timeout for this boot: runtime drop-in named zz-* so it sorts after
# NixOS's overrides.conf (last parsed wins), unit with DefaultDependencies=no so a shutdown does not
# stop it first and reload the 60 s back. `sudo systemctl stop xhci-wedged` after a false alarm
# undoes both; the wedged-<addr> marker then keeps that controller disarmed for the rest of the boot.
# A later "HC died" on a wedged controller is not rebound (the unbind would hang the watchdog).
# Only event types < 32 count: those are transfer/command TRB types, i.e. the event ring is out of
# sync; 32+ are real event types (37 = HC event, e.g. event ring full, often survivable). Hung-task
# lines are no trigger: they come after 122 s and stop after 10 per boot. 0 matches in the ~5 days
# of journal retained before 2026-11-16 15:08, 3 resume Reinits of 0f:00.0 included.
#
# Flags: xhciWatchdogEnable, xhciWatchdogMaxResets, xhciWatchdogWindowSec,
#        xhciWatchdogNoAutosuspendDevices ("vid:product" list whose runtime autosuspend is pinned off;
#        matched on the USB product string, udev glob and "|" alternation allowed, so a device that changes its pid by
#        link speed still matches: the Elgato 4K X is 0fd9:009b at 10 Gbps, 009c at 5 Gbps). Rules act on
#        "add" only: for an already-plugged device write power/control directly; do NOT
#        `udevadm trigger --action=add` a streaming video device (69-libmtp.rules runs mtp-probe on
#        class ef devices and sends it descriptor requests).
# Check: journalctl -u xhci-watchdog -b

{ config, lib, pkgs, systemSettings, ... }:

let
  notify = systemSettings.infraNotifyEnable or false;
  host = systemSettings.hostname;

  watchdog = pkgs.writeShellApplication {
    name = "xhci-watchdog";
    runtimeInputs = with pkgs; [ coreutils util-linux systemd libnotify ];
    text = ''
      MAX=${toString systemSettings.xhciWatchdogMaxResets}
      WINDOW=${toString systemSettings.xhciWatchdogWindowSec}
      # XHCI_WATCHDOG_STATE/_INPUT/_TEST: test hooks (state dir, kernel log file instead of dmesg, no Telegram)
      ST=''${XHCI_WATCHDOG_STATE:-/run/xhci-watchdog}
      re='^\[ *([0-9]+)\.([0-9]+)\] ([a-z0-9_]+) ([0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]): HC died'
      wre='^\[ *([0-9]+)\.([0-9]+)\] [a-z0-9_]+ ([0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]): ERROR (unknown event type ([0-9]|[12][0-9]|3[01])$|mismatched command completion event)'
      DROPIN=/run/systemd/system/user@.service.d/zz-xhci-wedged.conf

      say() {
        echo "$1"
        if [ -n "''${XHCI_WATCHDOG_TEST:-}" ]; then return 0; fi
        ${lib.optionalString notify ''/run/current-system/sw/bin/infra-notify send "<b>xhci-watchdog</b> ${host}: $1" >/dev/null 2>&1 &''}
      }

      # Critical desktop notification to every logged-in user (session bus socket in /run/user/<uid>).
      desk_notify() {
        local b uid gid
        for b in /run/user/*/bus; do
          [ -S "$b" ] || continue
          uid=$(stat -c %u "$b") || continue
          gid=$(stat -c %g "$b") || continue
          setpriv --reuid="$uid" --regid="$gid" --clear-groups \
            env DBUS_SESSION_BUS_ADDRESS="unix:path=$b" notify-send -u critical -a xhci-watchdog "$1" "$2" >/dev/null 2>&1 &
        done
      }

      # $1 = PCI address. Once per controller per boot.
      wedged() {
        local a=$1
        if [ -e "$ST/wedged-$a" ]; then return 0; fi
        say "$a command ring wedged (no HC died): USB on it is stuck until reboot; sleep blocked; reboot may stall, Ctrl+Alt+Del more than 7 times within 2 s forces it"
        desk_notify "USB atascado ($a): reinicia" "Teclado/ratón de ese controlador pueden no responder y suspender está bloqueado (si al suspender pide contraseña, cancela). Si el reinicio se queda parado: Ctrl+Alt+Del 8 veces en menos de 2 s. Falsa alarma: sudo systemctl stop xhci-wedged"
        if ! systemctl is-active -q xhci-wedged; then
          { mkdir -p "''${DROPIN%/*}" && printf '[Service]\nTimeoutStopSec=15s\n' > "$DROPIN"; } || say "$a: could not write $DROPIN"
          systemctl daemon-reload || say "$a: daemon-reload for the user@ stop-timeout drop-in failed"
          systemd-run --unit=xhci-wedged --collect --quiet -p DefaultDependencies=no \
            -p "ExecStopPost=${pkgs.coreutils}/bin/rm -f $DROPIN" -p "ExecStopPost=${pkgs.systemd}/bin/systemctl --no-block daemon-reload" \
            ${pkgs.systemd}/bin/systemd-inhibit --what=sleep --mode=block --who=xhci-watchdog --why="USB controller $a wedged, reboot" ${pkgs.coreutils}/bin/sleep infinity \
            || say "$a: could not start the sleep inhibitor (xhci-wedged)"
        fi
        : > "$ST/wedged-$a"
      }

      # $1 = PCI address, $2 = driver dir. Called inside `if`: errexit is off in here.
      reset_hc() {
        local a=$1 drv=$2
        echo "$a $drv" > "$ST/pending"
        # assumed (not measured): unbinding during the disconnect cascade after "cleaning up" can race it
        sleep 3
        [ -e "$drv/$a" ] && echo "$a" > "$drv/unbind"
        sleep 1
        echo "$a" > "$drv/bind" 2>/dev/null
        if [ ! -e "$drv/$a" ]; then
          # probe failed: reset the function (DESK reset_method = bus, bus 0f holds only 0f:00.0) and retry
          [ -e "$drv/$a" ] && echo "$a" > "$drv/unbind"
          echo 1 > "/sys/bus/pci/devices/$a/reset"
          sleep 1
          echo "$a" > "$drv/bind"
        fi
        rm -f "$ST/pending"
        [ -e "$drv/$a" ]
      }

      if [ -s "$ST/pending" ]; then
        read -r pa pdrv < "$ST/pending"
        if [ ! -e "$pdrv/$pa" ]; then
          echo "$pa" > "$pdrv/bind" || true
          say "$pa left unbound by an interrupted reset, rebound at start"
        fi
        rm -f "$ST/pending"
      fi

      if [ -n "''${XHCI_WATCHDOG_INPUT:-}" ]; then src=(cat "$XHCI_WATCHDOG_INPUT"); else src=(dmesg --kernel --follow --color=never); fi
      while IFS= read -r line; do
        if [[ $line =~ $wre ]]; then
          ts=$(( 10#''${BASH_REMATCH[1]} * 1000000 + 10#''${BASH_REMATCH[2]} ))
          a=''${BASH_REMATCH[3]}
          last=0; [ -s "$ST/lastw-$a" ] && last=$(< "$ST/lastw-$a")
          (( ts > last )) || continue
          echo "$ts" > "$ST/lastw-$a"
          wedged "$a"
          continue
        fi
        [[ $line =~ $re ]] || continue
        ts=$(( 10#''${BASH_REMATCH[1]} * 1000000 + 10#''${BASH_REMATCH[2]} ))
        name=''${BASH_REMATCH[3]}
        a=''${BASH_REMATCH[4]}
        last=0; [ -s "$ST/last-$a" ] && last=$(< "$ST/last-$a")
        (( ts > last )) || continue
        echo "$ts" > "$ST/last-$a"

        if [ -e "$ST/wedged-$a" ]; then
          say "$a HC died after a command-ring wedge: not rebinding (the unbind would hang on the stuck workers), reboot"
          continue
        fi
        drv=$(readlink -e "/sys/bus/pci/devices/$a/driver" 2>/dev/null) || drv=""
        [ -n "$drv" ] || drv=/sys/bus/pci/drivers/$name

        now=$(date +%s); kept=""; n=0
        if [ -s "$ST/hist-$a" ]; then
          for t in $(< "$ST/hist-$a"); do
            if (( now - t < WINDOW )); then kept+="$t "; n=$((n + 1)); fi
          done
        fi
        if (( n >= MAX )); then
          echo "$kept" > "$ST/hist-$a"
          say "$a HC died again: $n resets in ''${WINDOW}s already, giving up until reboot or a manual: echo $a > $drv/bind"
          continue
        fi
        echo "$kept$now" > "$ST/hist-$a"
        if reset_hc "$a" "$drv"; then
          say "$a HC died, controller rebound (reset $((n + 1))/$MAX in ''${WINDOW}s)"
        else
          say "$a HC died, rebind FAILED (unbind/bind and function reset)"
        fi
      done < <("''${src[@]}")
    '';
  };
in
{
  services.udev.extraRules = lib.concatMapStrings (d:
    let m = builtins.match "([0-9a-f]{4}):([^\"\n\\]+)" d; in
    assert lib.assertMsg (m != null) "xhciWatchdogNoAutosuspendDevices: '${d}' is not \"vid:product\" (no quote, backslash or newline: they would break the udev line)";
    ''
      ACTION=="add", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="${builtins.elemAt m 0}", ATTR{product}=="${builtins.elemAt m 1}", TEST=="power/control", ATTR{power/control}="on"
    '') systemSettings.xhciWatchdogNoAutosuspendDevices;

  systemd.services.xhci-watchdog = {
    description = "Rebind xHCI controllers the kernel declares dead (HC died), flag wedged ones";
    wantedBy = [ "multi-user.target" ];
    # a restart only re-reads the ring buffer; never cut a reset in half on a deploy
    restartIfChanged = false;
    serviceConfig = {
      ExecStart = "${watchdog}/bin/xhci-watchdog";
      Restart = "always";
      RestartSec = 5;
      TimeoutStopSec = 15;
      Nice = 10;
      RuntimeDirectory = "xhci-watchdog";
      RuntimeDirectoryPreserve = "yes";
      # writes /sys/bus/pci/*: ProtectKernelTunables would make /sys read-only
      ProtectSystem = "strict";
      ReadWritePaths = [ "/run/systemd/system" ]; # runtime user@ drop-in while wedged
      # read-only, not true: true hides /run/user, and desk_notify connects to the session bus sockets there
      ProtectHome = "read-only";
      PrivateTmp = true;
      NoNewPrivileges = true;
    };
  };
}
