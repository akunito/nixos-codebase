<h1 align="center">my_nixos — akunito's NixOS dotfiles</h1>

<p align="center">
  One flake for all my machines: desktops, laptops, a Windows (WSL) setup, a VPS and a NAS.<br>
  Every module is written once and switched on per machine with a flag.
</p>

<p align="center">
  <img alt="NixOS unstable" src="https://img.shields.io/badge/NixOS-unstable-5277c3?style=for-the-badge&logo=nixos&logoColor=white">
  <img alt="Nix flakes" src="https://img.shields.io/badge/Nix-flakes-7ebae4?style=for-the-badge">
  <img alt="Home Manager" src="https://img.shields.io/badge/Home%20Manager-on-2b3a67?style=for-the-badge">
  <img alt="10 profiles" src="https://img.shields.io/badge/profiles-10-2b3a67?style=for-the-badge">
  <a href="LICENSE"><img alt="License: GPL-3.0" src="https://img.shields.io/badge/license-GPL--3.0-3dd68c?style=for-the-badge"></a>
</p>

> **Built on [librephoenix/nixos-config](https://github.com/librephoenix/nixos-config)**: the base layout, themes and install scripts are theirs. Details in [Credits](#credits-and-license).

<p align="center">
  <img src="docs/img/readme/carousel-1.png" width="420" alt="Two profile files side by side: the same four flags, the desktop has games on, the laptop has them off"><br>
  <sub>Illustration: two example profiles.</sub>
</p>

## What this is

This is the configuration of every NixOS machine I run, in one Nix flake. A machine is a **profile** in `flake.nix`. A profile is a short file that inherits from a base and sets the flags it needs.

The repo has grown from 106 Nix files in the first commit to 354 today, over about 3,000 commits. It's my daily setup, not a template. You can read it, copy modules from it or fork it, but a clone won't build as-is: `secrets/` is encrypted (see [Secrets](#secrets)).

## How the flags work

Every optional module has one switch in `lib/defaults.nix`. There are 219 of them, and 204 default to `false`. A profile only lists what it turns on.

A real example from three of the profiles:

| Flag | What it brings | Desktop | Laptop | NAS |
|---|---|:---:|:---:|:---:|
| `starshipEnable` | shell prompt | on | on | on |
| `tailscaleEnable` | VPN client | on | on | on |
| `steamPackEnable` | Steam and Proton | on | on | off |
| `gamemodeEnable` | GameMode | on | off | off |
| `swaySmartLidEnable` | lid handling for Sway | off | on | off |
| `sshHardenEnable` | strict SSH settings | off | off | on |

In the profile files those are single lines. From `profiles/DESK-config.nix` (desktop):

```nix
    gamemodeEnable = true; # Enable GameMode for performance optimization
    tailscaleEnable = true; # Enable daemon (but don't auto-connect - manual via Trayscale GUI)
    steamPackEnable = true; # Enable Steam gaming platform
```

From `profiles/NAS_PROD-config.nix` (NAS):

```nix
    tailscaleEnable = true;
    sshHardenEnable = true; # Strict SSH: modern ciphers, auth limits, timeouts
```

I change a module once, and every profile that has its flag on gets the change on the next deploy. Modules never check a hostname or a profile name. The only machine-specific checks allowed are hardware values like `gpuType` (`amd`, `intel`, `nvidia`, `none`).

<p align="center">
  <img src="docs/img/readme/carousel-4.png" width="420" alt="What one flag changes: a plain shell prompt versus the Starship prompt, and a list of running containers when Docker is on">
</p>

## The machines

10 profiles in `flake.nix`:

| Type | Profiles | Desktop |
|---|---|---|
| Desktops | 3 (main desktop, a second desktop, a dev/test box on the same hardware) | Sway, or Plasma 6 |
| Laptops | 3 | Sway, or Plasma 6 |
| VM | 1 | Sway |
| WSL | 1 ([NixOS-WSL](https://github.com/nix-community/NixOS-WSL) inside Windows 11) | none (WSLg apps) |
| VPS | 1 | none |
| NAS | 1 | none |

Profiles inherit: a laptop profile imports `profiles/LAPTOP-base.nix` and overrides a few values, the VPS imports `profiles/VPS-base-config.nix`. Retired profiles (LXC containers and older machines) are kept in `profiles/archived/`.

## Features

Desktop:

- **Sway** (SwayFX) on my main machines, with Waybar, lid and hotplug handling and power-aware idle. **Plasma 6** on the machines that use KDE.
- **Stylix** theming for the whole system from one base16 theme. 58 themes in `themes/`.
- **Gaming**: Steam, Proton, GameMode and gamescope, behind flags so only the gaming machines get them.
- **Development**: NixVim, Zen and Brave browsers, rootless Docker, language toolchains per flag.

Servers:

- **Rootless Docker** for the service stacks on the VPS, the NAS and the main workstations, declared in Nix.
- **Backups with Restic**: the VPS and its databases, the NAS, and home directories on the workstations, on systemd timers.
- **Monitoring**: Prometheus and Grafana, node and service exporters, alert rules that report to Telegram.
- **Network**: self-hosted Headscale, with Tailscale on the servers and my own machines.
- **Hardening**: strict SSH, fail2ban, LUKS disk encryption.

Delivery:

- **Build farm**: every push to `main` is picked up within a minute and built for 7 of the 10 profiles (about 90 s for a config-only change). The machines pull the results from its binary cache. A revision that fails to build is never auto-deployed.
- **Automatic deploys**: the servers and three of the other machines run `autoSystemDeploy` on a schedule, with a smoke test and rollback on failure. The main desktop and laptop deploy with one click on a Waybar icon when a newer build is ready.
- **Secrets with git-crypt**: everything under `secrets/` is encrypted in the repo and referenced from Nix through settings, never written in plain text.
- **Claude Code, declared in Nix**: settings, permission rules, hooks and the cross-machine sync of its memory live in `user/app/claude-code/` and `.claude/`, and are re-applied on every Home Manager sync.

## Everyday commands

| Command | What it does |
|---|---|
| `./install.sh ~/.dotfiles <PROFILE> -s` | Apply system changes on this machine: regenerates the hardware config, rebuilds the system and Home Manager |
| `./deploy.sh --profile <PROFILE>` | Deploy another machine now, through the same path the scheduled deploys use |
| `./deploy.sh` | Interactive menu with every machine |
| `./deploy.sh --list` | Print the machine list and exit |
| `aku sync user` | Home Manager only (same as `./sync-user.sh`) |
| `aku refresh` | Re-run the post-sync hooks (bar, notifications, wallpaper) |
| `aku pull` | Stash local edits, pull, re-apply them |
| `aku update` | Bump `flake.lock` (not by default: every machine then rebuilds from source) |
| `aku gc [full\|<age>]` | Garbage-collect the Nix store, older than 30 days by default |

`install.sh` flags: `-s` silent, `-u` bump `flake.lock` (not by default), `-d` leave Docker containers running, `-h` skip hardware-config generation, `-b` apply at next boot, `-n` skip the repository fetch and fast-forward, `-f` force a first install on new hardware.

## Quick start

On a NixOS machine with flakes enabled:

```bash
git clone <this repo> ~/.dotfiles
cd ~/.dotfiles
./install.sh ~/.dotfiles <PROFILE> -s
```

`<PROFILE>` is one of the names in `flake.nix`. For a new machine, copy the closest profile, change the identity and hardware values, add it to `flake.nix`, and turn on the flags you want. More in [Getting started](docs/getting-started.md).

## Secrets

`secrets/` is encrypted with git-crypt, and so are `docs/guides/` and `workbench/`. Without the key those files are binary, and any profile that reads `secrets/domains.nix` won't evaluate. To build from a fork, create your own `secrets/domains.nix` from `secrets/domains.nix.template`. Details in [docs/security/git-crypt.md](docs/security/git-crypt.md).

## Docs

| Topic | |
|---|---|
| [Getting started](docs/getting-started.md) | install, profiles, configuration |
| [Daily usage](docs/daily-usage.md) | `aku` commands, maintenance, scripts |
| [Feature flags](docs/profile-feature-flags.md) | how flags and profiles fit together |
| [Themes](docs/themes.md) | Stylix theming |
| [Backups](docs/security/restic-backups.md) | Restic setup |
| [Security](docs/security/) | LUKS, git-crypt, hardening |
| [Sway keybindings](docs/akunito/keybindings/sway.md) | keys and mouse mapping |

To find a topic, start at the [router](docs/00_ROUTER.md) or browse the [catalog](docs/01_CATALOG.md).

## Credits and license

This repo started on 2024-07-22 as a fork of [LibrePhoenix's nixos-config](https://github.com/librephoenix/nixos-config), and the base is theirs: the split into `system/` (NixOS modules) and `user/` (Home Manager modules), the profile templates (`personal`, `work`, `homelab`, `wsl`, `nix-on-droid`), the Stylix theme set in `themes/`, `install.sh` and the `sync*.sh` / `update.sh` / `upgrade.sh` / `pull.sh` scripts, and the command wrapper (their `phoenix`, renamed `aku` here).

What I added on top: one flake with per-machine profiles and profile inheritance, the feature flags in `lib/defaults.nix`, Sway, the server side (VPS and NAS: rootless Docker stacks, backups, monitoring, VPN), the build farm and automatic deploys, git-crypt secrets, and the declarative Claude Code setup. If the base is useful to you, star [the original](https://github.com/librephoenix/nixos-config) too.

License: [GPL-3.0](LICENSE), the same as upstream.
