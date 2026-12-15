{
  description = "Unified NixOS flake for all profiles";

  outputs = inputs@{ self, ... }:
    let
      mkUnified = import ./lib/flake-unified.nix;
    in
      mkUnified {
        inherit inputs self;
        profiles = {
          DESK = ./profiles/DESK-config.nix;
          DESK_A = ./profiles/DESK_A-config.nix;
          DESK_VMDESK = ./profiles/DESK_VMDESK-config.nix;
          DESK_A_AKU = ./profiles/DESK_A_AKU-config.nix; # Home Manager only: Diego's account on DESK_A (system = DESK_A)
          DESK_A_DEV = ./profiles/DESK_A_DEV-config.nix; # unattended winsub dev/test box on the DESK_A hardware (own drive, secrets-free)
          LAPTOP_X13 = ./profiles/LAPTOP_X13-config.nix;
          LAPTOP_A = ./profiles/LAPTOP_A-config.nix;
          LAPTOP_YOGA = ./profiles/LAPTOP_YOGA-config.nix;
          DESK_W11 = ./profiles/DESK_W11-config.nix; # NixOS-WSL inside Windows 11 on the DESK box
          # Archived (akunito LXCs decommissioned — workload moved to VPS_PROD
          # and NAS_PROD; profiles preserved in profiles/archived/):
          # LXC_HOME, LXC_tailscale, LXC_proxy, LXC_database, LXC_monitoring,
          # LXC_mailer, LXC_plane, LXC_matrix, LXC_liftcraftTEST, LXC_portfolioprod
          VPS_PROD = ./profiles/VPS_PROD-config.nix;
          NAS_PROD = ./profiles/NAS_PROD-config.nix;
        };
      };

  inputs = {
    nixpkgs.url = "nixpkgs/nixos-unstable";
    nixpkgs-stable.url = "nixpkgs/nixos-26.11";
    # REA toolchain nixpkgs (AINF-445, 2026-10-22): pinned so the 3 microVM erofs disks, the sandbox image and the FID DBs only rebuild when these URLs are bumped by hand (a fixed URL does not move on `install.sh -u` / `nix flake update`). Keep nixpkgs-rea on a nixos-unstable release with Ghidra 12.1 / pwntools 4.15 / mitmproxy 12.2.3 / unblob 26.6 / nodejs_24 (all absent on stable). It is the same releases.nixos.org tarball `nixpkgs` locks, not github: (a github archive of the same rev has another narHash, so drvs would differ); the ?rev=&lastModified= query is required, without it the lock has no rev and the guest's system.nixos.revision/versionSuffix change. nixpkgs-rea-stable = the stable FID version point (rea.nix fid.libSet "s"). Bump: user/app/rea/rea.nix header.
    nixpkgs-rea.url = "https://releases.nixos.org/nixos/unstable/nixos-26.11pre1095516.09063bd1f2b3/nixexprs.tar.zst?rev=09063bd1f2b36fd9fd793c36dfade7bd40a93dfc&lastModified=1792210252";
    nixpkgs-rea-stable.url = "github:NixOS/nixpkgs/b6018f87da91d19d0ab4cf979885689b469cdd41";
    # AMD GPU kernel + linux-firmware pin (AINF-616, system/hardware/amdgpu-stack-pin.nix, flag amdgpuStackPinEnable): a fixed nixos-26.11 release URL (the lock's nixpkgs-stable rev since 2026-12-14), so `-u` never moves it (same mechanism as nixpkgs-rea). Moved ONLY by scripts/amdgpu-stack-bump.sh, together with system/hardware/amdgpu-stack-pins.nix. Only evaluated by profiles with the flag, but a full `nix flake update` re-fetches the tarball for every profile (same file, same narHash, so the lock does not change).
    nixpkgs-amdgpu.url = "https://releases.nixos.org/nixos/26.11/nixos-26.11.2320.ff8c1669a92f/nixexprs.tar.zst?rev=ff8c1669a92f2e940794464130164ea73ed8c9a6&lastModified=1797089183";
    # Gitea 1.27.3 PACKAGE pin (flag giteaPackagePin, system/app/gitea.nix): nixpkgs-stable 8c5f4a7 moves gitea to 28.4.0, and 28.x carries forward-only DB migrations; that upgrade is AINF-638. The NixOS module stays the system's. 1.27.3 gets no more security fixes. Own input, not nixpkgs-amdgpu: scripts/amdgpu-stack-bump.sh rewrites that URL and would move Gitea with the GPU stack. Stays on the 26.05 tarball (the AINF-638 rollback window); since the 26.11 bump nixpkgs-amdgpu no longer shares its URL, so it is one extra tarball fetch. Never in nixBuildFarmUpdateInputs. Drop with the flag when the docs/akunito/plans/gitea-28-migration.md cutover is done.
    nixpkgs-gitea.url = "https://releases.nixos.org/nixos/26.05/nixos-26.05.15197.5b31ff946309/nixexprs.tar.zst?rev=5b31ff946309736077f0c4ee23bb85d0a0a1c181&lastModified=1795502373";

    home-manager-unstable.url = "github:nix-community/home-manager/master";
    home-manager-unstable.inputs.nixpkgs.follows = "nixpkgs";

    home-manager-stable.url = "github:nix-community/home-manager/release-26.11";
    home-manager-stable.inputs.nixpkgs.follows = "nixpkgs-stable";

    # 2026-10-21 AINF-445: inputs hyprland and nix-citizen removed (no profile used them); 2026-10-22 the hyprland modules (system/wm/hyprland.nix, user/wm/hyprland/) and the wmEnableHyprland flag went too.

    rust-overlay.url = "github:oxalica/rust-overlay";

    stylix = {
      # Track Stylix's release branch matching nixpkgs-stable (release-26.11 since the 26.11 bump eval, 2026-12-14; release-26.05 since AINF-490, 2026-10-23). A mismatched branch assumes NixOS options the other release lacks (e.g. services.displayManager.generic). Bump this suffix in lockstep with nixpkgs-stable — a once-per-release one-line change.
      url = "github:danth/stylix/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs-stable";
    };

    nixvim = {
      url = "github:nix-community/nixvim";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    blocklist-hosts = {
      url = "github:StevenBlack/hosts";
      flake = false;
    };

    # 2026-10-22 AINF-456: input darwin (nix-darwin) removed with the last macOS and its LXC profiles.

    # Hardware-specific configurations (used by LAPTOP profiles)
    nixos-hardware.url = "github:NixOS/nixos-hardware/master";

    # Zen Browser — not in nixpkgs (NixOS/nixpkgs#327982). This flake wraps the
    # upstream build with nixpkgs' wrapFirefox, so `.override { extraPrefsFiles }`
    # works — that's what lets user/app/browser/zen.nix ship the Sine bootloader.
    #
    # PINNED 2026-08-20 to 044be1a. Newer revs make the Home-Manager module reach
    # firefox/wrapper.nix with `ffmpeg_8`:
    #   error: function 'anonymous lambda' called with unexpected argument
    #   'ffmpeg_8' ... Did you mean ffmpeg_7?
    #
    # The follows below is a red herring — it only sets the nixpkgs used to build
    # zen itself. The module calls `pkgs.wrapFirefox` with HOME MANAGER's pkgs,
    # which is pkgs-STABLE, and 25.11's wrapper.nix takes ffmpeg_7 only. Unstable
    # already takes both ffmpeg_7 and ffmpeg_8, so stable is the broken side —
    # pointing the follows at nixpkgs-stable makes this worse, not better.
    # Breaks Home Manager only; the system build is unaffected.
    #
    # Because `install.sh -u` runs `nix flake update`, leaving this unpinned
    # re-breaks HM on every update. Drop the rev when nixpkgs-stable is bumped to
    # a release whose firefox/wrapper.nix accepts ffmpeg_8. Check with:
    #   grep -n '^  ffmpeg' "$(nix eval --impure --raw --expr \
    #     '(builtins.getFlake "/home/akunito/.dotfiles").inputs.nixpkgs-stable.outPath')\
    #     /pkgs/applications/networking/browsers/firefox/wrapper.nix"
    # then verify with:
    #   nix eval --impure --raw .#homeConfigurations.DESK.activationPackage.drvPath
    # NixOS on WSL2 (DESK_W11: the Windows 11 side of DESK's dual boot).
    # Pinned to a rev like every non-nixpkgs input; bump by hand.
    nixos-wsl = {
      url = "github:nix-community/NixOS-WSL/72c92b11bb8289e6651c7fef29cc0a885fd6a255";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Zen. Pinned to a rev like every non-nixpkgs input; bump by hand.
    # This rev ships Zen 1.22.1b, the first release with Mozilla-account sync
    # for Spaces (Settings -> Sync -> Spaces). Anything older has no Spaces
    # engine at all, so a machine on it never uploads its Spaces and the other
    # devices see nothing to pull — which is exactly what DESK (1.21.13b) did.
    zen-browser = {
      url = "github:0xc000022070/zen-browser-flake/6a281d7c09c0ed6450c5c948ee9a387390285317";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # The sine-web-panels Zen mod (restores Vivaldi-style sidebar web panels),
    # straight from upstream: since 2026-10-03 our fork's work is merged there
    # (#5, #7) and Diego is a collaborator, so there is no fork branch to track.
    # Pinned to a rev, never a branch: a branch input re-locks per machine to a
    # rev no binary cache has. Consumed by user/app/browser/zen.nix and
    # scripts/zen-webpanels-install-windows.sh; `flake = false` because the
    # repo is a plain mod, not a flake. Bump by editing the rev, then
    #   nix flake update sine-web-panels
    sine-web-panels = {
      # abb2a60 = head of PR #10 (main with #9 + #12, plus #10 and the review fixes), not merged yet (2026-11-28); move to the merge rev on main once Tom merges #10 and #11.
      url = "github:dehyde/sine-web-panels/abb2a60e174f60a5d765bb7784166f56ca246969";
      flake = false;
    };

    # Pinned Wine / GE-Proton builds (user/app/wine-pins/wine-pins.nix, docs/user-modules/wine-pins.md).
    # Pinned to a rev; the flake pins its own nixpkgs revs in its URLs. NEVER add `inputs.wine-pins.
    # inputs.*.follows` here: that would swap the frozen Wine for ours. Bump by editing the rev, then
    #   nix flake update wine-pins
    wine-pins.url = "github:akunito/wine-pins/c644f4dcf23854a3114829a11f0efcee06a0ed9c";

    # voxtype: from nixpkgs since 2026-10-22 (vulkanSupport override in user/app/voxtype/voxtype.nix); the 0.6.6 flake pin is gone.

    # REA sandbox microVM for tiers 1-2 (AINF-408 F2). Pinned to a rev, not a
    # branch: `install.sh -u` re-locks per machine, and the guest is
    # security-relevant and must not move per machine.
    microvm.url = "github:microvm-nix/microvm.nix/f13928fe9900e91709d7ce581eefa47eaafa79e1";
    microvm.inputs.nixpkgs.follows = "nixpkgs";
    # pwndbg for REA's recorded-crash adapter (AINF-408 F4): the exact commit REA verifies
    # (third_party/pwndbg/README.md: 2026.09.15). Only its venv + gdbinit.py are used,
    # only inside the REA sandbox.
    pwndbg.url = "github:pwndbg/pwndbg/55596aa676a2756efb8d67034f31675170eabe48";
    pwndbg.inputs.nixpkgs.follows = "nixpkgs-rea"; # only REA uses it (AINF-445, 2026-10-22)
  };
}
