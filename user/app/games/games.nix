# Gaming module dispatcher
# Master gate: gamesEnable (checked in personal/home.nix before importing)
# Each submodule checks its own flag internally via lib.mkIf
{ ... }:
{
  imports = [
    ./games-light.nix # Light gaming: RetroArch, emulators, light games (gamesLightEnable)
    ./games-heavy.nix # Heavy gaming: Wine, Bottles, Lutris, Proton (protongamesEnable)
    ./lutris-shared-library.nix # registry games set up for this user (lutrisSharedLibraryRegistry; AINF-623)
    ./steam-shared-library.nix # shared Steam library added to this user's Steam (sharedSteamLibraryEnable; AINF-624)
    ./gamesaves-sync.nix # ~/GameSaves <-> NAS hub, Unison timer (gameSavesSyncEnable; AINF-579)
    ./gaming-stack-pinned.nix # pinned GE-Proton as Lutris default + pinned umu runtime (gamingStackPinEnable; AINF-615)
  ];
}
