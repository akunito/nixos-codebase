⚠️ **AUTO-GENERATED**: Do not edit manually. Regenerate with `python3 scripts/generate_docs_index.py`

# Router Index

Use this file to select the best node ID(s), then read the referenced docs/files.

| ID | Summary | Tags | Primary Path |
|---|---|---|---|
| akunito.known-issues | Out-of-scope bugs and stale code surfaced during other work — to fix later | bugs, tech-debt, backlog | docs/akunito/known-issues.md |
| claude-code-setup | Claude Code CLI configuration guide — security, permissions, hooks, MCP servers, and declarative sync | claude-code, setup, permissions, hooks, mcp, security, tooling | .claude/** |
| docs.agent-context | How Claude Code loads context in this repo (rules, reference files, skills). | claude-code, rules, docs, context | CLAUDE.md |
| docs.daily-usage | Daily aku commands, common operations, backup overview, maintenance, and script reference. | aku, commands, maintenance, scripts, backup, garbage-collection | system/bin/aku.nix |
| docs.getting-started | Installation, profile selection, configuration structure, and troubleshooting for new users. | installation, profiles, configuration, getting-started, flake | install.sh |
| docs.nix-quote-escaping | Guide to properly escaping quotes and special characters in Nix strings to avoid common syntax errors. | nix, nixos, home-manager, syntax, escaping, quotes, strings, troubleshooting | docs/nix-quote-escaping.md |
| docs.profile-feature-flags | Guide to creating and using feature flags for profile-specific module enabling. Explains the pattern of setting defaults to false and enabling features only in specific profiles. | profiles, feature-flags, modules, nixos, home-manager, configuration, best-practices | lib/defaults.nix |
| hardware.android-phones-adb | Reaching the Realme (USB) and Diego's Pixel 9a (wireless debugging) over adb from DESK, pairing, and Edge remote DevTools | android, adb, pixel, realme, devtools, testing | docs/akunito/hardware/android-phones-adb.md |
| hardware.thunderbolt-dock | Thunderbolt dock setup, OWC Dock 96W, ATTO ThunderLink NS 3102 (Linux incompatible), PS/2 keyboard/touchpad fixes | thunderbolt, dock, owc, atto, 10gbe, thinkpad, keyboard, touchpad, ps2, hardware | system/hardware/thunderbolt.nix |
| hibernate | Hibernation with LUKS-encrypted swap for laptops and desktops | hibernation, suspend, luks, swap, encryption, power, laptop, desktop, sway, idle, lid, acpid | system/hardware/hibernate.nix |
| keybindings.mouse-button-mapping | Mouse side buttons on Sway (keyd) — Zowie FK1-DW + spare DeathAdder V3, profiles in keyd-devices.json edited in the sway-apps Keypad page; Ctrl+Alt hold and mic mute. | keyd, mouse, keybindings, mic, sway-apps, keypad | user/wm/sway/apps/keyd-devices.json |
| keybindings.sway | SwayFX keybindings reference, including unified rofi launcher and window overview. | sway, swayfx, keybindings, rofi, wayland | user/wm/sway/swayfx-config.nix |
| keybindings.sway-bindings | Generated table of every binding on DESK grouped by category — sway-apps shortcuts (editable), nix-owned sway keys, tmux binds and kitty maps. Regenerate with `sway-apps shortcuts doc --write docs/akunito/keybindings/sway-bindings.md`. | sway, tmux, kitty, keybindings, sway-apps, generated | docs/akunito/keybindings/sway-bindings.md |
| network-bonding | Network bonding (LACP link aggregation) for increased bandwidth and failover | networking, bonding, lacp, performance, failover | system/hardware/network-bonding.nix |
| scripts | Complete reference for all shell scripts — installation, sync, update, maintenance, security, and utilities | scripts, automation, installation, maintenance, deployment | *.sh |
| scripts.installation | Installation and deployment scripts — install.sh, deploy.sh, set_environment.sh, flatpak-reconcile.sh | scripts, installation, deployment, flatpak | install.sh |
| scripts.maintenance | Maintenance and automated update scripts — maintenance.sh, autoSystemUpdate.sh, autoUserUpdate.sh | scripts, maintenance, cleanup, garbage-collection, automation | maintenance.sh |
| scripts.security | Security scripts — cleanIPTABLESrules.sh for firewall reset; harden.sh/soften.sh retired 2026-09-22 | scripts, security, permissions, firewall, hardening | cleanIPTABLESrules.sh |
| scripts.sync-update | Synchronization and update scripts — sync.sh, sync-system.sh, sync-user.sh, update.sh, upgrade.sh, pull.sh | scripts, sync, update, upgrade, flake | sync.sh |
| scripts.utility | Utility and helper scripts — fix-terminals, generate_docs_index.py, handle_docker.sh, Plasma/Sway/Ranger helpers | scripts, utility, helper, docker, themes, plasma, sway, ranger | handle_docker.sh |
| security.git-crypt | Git-crypt encryption for sensitive configuration data (domains, IPs, credentials) | git-crypt, secrets, encryption, security, domains, credentials | secrets/*.nix |
| security.hardening | Security hardening guidelines for NixOS homelab infrastructure | security, hardening, firewall, services, credentials | system/app/*.nix |
| security.incident-response | Security incident response procedures for NixOS homelab infrastructure | security, incident-response, credentials, rotation, recovery | secrets/*.nix |
| setup.plane-integration | Plane project management MCP integration for Claude Code workflows | plane, mcp, project-management, claude-code, setup, tooling | .claude/reference/plane-context.md |
| shell-multiline-input | Multi-line shell input with Shift+Enter configuration | shell, zsh, terminal, keyboard, keybindings | lib/defaults.nix |
| system-modules | Complete reference for system-level NixOS modules — app, hardware, security, WM, and utility modules | system-modules, nixos, configuration, modules | system/**/*.nix |
| system-modules.app | System application modules — Docker, Virtualization (QEMU/KVM/SPICE), Flatpak, Steam, Gamemode, Samba, AppImage | system-modules, docker, virtualization, flatpak, steam, gamemode, samba, appimage | system/app/*.nix |
| system-modules.hardware | System hardware modules — drives, power, kernel, Bluetooth, printing, OpenGL, Xbox, NFS, SystemD, time | system-modules, hardware, drives, power, kernel, bluetooth, printing, opengl, nfs | system/hardware/*.nix |
| system-modules.security-wm-utils | Security, window manager, and utility modules — SSH, firewall, sudo, Polkit, Restic, WMs, keyd, aku wrapper | system-modules, security, ssh, firewall, sudo, polkit, restic, wm, keyd, aku | system/security/*.nix |
| user-modules | Complete reference for user-level Home Manager modules — applications, shells, window managers, theming, and packages | user-modules, home-manager, configuration, modules | user/**/*.nix |
| user-modules.db-credentials | Home Manager module for database credential files (pgpass, my.cnf, redis) | database, credentials, postgresql, mariadb, redis, dbeaver, home-manager | user/app/database/db-credentials.nix |
| user-modules.doom-emacs | Doom Emacs user module and config layout, including Stylix theme templates and profile integration. | emacs, doom-emacs, editor, stylix, user-modules | user/app/doom-emacs/** |
| user-modules.gaming | Implementation details for Gaming on NixOS, covering Lutris/Bottles wrappers, Vulkan/RDNA 4 driver fixes, and Wine troubleshooting. | gaming, lutris, bottles, wine, vulkan, amd, rdna4, wrappers, antimicrox, controllers | user/app/games/games.nix |
| user-modules.lmstudio | LM Studio user module, including MCP server setup templates and web-search tooling integration guidance. | lmstudio, mcp, ai, user-modules | user/app/lmstudio/** |
| user-modules.nixvim | NixVim configuration module providing a Cursor IDE-like Neovim experience with AI-powered features (Avante + Supermaven), LSP intelligence, and modern editor UX. | nixvim, neovim, editor, ai, lsp, cursor-ide, user-modules | user/app/nixvim/** |
| user-modules.nixvim-beginners-guide | Beginner's guide to using NixVim and Avante, including Vim navigation basics for users new to Vim/Neovim. | nixvim, neovim, vim, beginners, tutorial, avante, user-modules | user/app/nixvim/** |
| user-modules.ollama | Ollama local LLM server configuration, RDNA4 Vulkan backend workaround, and model recommendations for RX 9070 XT. | ollama, ai, vulkan, rocm, rdna4, gpu, llm, user-modules | user/packages/user-ai-pkgs.nix |
| user-modules.picom | Picom compositor module overview and where its config and Nix module live. | picom, compositor, x11, animations, user-modules | user/wm/picom/** |
| user-modules.plasma6 | Plasma 6 configuration integration for NixOS/Home Manager with export/import and symlink-based mutability. | plasma6, kde, desktop, home-manager, configuration | user/wm/plasma6/** |
| user-modules.ranger | Ranger TUI file manager module overview, keybindings, and where configuration lives in this repo. | ranger, tui, file-manager, user-modules | user/app/ranger/** |
| user-modules.rofi | Rofi configuration (Stylix-templated theme, unified combi launcher, power script-mode, and grouped window overview). | rofi, launcher, sway, swayfx, wayland, stylix, base16, scripts | user/wm/sway/rofi.nix |
| user-modules.stylix-containment | Stylix theming containment in this repo (Sway gets Stylix; Plasma 6 does not) via env isolation + session-scoped systemd. | stylix, sway, swayfx, plasma6, qt, gtk, containment, systemd-user, home-manager | user/style/stylix.nix |
| user-modules.sway-apps | GUI (GTK4 + libadwaita) and CLI that own two things for Sway: | sway, window-rules, startup, gui, cli | docs/user-modules/sway-apps.md |
| user-modules.sway-daemon-integration | Sway session services are managed via systemd --user units bound to sway-session.target (official/systemd approach; no custom daemon-manager). | sway, swayfx, systemd-user, waybar, home-manager, session | user/wm/sway/** |
| user-modules.sway-output-layout-kanshi | Complete Sway/SwayFX output management with kanshi (monitor config) + swaysome (workspaces), ensuring stability across reloads/rebuilds. | sway, swayfx, wayland, kanshi, outputs, monitors, workspaces, swaysome, home-manager, systemd-user, plasma6, profiles, reload | user/wm/sway/kanshi.nix |
| user-modules.sway-to-hyprland-migration | Guide to replicate SwayFX workspace and window management semantics in Hyprland using scripts and conventions. | sway, swayfx, hyprland, migration, wayland, workspaces | user/wm/hyprland/** |
| user-modules.swaybgplus | GUI multi-monitor wallpapers for SwayFX/Wayland via SwayBG+ (Home-Manager/NixOS-safe; no Stylix/Plasma conflicts). | sway, swayfx, wayland, wallpapers, swaybg, home-manager, stylix, systemd-user, gtk3 | user/pkgs/swaybgplus.nix |
| user-modules.swww | Robust wallpapers for SwayFX via swww (daemon + oneshot restore; rebuild/reboot safe; no polling/flicker). | swww, sway, swayfx, wayland, wallpapers, systemd-user, home-manager, stylix | user/app/swww/** |
| user-modules.tmux | Tmux terminal multiplexer module with custom keybindings, SSH smart launcher, and Stylix integration for modern terminal workflow. | tmux, terminal, multiplexer, ssh, keybindings, user-modules, stylix | user/app/terminal/tmux.nix |
| user-modules.tmux-persistent-sessions | Complete guide to tmux persistent sessions with automatic save/restore across reboots using tmux-continuum and tmux-resurrect plugins | tmux, persistent, sessions, restore, reboot, systemd, continuum, resurrect | user/app/terminal/tmux.nix |
| user-modules.windows11-qxl-setup | Complete guide for setting up QXL display drivers in Windows 11 VMs with SPICE for bidirectional clipboard and dynamic resolution support. Includes troubleshooting for resolution issues and driver installation. | virtualization, windows11, qxl, spice, vm, qemu, kvm, virt-manager, display, resolution, clipboard | system/app/virtualization.nix |
| user-modules.wine-pins | Pinned Wine and GE-Proton builds (pins 1-5) installed on DESK next to the gaming Wine without shadowing it, from the flakes akunito/wine-pins (public) and akunito/wine-pin1 (private). | wine, proton, ge-proton, umu, gaming, mods, pinning, wine-driver-bridge, user-modules | user/app/wine-pins/wine-pins.nix |
| user-modules.xmonad | XMonad tiling window manager module overview, auxiliary tools, and config layout in this repo. | xmonad, x11, window-manager, haskell, user-modules | user/wm/xmonad/** |
| waypaper | Waypaper GUI wallpaper manager — single source of truth for wallpaper restore in Sway (swww backend) | waypaper, wallpaper, sway, swww, gui, stylix, systemd-user | user/app/waypaper/waypaper.nix |

## Notes

- If a document is missing `related_files`, the generator falls back to using the document\'s own path as the default scope.

> git-crypt encrypted docs are indexed in `docs/00_ROUTER.private.md` and `docs/01_CATALOG.private.md` (readable only in an unlocked checkout).
