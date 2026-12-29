{ pkgs }:

pkgs.stdenvNoCC.mkDerivation {
  pname = "sddm-breeze-patched-theme";
  version = "1";

  dontUnpack = true;

  nativeBuildInputs = [
    pkgs.perl
  ];

  installPhase = ''
    set -euo pipefail

    mkdir -p "$out/share/sddm/themes"

    cp -R "${pkgs.kdePackages.plasma-desktop}/share/sddm/themes/breeze" \
      "$out/share/sddm/themes/breeze-patched"

    chmod -R u+w "$out/share/sddm/themes/breeze-patched"

    perl -0777 -i -pe '
      s@
(\s*Timer\s*\{\s*[\s\S]*?interval:\s*200\s*[\s\S]*?onTriggered:\s*mainStack\.forceActiveFocus\(\)\s*[\s\S]*?\}\s*)@
$1

            Timer {
                id: focusRepairTimer
                interval: 250
                repeat: false
                onTriggered: {
                    mainStack.forceActiveFocus()
                    if (userListComponent && userListComponent.mainPasswordBox) {
                        userListComponent.mainPasswordBox.forceActiveFocus()
                    }
                }
            }

            Connections {
                target: screenModel
                function onCountChanged() {
                    focusRepairTimer.restart()
                }
                function onDataChanged() {
                    focusRepairTimer.restart()
                }
                function onModelReset() {
                    focusRepairTimer.restart()
                }
                function onLayoutChanged() {
                    focusRepairTimer.restart()
                }
                function onRowsInserted() {
                    focusRepairTimer.restart()
                }
                function onRowsRemoved() {
                    focusRepairTimer.restart()
                }
            }
@s;
    ' "$out/share/sddm/themes/breeze-patched/Main.qml"
  '';
}


