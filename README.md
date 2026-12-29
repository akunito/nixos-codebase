# NixOS desktop, as a flake

A cleaned copy of the desktop part of my NixOS configuration: Sway or SwayFX with Waybar, and base16 colours for the parts that one sees most. It is a showcase to read and to take pieces from, not a distribution. The sample machine `aurora` in `profiles/aurora-config.nix` is invented.

## What is worth a look

- `user/wm/sway/`: Sway through Home Manager. Key bindings, Waybar with its own metrics, notifications that can be moved and pinned to a monitor, Bluetooth headsets that become the default device.
- `patches/`: small patches for sway, wlroots, gamescope and swaync.
- `themes/` and `user/style/stylix.nix`: base16 themes, light and dark. One setting changes the colours of the bar, the launcher and the terminal, and switches GTK and Qt between light and dark. The login screen and btop keep their own look, and the lock screen has fixed colours (black, a purple ring) in `user/wm/sway/swayfx-config.nix` and `user/wm/sway/scripts/rofi-power-mode.sh`.
- `user/app/yazi/`: Yazi with the keys of a graphical file manager.
- `lib/`: settings live in `lib/defaults.nix`, a profile overrides them, modules look at the settings and never at which machine they run on.

## What was removed

- Whole modules that are not about the desktop. Settings and calls that led to them are gone too.
- Most comments. They stay in the patches, in theme files where they are upstream's credits, in the few files written for this copy, and where they are orders to shellcheck.
- My key bindings for daily programs, my monitors and my timings. What is here are general example values.

This form of the tree is put together by a script and by hand. I have not built it as a whole: expect to fix something when you do.

## Try it

1. Replace `system/hardware-configuration.nix` with the one of your machine (`nixos-generate-config --show-hardware-config`). The file here is a placeholder.
2. Edit `profiles/aurora-config.nix`. `hostname`, `username` and `name` have no default, every profile has to set them.
3. The sample user has no password. Set one before you switch (`users.users.NAME.initialHashedPassword`, or `passwd NAME` as root), otherwise you cannot log in.
4. Build the two halves: the system, and the home part (Home Manager, which does not have to be installed for this). You need Nix; the option turns flakes on for the one command. Neither command changes the running system:

```sh
nix --extra-experimental-features 'nix-command flakes' build -o result-system .#nixosConfigurations.aurora.config.system.build.toplevel
nix --extra-experimental-features 'nix-command flakes' build -o result-home .#homeConfigurations.aurora.activationPackage
```

## Credits

- The structure and most themes began as a fork of [LibrePhoenix/nixos-config](https://github.com/librephoenix/nixos-config).
- Each theme file names the author of its colour scheme, and what it is based on where upstream says so. Wallpapers are only links.
- `user/pkgs/nixos-snowflake-stylix.svg.mustache` is the NixOS logo with its colours replaced by theme colours. The logo was designed by Simon Frankau and revised by Tim Cuthbertson, [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), from [NixOS/nixos-artwork](https://github.com/NixOS/nixos-artwork).
- The `sine-web-panels` input is another project of mine.

License: GPL-3.0, see `LICENSE`. The logo keeps its own license.
