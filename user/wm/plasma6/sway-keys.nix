{ config, lib, pkgs, userSettings, ... }:

# AINF-610: Sway muscle memory in Plasma 6 (flag plasmaSwayKeysEnable, HM only).
# Caps Lock = Hyper (Ctrl+Alt+Meta) comes from keyd (system/wm/keyd.nix): system-wide by default, or per
# seat0 session with keydCapsPerSession (DESK_A: akunito's sessions): nothing to do here.
# App toggles: a KWin script reading the same shortcut table as Sway (user/wm/sway/apps/common.json). Window/system keys: Hyper added next to Plasma's defaults.
# Every activation sets these keys (declarative: a rebind in System Settings is undone by the next switch).
# kglobalacceld 6.6.6 (inside kwin_wayland) rewrites every component group of kglobalshortcutsrc from its
# in-memory map (deleteGroup + rewrite, 500 ms after any change), so a file edit made during a session is
# reverted by the next such write and the revert then survives re-login. Hence: write the file (read at
# the next login) AND, when a session is running, push the same keys over D-Bus (setForeignShortcutKeys),
# which makes kglobalacceld's own write agree. The 10 desktops still need a re-login.
let
  pluginId = "sway-app-toggle";

  # Sway-only tools in common.json: not installed under Plasma.
  swayOnly = [ "waypaper" "nwg-displays" "nwg-look" ];

  hyperToQt = keys:
    let
      parts = lib.splitString "+" keys;
      key = lib.last parts;
      mods = lib.init parts;
      modOf = m: if m == "Hyper" then "Meta+Ctrl+Alt" else m;
      keyOf = k: if builtins.stringLength k == 1 then lib.toUpper k else k;
    in
    lib.concatStringsSep "+" ((map modOf mods) ++ [ (keyOf key) ]);

  idOf = s: lib.concatStrings (map (c: if builtins.match "[a-z0-9]" c != null then c else "-")
    (lib.stringToCharacters (lib.toLower s)));

  swayShortcuts = (builtins.fromJSON (builtins.readFile ../sway/apps/common.json)).shortcuts;
  apps = map (s: {
    id = idOf s.name;
    inherit (s) name command;
    keys = hyperToQt s.keys;
    title = lib.hasPrefix "title:" s.app_id;
    match = if lib.hasPrefix "title:" s.app_id then lib.removePrefix "title:" s.app_id else lib.toLower s.app_id;
  }) (builtins.filter (s: s.kind == "app" && (s.enabled or true) && lib.hasPrefix "Hyper+" s.keys
    && !(builtins.elem s.app_id swayOnly)) swayShortcuts);

  appsJs = builtins.toJSON (map (a: { inherit (a) id name keys match title; }) apps);

  # Same commands as Sway. A transient unit per launch (not the app inside the template unit): the
  # template is a oneshot that ends at once, so a later press can launch again (Telegram/Spotify
  # closed to the tray re-show their window when started a second time). ExitType=cgroup: launchers
  # that fork and exit (code, obsidian wrappers) are not killed with their main PID.
  launcher = pkgs.writeShellScript "sway-app-toggle-launch" ''
    case "$1" in
    ${lib.concatMapStrings (a: "  ${a.id}) set -- ${lib.escapeShellArgs (builtins.filter (w: w != "") (lib.splitString " " a.command))} ;;\n") apps}  *) echo "unknown app id: $1" >&2; exit 2 ;;
    esac
    # The KWin script drops presses for 20 s after a launch: say why nothing opened.
    bin=$(command -v "$1") || { echo "not installed: $1" >&2; ${pkgs.libnotify}/bin/notify-send -a "App toggle" "Not installed: $1" || true; exit 127; }
    shift
    exec ${pkgs.systemd}/bin/systemd-run --user --collect --quiet --slice=app.slice -p ExitType=cgroup -- "$bin" "$@"
  '';

  hyper = k: "Meta+Ctrl+Alt+${k}";
  # [group, key, defaults (live 6.6.6 values), friendly, added keys]. Shifted symbols are stored as the
  # shifted keysym without Shift (Plasma's own "Meta+~"), so Hyper+Shift+minus is "_", Hyper+colon is ":".
  native = [
    [ "kwin" "Window Close" "Alt+F4" "Close Window" [ (hyper "Esc") ] ]
    [ "kwin" "Window Fullscreen" "" "Make Window Fullscreen" [ (hyper "F") (hyper "Shift+G") ] ]
    [ "kwin" "Window Maximize" "Meta+PgUp" "Maximize Window" [ (hyper "Shift+F") ] ]
    [ "kwin" "Window Above Other Windows" "" "Keep Window Above Others" [ (hyper "Shift+S") ] ]
    [ "kwin" "Window Minimize" "Meta+PgDown" "Minimize Window" [ (hyper "_") ] ]
    [ "kwin" "Switch Window Left" "Meta+Alt+Left" "Switch to Window to the Left" [ (hyper "H") ] ]
    [ "kwin" "Switch Window Down" "Meta+Alt+Down" "Switch to Window Below" [ (hyper "J") ] ]
    [ "kwin" "Switch Window Up" "Meta+Alt+Up" "Switch to Window Above" [ (hyper "K") ] ]
    [ "kwin" "Switch Window Right" "Meta+Alt+Right" "Switch to Window to the Right" [ (hyper ";") ] ]
    [ "kwin" "Window Quick Tile Left" "Meta+Left" "Quick Tile Window to the Left" [ (hyper "Shift+J") ] ]
    [ "kwin" "Window Quick Tile Bottom" "Meta+Down" "Quick Tile Window to the Bottom" [ (hyper "Shift+K") ] ]
    [ "kwin" "Window Quick Tile Top" "Meta+Up" "Quick Tile Window to the Top" [ (hyper "Shift+L") ] ]
    [ "kwin" "Window Quick Tile Right" "Meta+Right" "Quick Tile Window to the Right" [ (hyper ":") ] ]
    [ "kwin" "Window Shrink Horizontal" "" "Shrink Window Horizontally" [ (hyper "Shift+U") ] ]
    [ "kwin" "Window Grow Horizontal" "" "Expand Window Horizontally" [ (hyper "Shift+P") ] ]
    [ "kwin" "Window Grow Vertical" "" "Expand Window Vertically" [ (hyper "Shift+I") ] ]
    [ "kwin" "Window Shrink Vertical" "" "Shrink Window Vertically" [ (hyper "Shift+O") ] ]
    [ "kwin" "Switch to Screen to the Left" "" "Switch to Screen to the Left" [ (hyper "Left") ] ]
    [ "kwin" "Switch to Screen to the Right" "" "Switch to Screen to the Right" [ (hyper "Right") ] ]
    [ "kwin" "Switch to Screen Above" "" "Switch to Screen Above" [ (hyper "Up") ] ]
    [ "kwin" "Switch to Screen Below" "" "Switch to Screen Below" [ (hyper "Down") ] ]
    [ "kwin" "Window One Screen to the Left" "" "Move Window One Screen to the Left" [ (hyper "Shift+Left") ] ]
    [ "kwin" "Window One Screen to the Right" "" "Move Window One Screen to the Right" [ (hyper "Shift+Right") ] ]
    [ "kwin" "Switch to Previous Desktop" "" "Switch to Previous Desktop" [ (hyper "Q") ] ]
    [ "kwin" "Switch to Next Desktop" "" "Switch to Next Desktop" [ (hyper "W") ] ]
    [ "kwin" "Window to Previous Desktop" "" "Window to Previous Desktop" [ (hyper "Shift+Q") ] ]
    [ "kwin" "Window to Next Desktop" "" "Window to Next Desktop" [ (hyper "Shift+W") ] ]
    [ "kwin" "Overview" "Meta+W" "Toggle Overview" [ (hyper "Tab") ] ]
    [ "ksmserver" "Log Out" "Ctrl+Alt+Del" "Show Logout Screen" [ (hyper "Shift+Backspace") (hyper "Shift+End") ] ]
    [ "KDE Keyboard Layout Switcher" "Switch to Next Keyboard Layout" "Meta+Alt+K" "" [ (hyper "Return") ] ]
    [ "plasmashell" "show-on-mouse-pos" "Meta+V" "Show Clipboard Items at Mouse Position" [ (hyper "Shift+V") ] ]
    [ "kmix" "mic_mute" "Microphone Mute\tMeta+Volume Mute" "Mute Microphone" [ (hyper "Shift+F12") ] ]
  ]
  # Hyper+1..0 / Hyper+Shift+1..0 (US shifted symbols). Desktops 1-4 keep Plasma's Meta+F/Ctrl+F defaults.
  ++ lib.imap1 (n: k: [ "kwin" "Switch to Desktop ${toString n}"
      (if n <= 4 then "Meta+F${toString n}\tCtrl+F${toString n}" else "") "Switch to Desktop ${toString n}" [ (hyper k) ] ])
    [ "1" "2" "3" "4" "5" "6" "7" "8" "9" "0" ]
  ++ lib.imap1 (n: k: [ "kwin" "Window to Desktop ${toString n}" "" "Window to Desktop ${toString n}" [ (hyper k) ] ])
    [ "!" "@" "#" "$" "%" "^" "&" "*" "(" ")" ];

  # [services][<desktop file>]: plain key list (no default/friendly triple). Defaults from the 6.6.6 desktop files.
  services = [
    [ "org.kde.krunner.desktop" "_launch" "Alt+Space\tAlt+F2\tSearch" [ (hyper "Space") ] ]
    # Emojier's own default already holds Meta+Ctrl+Alt+Shift+Space (= Hyper+Shift+Space).
    [ "org.kde.plasma.emojier.desktop" "_launch" "Meta+.\tMeta+Ctrl+Alt+Shift+Space" [ (hyper ".") ] ]
    [ "org.kde.spectacle.desktop" "FullScreenScreenShot" "Shift+Print" [ (hyper "Shift+X") ] ]
    [ "org.kde.spectacle.desktop" "RectangularRegionScreenShot" "Meta+Shift+Print" [ (hyper "Shift+C") ] ]
  ];

  joinKeys = defaults: added: lib.concatStringsSep "\t" ((lib.optional (defaults != "") defaults) ++ added);
  kw = "${pkgs.kdePackages.kconfig}/bin/kwriteconfig6";
  kr = "${pkgs.kdePackages.kconfig}/bin/kreadconfig6";

  # 10 desktops like Sway's 10 workspaces, in one row (Sway's are linear). KWin 6.6.6 load() generates a
  # fresh uuid for every missing Id_N and does not save it, so desktops 2-10 would change id at each login
  # (orphaning [Tiling][<id>] and per-desktop activity data): fixed ids, written only where none is stored.
  # Id_1 is the one Plasma created; never touched.
  desktopIds = [ "481caf0c-bc34-4832-a5db-fa6b8a864c5d" "a3aff4ac-8c88-4c5d-91a1-14de97ebaf9a"
    "b9cb32fd-1ce5-4344-bf3e-39539d066005" "86746075-a4f0-4f1d-a15d-b75f3431466d" "fdac5bee-71b2-482d-948b-ecc9ceda21b0"
    "5a1c899f-7cf2-4853-85ca-afaccc3fd62b" "b325318d-44c4-4896-9e79-68e4e4920a40" "5067c790-fef3-41d2-b9dd-91aa2694ad9b"
    "3deec702-6d98-4e72-a25a-eda8cf1c9eb7" ];
  desktops = lib.concatStrings (lib.imap1 (i: id: let n = toString (i + 1); in ''
    [ -n "$(${kr} --file kwinrc --group Desktops --key Id_${n})" ] || run ${kw} --file kwinrc --group Desktops --key Id_${n} ${id} || warnEcho "plasmaSwayKeys: kwriteconfig6 failed: kwinrc Id_${n}"
  '') desktopIds);
  wr = file: groups: key: value:
    "run ${kw} --file ${file} ${lib.concatMapStringsSep " " (g: "--group ${lib.escapeShellArg g}") groups} --key ${lib.escapeShellArg key} ${lib.escapeShellArg value}"
    + " || warnEcho ${lib.escapeShellArg "plasmaSwayKeys: kwriteconfig6 failed: ${file} ${key}"}\n";

  # Qt key codes (QKeySequence::toCombined) for the D-Bus push. Checked against kglobalacceld's own
  # replies on DESK_A 2026-11-30: Alt+F4 = 150994995, Meta+Volume Mute = 285212785, Search = 16777362.
  qtMods = { Shift = 33554432; Ctrl = 67108864; Alt = 134217728; Meta = 268435456; };
  qtNamed = {
    Esc = 16777216; Tab = 16777217; Backspace = 16777219; Return = 16777220; Del = 16777223; Print = 16777225;
    End = 16777233; Left = 16777234; Up = 16777235; Right = 16777236; Down = 16777237; PgUp = 16777238;
    PgDown = 16777239; Space = 32; "Volume Mute" = 16777329; "Microphone Mute" = 16777491; Search = 16777362;
  } // lib.listToAttrs (map (n: lib.nameValuePair "F${toString n}" (16777263 + n)) (lib.range 1 12));
  seqCode = s:
    let
      parts = lib.splitString "+" s;
      key = lib.last parts;
      code = qtNamed.${key} or (if builtins.stringLength key == 1 then lib.strings.charToInt (lib.toUpper key)
        else throw "sway-keys.nix: no Qt code for key '${key}' in '${s}'");
    in
    lib.foldl' (acc: m: acc + qtMods.${m}) code (lib.init parts);
  # busctl words for a(ai) (QKeySequence = 4 ints) and the matching shortcutKeys reply.
  aai = keys: let codes = map seqCode (lib.splitString "\t" keys); in
    lib.concatStringsSep " " ([ (toString (builtins.length codes)) ] ++ map (c: "4 ${toString c} 0 0 0") codes);
  push = verify: comp: action: keys:
    "push ${lib.escapeShellArg comp} ${lib.escapeShellArg action} ${lib.escapeShellArg (if verify then "a(ai) ${aai keys}" else "")} ${aai keys}\n";

  pushes = lib.concatStrings (
    (map (e: push true (builtins.elemAt e 0) (builtins.elemAt e 1) (joinKeys (builtins.elemAt e 2) (builtins.elemAt e 4))) native)
    ++ (map (e: push true (builtins.elemAt e 0) (builtins.elemAt e 1) (joinKeys (builtins.elemAt e 2) (builtins.elemAt e 3))) services)
    # An app new in common.json has no action until the script reload registers it (with these keys):
    # push() skips the readback for an absent action ("a(ai) 0") only for these.
    ++ (map (a: push true "kwin" "SwayAppToggle ${a.id}" a.keys) apps));

  writes = lib.concatStrings (
    (map (e: let g = builtins.elemAt e 0; k = builtins.elemAt e 1; d = builtins.elemAt e 2; f = builtins.elemAt e 3; add = builtins.elemAt e 4;
      in wr "kglobalshortcutsrc" [ g ] k "${joinKeys d add},${d},${f}") native)
    ++ (map (e: wr "kglobalshortcutsrc" [ "services" (builtins.elemAt e 0) ] (builtins.elemAt e 1)
      (joinKeys (builtins.elemAt e 2) (builtins.elemAt e 3))) services)
    ++ (map (a: wr "kglobalshortcutsrc" [ "kwin" ] "SwayAppToggle ${a.id}" "${a.keys},${a.keys},App toggle: ${a.name}") apps)
    ++ [
      (wr "kwinrc" [ "Plugins" ] "${pluginId}Enabled" "true")
      desktops
      (wr "kwinrc" [ "Desktops" ] "Number" "10")
      (wr "kwinrc" [ "Desktops" ] "Rows" "1")
      # AINF-618: Alt + left drag moves, Alt + right drag resizes (KWin default modifier is Meta).
      (wr "kwinrc" [ "MouseBindings" ] "CommandAllKey" "Alt")
      (wr "kwinrc" [ "MouseBindings" ] "CommandAll1" "Move")
      (wr "kwinrc" [ "MouseBindings" ] "CommandAll3" "Resize")
    ]);
in
{
  xdg.dataFile."kwin/scripts/${pluginId}/metadata.json".text = builtins.toJSON {
    KPlugin = {
      Id = pluginId;
      Name = "Sway app toggle";
      Description = "Hyper+key: launch, focus, cycle or minimize an app (AINF-610)";
      Version = "1";
      License = "MIT";
      EnabledByDefault = false;
    };
    X-Plasma-API = "javascript";
    X-Plasma-MainScript = "code/main.js";
    KPackageStructure = "KWin/Script";
  };
  xdg.dataFile."kwin/scripts/${pluginId}/contents/code/main.js".text =
    "\"use strict\";\nvar APPS = ${appsJs};\n" + builtins.readFile ./sway-app-toggle.js;

  systemd.user.services."sway-app-toggle@" = {
    Unit.Description = "Launch app %i for the KWin sway-app-toggle script";
    Service = {
      Type = "oneshot";
      ExecStart = "${launcher} %i";
    };
  };

  home.activation.plasmaSwayKeys = lib.hm.dag.entryAfter [ "linkGeneration" ] (writes + ''
    # Running session: push the keys into kglobalacceld (see the header), then reload the script (KWin
    # skips an already loaded script on reconfigure). Subshell: the bus address stays out of later entries.
    # Always the socket tested here, never an inherited DBUS_SESSION_BUS_ADDRESS.
    # A frozen KWin that still owns the names would cost 3 s per call (~74 calls): the first failed call
    # stops the block, and every call checks a 30 s budget (worst case ~36 s: the two `busctl status` probes).
    if [ -S "/run/user/$(id -u)/bus" ]; then (
      DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u)/bus"
      export DBUS_SESSION_BUS_ADDRESS
      bc="${pkgs.systemd}/bin/busctl --user --timeout=3"
      end=$((SECONDS + 30)) dead=
      # Warnings go to stderr: callers send stdout (the reply) to /dev/null. callr keeps the reply in $reply
      # (not $(call …): a subshell could not set dead).
      budget() { [ -n "$dead" ] || warnEcho "plasmaSwayKeys: 30 s D-Bus budget used up; rest skipped, keys apply at next login" >&2; dead=1; }
      fail() { dead=1; warnEcho "plasmaSwayKeys: D-Bus call failed or timed out ($1); rest skipped, keys apply at next login" >&2; }
      # shellcheck disable=SC2329 # invoked as `run call …`
      call() {
        [ -z "$dead" ] && [ "$SECONDS" -lt "$end" ] || { budget; return 1; }
        $bc call "$@" || { fail "$2 $4"; return 1; }
      }
      callr() {
        reply=
        [ -z "$dead" ] && [ "$SECONDS" -lt "$end" ] || { budget; return 1; }
        reply=$($bc call "$@") || { fail "$2 $4"; return 1; }
      }
      if $bc status org.kde.kglobalaccel >/dev/null 2>&1; then
        declare -A comp=()
        push() {
          local c=$1 a=$2 want=$3 got; shift 3
          [ -z "$dead" ] || return 0
          run call org.kde.kglobalaccel /kglobalaccel org.kde.KGlobalAccel setForeignShortcutKeys 'asa(ai)' 4 "$c" "$a" "" "" "$@" >/dev/null || return 0
          [ -n "$want" ] && [[ ! -v DRY_RUN ]] || return 0
          # kglobalacceld loads every group of kglobalshortcutsrc at its start, so a missing component is one whose
          # group is new since this login: it is not rewritten by kglobalacceld, and the file applies at the next login.
          if [ -z "''${comp[$c]:-}" ]; then
            [ -z "$dead" ] && [ "$SECONDS" -lt "$end" ] || { budget; return 0; }
            if r=$($bc call org.kde.kglobalaccel /kglobalaccel org.kde.KGlobalAccel getComponent s "$c" 2>&1); then
              r=''${r#o \"}; comp[$c]=''${r%\"}
            elif [[ "$r" == *"doesn't exist"* ]]; then comp[$c]=-
            else fail "getComponent $c: $r"; return 0; fi
          fi
          [ "''${comp[$c]}" != - ] || return 0
          callr org.kde.kglobalaccel /kglobalaccel org.kde.KGlobalAccel shortcutKeys as 4 "$c" "$a" "" "" || return 0
          got=$reply
          # An app new in common.json has no action until the script reload registers it with these keys; an
          # existing action whose only key another action holds answers the same "a(ai) 0": that one must warn.
          if [ "$got" = "a(ai) 0" ] && [[ "$a" == "SwayAppToggle "* ]]; then
            callr org.kde.kglobalaccel "''${comp[$c]}" org.kde.kglobalaccel.Component shortcutNames s default || return 0
            [[ "$reply" == *"\"$a\""* ]] || return 0
          fi
          [ "$got" = "$want" ] || warnEcho "plasmaSwayKeys: $c / $a is [$got] in kglobalacceld, wanted [$want] (key taken by another action?)"
        }
    ${pushes}
      fi
      if [ -z "$dead" ] && $bc status org.kde.KWin >/dev/null 2>&1; then
        run call org.kde.KWin /Scripting org.kde.kwin.Scripting unloadScript s ${pluginId} >/dev/null || true
        # Scripting.start loads enabled scripts synchronously; reconfigure (kwinrc mouse bindings) is deferred by KWin.
        run call org.kde.KWin /Scripting org.kde.kwin.Scripting start >/dev/null || true
        run call org.kde.KWin /KWin org.kde.KWin reconfigure >/dev/null || true
        if [[ ! -v DRY_RUN ]] && callr org.kde.KWin /Scripting org.kde.kwin.Scripting isScriptLoaded s ${pluginId} && [ "$reply" != "b true" ]; then
          warnEcho "plasmaSwayKeys: KWin script ${pluginId} is not loaded (check journalctl --user -t kwin_wayland)"
        fi
      fi
    ) fi
  '');
}
