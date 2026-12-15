{ pkgs, ... }:

# AINF-610: Plasma panel widget for system/wm/keyd.nix's per-session Caps Lock (keydCapsPerSession).
# Shows the real state from the root-written /run/keyd-caps/state ("<on|off> <session>") and flips it for
# the current session with `systemctl start keyd-caps@on|off.service` (polkit allows exactly those two
# units to keydCapsToggleUsers). The automatic rule applies again at the next session switch.
# Not placed on the panel declaratively (no plasma-manager here): add it once by hand.
# Shipped as ONE store package in home.packages (~/.nix-profile/share is in plasmashell's XDG_DATA_DIRS),
# never as xdg.dataFile: Plasma 6.6.6's KPackage resolves symlinks and refuses a file that points outside
# the package dir ("Path traversal attempt detected" → "package … does not exist", DESK_A 2026-11-30), and
# xdg.dataFile links every file to its own store path. Both files must sit in the same store directory.
let
  id = "org.akunito.keydcaps";
  metadata = pkgs.writeText "keydcaps-metadata.json" (builtins.toJSON {
    KPlugin = {
      Id = id;
      Name = "Caps Lock: Hyper";
      Description = "Caps Lock as Hyper (hold) / Esc (tap) for this session, or normal Caps Lock";
      Icon = "input-keyboard";
      Category = "System Information";
      Version = "1";
      License = "MIT";
      Authors = [ { Name = "akunito"; } ];
    };
    KPackageStructure = "Plasma/Applet";
    X-Plasma-API-Minimum-Version = "6.0";
  });

  qml = pkgs.writeText "keydcaps-main.qml" ''
    import QtQuick
    import QtQuick.Layouts
    import org.kde.plasma.plasmoid
    import org.kde.plasma.core as PlasmaCore
    import org.kde.plasma.plasma5support as P5Support
    import org.kde.kirigami as Kirigami

    // Sized like plasma-desktop 6.6.6's showdesktop applet: the root is the full representation and carries
    // the Layout hints. A bare compactRepresentation MouseArea has no implicit size: in a panel it got 0 px
    // (invisible, unclickable) on DESK_A 2026-11-30.
    PlasmoidItem {
        id: root
        // "on", "off", "error" (keyd did not take the last bind), or "?" (no state: feature off or keyd-caps not run).
        property string mode: "?"
        property bool busy: false
        // KEYD_CAPS_STATE only redirects the read for the nested-panel test; the root service writes /run/keyd-caps/state.
        readonly property string readCmd: "cat \"''${KEYD_CAPS_STATE:-/run/keyd-caps/state}\""
        function parse(out) {
            const w = String(out || "").trim().split(" ")[0];
            return (w === "on" || w === "off" || w === "error") ? w : "?";
        }
        readonly property string target: mode === "off" ? "on" : "off"

        preferredRepresentation: fullRepresentation
        Plasmoid.backgroundHints: PlasmaCore.Types.NoBackground
        Plasmoid.icon: "input-keyboard"
        Plasmoid.title: "Caps Lock"
        Plasmoid.onActivated: switchTo(target)

        Layout.minimumWidth: Kirigami.Units.iconSizes.medium
        Layout.minimumHeight: Kirigami.Units.iconSizes.medium
        Layout.preferredWidth: Layout.minimumWidth
        Layout.preferredHeight: Layout.minimumHeight
        Layout.maximumWidth: Layout.minimumWidth
        Layout.maximumHeight: Layout.minimumHeight

        toolTipMainText: mode === "on" ? "Caps Lock: Hyper (hold) / Esc (tap)" : mode === "off" ? "Caps Lock: normal"
            : mode === "error" ? "Caps Lock: keyd did not respond" : "Caps Lock: unknown"
        toolTipSubText: mode === "?" ? "keyd-caps has no state for this session"
            : mode === "on" ? "Click to switch to normal Caps Lock (this session)"
            : "Click to switch to Hyper / Esc (this session)"

        Plasmoid.contextualActions: [
            PlasmaCore.Action {
                text: "Switch to Hyper / Esc"
                icon.name: "input-keyboard"
                visible: root.mode === "off"
                onTriggered: root.switchTo("on")
            },
            PlasmaCore.Action {
                text: "Switch to normal Caps Lock"
                icon.name: "input-keyboard"
                visible: root.mode === "on" || root.mode === "error"
                onTriggered: root.switchTo("off")
            }
        ]

        function switchTo(m) {
            if (root.mode === "?" || root.busy) return;
            root.busy = true;
            // keyd-caps@ is a oneshot, so `systemctl start` returns once the state is written; the same command then
            // prints it. Re-connecting `poll` instead only replays the engine's cached reply (measured in the
            // nested-panel test: the old state came back, the new one only at the next 5 s tick).
            toggle.connectSource("systemctl start keyd-caps@" + m + ".service; " + root.readCmd);
        }

        // The state only changes by a click here (the toggle reads it back at once) or while this session is not the active
        // one (user switch), so 5 s staleness after switching back is the whole cost of polling: one short `cat`.
        P5Support.DataSource {
            id: poll
            engine: "executable"
            connectedSources: [root.readCmd]
            interval: 5000
            onNewData: (source, data) => root.mode = root.parse(data["stdout"])
        }
        // Separate source with no interval: the poll must never re-run a slow `systemctl start`.
        P5Support.DataSource {
            id: toggle
            engine: "executable"
            interval: 0
            onNewData: (source, data) => {
                disconnectSource(source);
                root.busy = false;
                root.mode = root.parse(data["stdout"]);
            }
        }

        MouseArea {
            id: mouse
            anchors.fill: parent
            hoverEnabled: true
            acceptedButtons: Qt.LeftButton
            onClicked: Plasmoid.activated()

            // "on": a filled highlight badge with "H"; "off": an outlined badge with "A" in the text colour.
            // Theme colours only, so it reads in light and dark schemes.
            Rectangle {
                anchors.centerIn: parent
                // 1 px margin: DESK_A's panels are 28 px thick (22 px applet height), smallSpacing margins left a 14 px badge.
                width: Math.min(parent.width, parent.height) - 2
                height: width
                radius: Kirigami.Units.cornerRadius
                color: root.mode === "on" ? Kirigami.Theme.highlightColor
                     : mouse.containsMouse ? Qt.alpha(Kirigami.Theme.highlightColor, 0.25) : "transparent"
                border.width: root.mode === "on" ? 0 : 2
                border.color: root.mode === "error" ? Kirigami.Theme.negativeTextColor : Kirigami.Theme.textColor
                opacity: root.busy ? 0.5 : 1.0

                Text {
                    anchors.centerIn: parent
                    text: root.mode === "on" ? "H" : root.mode === "off" ? "A" : root.mode === "error" ? "!" : "?"
                    font.bold: true
                    font.pixelSize: Math.round(parent.height * 0.62)
                    color: root.mode === "on" ? Kirigami.Theme.highlightedTextColor
                         : root.mode === "error" ? Kirigami.Theme.negativeTextColor : Kirigami.Theme.textColor
                }
            }
        }
    }
  '';

  applet = pkgs.runCommand "plasma-applet-keydcaps" { } ''
    d=$out/share/plasma/plasmoids/${id}
    mkdir -p $d/contents/ui
    cp ${metadata} $d/metadata.json
    cp ${qml} $d/contents/ui/main.qml
  '';
in
{
  home.packages = [ applet ];
}
