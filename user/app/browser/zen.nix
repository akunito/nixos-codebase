{ config, lib, pkgs, inputs, userSettings, ... }:

let
  sineEnabled = userSettings.zenSineEnable or false;

  profileDir = userSettings.zenProfileDir or "default";

  accelKey = if pkgs.stdenv.hostPlatform.isDarwin then "⌘" else "Ctrl";
  altKey = if pkgs.stdenv.hostPlatform.isDarwin then "⌥" else "Alt";

  shortcutLabels = builtins.toJSON {
    "disabled" = "Disabled";
    "accel" = "${accelKey} + 1…0";
    "accel+alt" = "${accelKey} + ${altKey} + 1…0";
    "accel+shift" = "${accelKey} + Shift + 1…0";
    "alt" = "${altKey} + 1…0";
    "alt+shift" = "${altKey} + Shift + 1…0";
  };

  webPanelsMod = pkgs.runCommand "sine-web-panels" {
    nativeBuildInputs = [ pkgs.jq ];
  } ''
    mkdir -p $out
    cp -r ${inputs.sine-web-panels}/theme.json \
          ${inputs.sine-web-panels}/preferences.json \
          ${inputs.sine-web-panels}/scripts \
          ${inputs.sine-web-panels}/assets \
          $out/
    chmod -R u+w $out
    rm -rf $out/scripts/tests

    jq --argjson labels ${lib.escapeShellArg shortcutLabels} '
      map(
        if .property == "sine.web-panels.shortcut-modifier"
        then .options |= map(.label = ($labels[.value] // .label))
        else . end
      )
    ' $out/preferences.json > $out/preferences.json.tmp
    mv $out/preferences.json.tmp $out/preferences.json
  '';

  isDefaultBrowser = userSettings.zenIsDefaultBrowser or false;
  zenExe = "${config.home.profileDirectory}/bin/zen-beta";

  externalLinksInTabs = userSettings.zenExternalLinksInTabs or false;

  modId = "sine-web-panels";
  sineModsDir = "${profilesPath}/${profileDir}/chrome/sine-mods";
  profilesPath = "${config.home.homeDirectory}/.zen";
in
{
  imports = [
    inputs.zen-browser.homeModules.beta
  ];

  programs.zen-browser = {
    enable = true;
    setAsDefaultBrowser = false;

    profilesPath = profilesPath;

    profiles."Default (release)" = {
      id = 0;
      path = profileDir;
      isDefault = true;
      sine.enable = sineEnabled;

      spaceRouting.defaultExternalRoute = lib.mkIf externalLinksInTabs "most-recent-space";

      settings = {
        "browser.sessionstore.interval" = 300000;
      }
      // lib.optionalAttrs (userSettings.zenFoldersOwnedTabs or false) {
        "zen.folders.owned-tabs-in-folder" = true;
      }
      // lib.optionalAttrs sineEnabled {
        "sine.engine.auto-update" = false;
      };

      keyboardShortcuts = [
        {
          id = "zen-workspace-forward";
          key = "w";
          modifiers = {
            alt = true;
            accel = true;
          };
        }
        {
          id = "key_showAllTabs";
          key = "f";
          modifiers = {
            alt = true;
            accel = true;
          };
        }
        {
          id = "goBackKb2";
          key = "r";
          modifiers = {
            alt = true;
            accel = true;
          };
        }
        {
          id = "goForwardKb2";
          key = "t";
          modifiers = {
            alt = true;
            accel = true;
          };
        }
        {
          id = "key_toggleReaderMode";
          key = "e";
          modifiers = {
            alt = true;
            accel = true;
          };
        }
      ];
    };
  };

  home.sessionVariables = lib.mkIf isDefaultBrowser {
    DEFAULT_BROWSER = zenExe;
  };

  xdg.desktopEntries = lib.mkIf isDefaultBrowser {
    "zen-beta" = {
      name = "Zen Browser";
      genericName = "Web Browser";
      exec = "${zenExe} %U";
      icon = "zen-browser";
      terminal = false;
      categories = [ "Network" "WebBrowser" ];
      mimeType = [
        "text/html"
        "x-scheme-handler/http"
        "x-scheme-handler/https"
        "x-scheme-handler/about"
        "x-scheme-handler/unknown"
      ];
    };
  };

  xdg.mimeApps.defaultApplications = lib.mkIf isDefaultBrowser {
    "text/html" = "zen-beta.desktop";
    "x-scheme-handler/http" = "zen-beta.desktop";
    "x-scheme-handler/https" = "zen-beta.desktop";
    "x-scheme-handler/about" = "zen-beta.desktop";
    "x-scheme-handler/unknown" = "zen-beta.desktop";
  };

  home.activation.removeStaleZenDesktopFile = lib.mkIf isDefaultBrowser (
    lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      stale="$HOME/.local/share/applications/zen-beta.desktop"
      if [ -f "$stale" ] && [ ! -L "$stale" ]; then
        echo "Removing stale $stale"
        rm "$stale"
      fi
    ''
  );

  home.file = lib.mkIf sineEnabled {
    "${sineModsDir}/${modId}" = {
      source = webPanelsMod;
      recursive = true;
      force = true;
    };
  };

  programs.zen-browser.activationFragments."Default (release)" =
    lib.optional externalLinksInTabs {
      text = ''
        ROUTING_FILE="${profilesPath}/${profileDir}/zen-space-routing.jsonlz4"
        if [ -d "''${ROUTING_FILE%/*}" ] && [ ! -e "$ROUTING_FILE" ]; then
          ${lib.getExe pkgs.mozlz4a} ${pkgs.writeText "zen-external-links.json" (builtins.toJSON {
            routes = [ ];
            defaultRouteExternal = "most-recent-space";
          })} "$ROUTING_FILE.tmp" && mv "$ROUTING_FILE.tmp" "$ROUTING_FILE" || echo "zen: could not create $ROUTING_FILE"
        fi
      '';
    }
    ++ lib.optionals sineEnabled [
      {
        text = ''
          MODS_FILE="${sineModsDir}/mods.json"
          mkdir -p "${sineModsDir}"
          [ -s "$MODS_FILE" ] || echo '{}' > "$MODS_FILE"

          ENTRY=$(${lib.getExe pkgs.jq} --arg id "${modId}" '
            def to_local: if (. // "" | test("^https?://")) then (split("/") | last) else . end;
            .id = $id |
            .enabled = true |
            .origin = "store" |
            ."no-updates" = true |
            .style = (
              if (.style | type) == "string" then { "chrome": (.style | to_local), "content": "" }
              elif (.style | type) == "object" then
                { "chrome": ((.style.chrome // "") | to_local),
                  "content": ((.style.content // "") | to_local) }
              else { "chrome": "", "content": "" } end
            ) |
            if .preferences then .preferences = (.preferences | to_local) else . end |
            if .readme then .readme = (.readme | to_local) else . end
          ' "${webPanelsMod}/theme.json")

          ${lib.getExe pkgs.jq} --arg id "${modId}" --argjson entry "$ENTRY"             '.[$id] = $entry' "$MODS_FILE" > "$MODS_FILE.tmp"             && mv "$MODS_FILE.tmp" "$MODS_FILE"

          $VERBOSE_ECHO "zen: registered ${modId} from the flake input"
        '';
      }
    ];
}
