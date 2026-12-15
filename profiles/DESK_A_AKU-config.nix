# DESK_A_AKU — Diego's (akunito) Home Manager on DESK_A. HOME MANAGER ONLY (homeManagerOnly = true: its
# nixosConfiguration fails an assertion): the machine's system is DESK_A, which creates the account (extraLoginUsers).
# Apply from aga's checkout on DESK_A: P=$(nix build --no-link --print-out-paths .#homeConfigurations.DESK_A_AKU.activationPackage)
# then `sudo -u akunito -i "$P/activate"` — the /nix/store path, not ./result (aga's home is 0700, akunito cannot follow it).
# Not in the build farm list; scripts/build-fleet-closures.sh skips its system.
let
  base = import ./DESK_A-config.nix;
in
base // {
  systemSettings = base.systemSettings // {
    envProfile = "DESK_A_AKU";
    homeManagerOnly = true;
    extraLoginUsers = [ ];
    # AINF-607 (2026-11-29): Diego develops here as akunito. HM-only flags: aga's DESK_A system is not affected.
    # Minimal = vscode + claude-code + uv + claude-code.nix (settings/hooks; MCP tokens stay empty: secrets-free,
    # aga's LOCKED checkout builds this profile in autodeploy step 5b). Full runtimes = node 22, python 3.12 + pip, go, rustup.
    developmentToolsMinimalEnable = true;
    developmentFullRuntimesEnable = true;
    sshHostsManaged = true; # AINF-608: ssh config: desk/x13/nas/vps aliases (any agent key / default key file) + gitea/github (pinned to id_ed25519)
    # AINF-613 (Diego 2026-12-01): logins on DESK_A only where a leak is cheap (aga keeps root, AINF-609).
    atuinAutoSync = false; # the atuin key decrypts DESK/X13/W11's whole synced history; local history only here
    nextcloudUrl = "https://nextcloud.local.akunito.com"; # as DESK: public host is behind Cloudflare Access; type exactly this URL at the first login
    claudeAiConnectorsDisable = true; # no Gmail/Calendar/Docs connectors in Claude Code here; the OAuth token itself still reaches them (credentials file readable by root while he is logged in, until AINF-628)
  };
  userSettings = base.userSettings // {
    username = "akunito";
    userPrivateFilesEnable = true; # AINF-609: umask 077 in his shells + TMPDIR ~/.cache/tmp (0700); his user manager's UMask comes from DESK_A extraLoginUsers
    userChromiumEnable = false; # AINF-613: Zen is the browser here (as DESK)
    userTeamsEnable = false; # AINF-613: not on a machine someone else administers
    name = "akunito"; # as on DESK (the login display name is extraLoginUsers.description in DESK_A-config)
    dotfilesDir = "/home/akunito/.dotfiles"; # no checkout of his own yet; aga's home is 0700
    # Zen as on DESK/X13. DESK's profile is copied here wholesale, so the directory name must match DESK's
    # (extensions.json holds absolute .xpi paths; same username + same dir name keep them valid).
    gameSavesSyncHub = "akunito"; # AINF-579: same hub as DESK (gameSavesSyncEnable comes from DESK_A); the timer has no gate: the first sync must find ~/GameSaves absent or holding only the hub copy (pull DESK's saves first, link prefixes after) or new-game slots win as newer
    zenBrowserEnable = true;
    zenSineEnable = true;
    zenIsDefaultBrowser = true;
    zenProfileDir = "8fl3a3xu.Default (release)";
    # AINF-607: Diego's picks from DESK/X13 (Sway-only tools excluded; no Sway gamescope launchers).
    # vkBasalt: HM layer only; Steam's FHS gets it from the SYSTEM flag (aga's, off) — Lutris/Heroic games only.
    plasmaTmuxEnable = true;
    plasmaGamingOverlaysEnable = true; # MangoHud (Shift_L+F8) + vkBasalt
    plasmaSwayKeysEnable = true; # AINF-610: Hyper app toggles + Sway window keys in Plasma, Alt-drag (AINF-618); Caps=Hyper/Esc is keyd, per seat0 session (DESK_A keydCapsHyperUsers), on every keyboard
    plasmaDevToolsEnable = true; # plasmoidviewer, kdotool, imagemagick, ydotool for testing Plasma work in place
    plasmaFocusFollowsMouseEnable = true; # AINF-632: focus follows mouse, no raise on hover, click raises (as Sway)
    plasmaActiveBorderEnable = true; # AINF-633: Sway focus border (2 px #285577) on every window incl. borderless kitty, none in fullscreen
    terminalThemePlasmaEnable = true; # AINF-620: kitty colours + tmux pills like DESK (theme ashes from base16 yaml), kitty borderless
    vkbasaltEnable = true;
    GOGlauncherEnable = true; # Heroic
    winePinsEnable = true;
    winePin1Enable = true; # wpin1/wine1/wpin1-ge build on first use from the PRIVATE github repo: needs akunito's key on GitHub
    homePackages = pkgs: pkgs-unstable:
      (base.userSettings.homePackages pkgs pkgs-unstable)
      ++ [
        pkgs.gh
        pkgs-unstable.opencode
        pkgs-unstable.android-tools
        pkgs.sqlite-interactive
        pkgs.xlsx2csv
        pkgs.wl-clipboard # wl-copy/wl-paste in the shell (tmux.nix uses its own store path)
      ];
  };
}
