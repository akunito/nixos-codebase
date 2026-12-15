---
id: docs.getting-started
summary: Installation, profile selection, configuration structure, and troubleshooting for new users.
tags: [installation, profiles, configuration, getting-started, flake]
related_files: [install.sh, deploy.sh, flake.nix, profiles/**-config.nix, lib/defaults.nix]
date: 2026-11-05
status: published
---

# Getting Started

## Prerequisites

- NixOS installed (or NixOS installation media)
- Git, sudo/root access
- Flakes enabled: `nix.settings.experimental-features = [ "nix-command" "flakes" ];`

## Quick Install

```bash
git clone <this repo> ~/.dotfiles
cd ~/.dotfiles

# Interactive install
./install.sh ~/.dotfiles PROFILE

# Silent install
./install.sh ~/.dotfiles PROFILE -s
```

**Flags:** `-s` silent · `-u` update `flake.lock` (never by default: lock updates are tested on one machine first) · `-d` keep Docker containers running · `-h` skip the hardware-config regeneration (refused on a different machine) · `-b` apply at next boot · `-n` skip the repository fetch and fast-forward.

## Profile Selection

Each machine gets a **profile**: a config file that sets the enabled features and packages. Many profiles import another profile or a base file to reduce duplication.

```mermaid
graph LR
    DEF[lib/defaults.nix<br/>219 feature flags] --> P[every profile]
    LB[LAPTOP-base] --> X13[LAPTOP_X13]
    LB --> LA[LAPTOP_A]
    LB --> DA[DESK_A]
    LA --> YOGA[LAPTOP_YOGA]
    DESK[DESK] --> DEV[DESK_A_DEV]
    DESK --> VM[DESK_VMDESK]
    VPSB[VPS-base] --> VPS[VPS_PROD]
```

`DESK`, `NAS_PROD` and `DESK_W11` import no base. Separately, `systemSettings.profile` selects the module set in `profiles/<type>/` (`personal`, `homelab`, `wsl`, …).

### Active Profiles

| Profile | Type | Notes |
|---------|------|-------|
| `DESK` | Desktop | Main workstation, AMD GPU, Sway |
| `DESK_A` | Desktop | Second desktop, built on the laptop base, KDE |
| `DESK_A_DEV` | Desktop | Dev/test install on the DESK_A hardware, inherits DESK |
| `DESK_VMDESK` | VM | Inherits DESK |
| `LAPTOP_X13` | Laptop | Main laptop, Sway |
| `LAPTOP_A` | Laptop | Second laptop, KDE |
| `LAPTOP_YOGA` | Laptop | Third laptop, KDE |
| `DESK_W11` | WSL | NixOS-WSL inside Windows 11 |
| `VPS_PROD` | Server | Public services, monitoring |
| `NAS_PROD` | Server | ZFS storage, home services |

## Configuration Structure

```
flake.nix                 # Unified flake: all profiles and inputs
├── lib/
│   ├── defaults.nix      # Global defaults and 219 feature flags
│   ├── flake-unified.nix # Generates configs for all profiles
│   └── flake-base.nix    # Per-profile builder
├── profiles/
│   ├── personal/         # configuration.nix + home.nix for personal machines
│   ├── homelab/          # Server profile templates
│   ├── DESK-config.nix   # Profile settings (flags, packages)
│   └── ...
├── system/               # System-level NixOS modules
├── user/                 # User-level Home Manager modules
├── themes/               # 58 base16 themes
└── secrets/              # Encrypted secrets (git-crypt)
```

**Key concept:** Each profile config sets `systemSettings` and `userSettings`, which flow into modules via `specialArgs` / `extraSpecialArgs`.

### Software Control via Feature Flags

All software is controlled through flags in the profile configs:

```nix
# profiles/MYPC-config.nix (example)
{
  systemSettings = {
    hostname = "mypc";
    gpuType = "amd";

    systemBasicToolsEnable = true;
    developmentToolsEnable = true;
  };

  userSettings = {
    username = "myuser";
    wm = "sway";

    userBasicPkgsEnable = true;
    dockerEnable = true;
    steamPackEnable = true;
  };
}
```

Almost every flag defaults to `false` in `lib/defaults.nix` (204 of 219). Each profile turns on what it needs.

## Creating a New Profile

1. Create a config file inheriting from a base:

```nix
# profiles/MYPC-config.nix
let base = import ./LAPTOP-base.nix;
in {
  systemSettings = base.systemSettings // {
    profile = "personal";
    hostname = "mypc";
    gpuType = "intel";
    systemBasicToolsEnable = true;
    developmentToolsEnable = true;
  };
  userSettings = base.userSettings // {
    username = "myuser";
    userBasicPkgsEnable = true;
  };
}
```

2. Register it in the `flake.nix` profiles map:
```nix
profiles = {
  MYPC = ./profiles/MYPC-config.nix;
};
```

3. Install: `./install.sh ~/.dotfiles MYPC -s`

## Deploying

**Always use `install.sh` or `deploy.sh`.** Never a bare `nixos-rebuild switch`: it skips the hardware-config regeneration. See `CLAUDE.md` for the full deployment rules.

```bash
# Any profile, from a workstation (picks the right path per machine)
./deploy.sh --profile VPS_PROD

# On the machine itself
./install.sh ~/.dotfiles LAPTOP_X13 -s
```

## Troubleshooting

**Build fails:** read the error, fix the module, then retry with `./install.sh ~/.dotfiles <PROFILE> -s`.

**Software missing after install:** Home Manager likely failed due to file conflicts. Remove the conflicting files (e.g. `rm ~/.gtkrc-2.0 ~/.config/Trolltech.conf`) and run `aku sync user`.

**Theme not applying:** check `stylixEnable = true` in your profile, rebuild with `install.sh`, then `aku refresh` to restart the bar and notifications.

**Docker boot issues:** `install.sh` stops containers automatically (unless `-d`). If manual: `docker stop $(docker ps -q)` before rebuilding.

## Further Reading

- [Daily Usage](daily-usage.md): aku commands, maintenance, scripts
- [Feature Flags](profile-feature-flags.md): software flag patterns
- [Themes](themes.md): Stylix theming system
- [Configuration details (archived)](archived/configuration.md): full variable reference
