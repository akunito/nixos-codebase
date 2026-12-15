---
id: keybindings.mouse-button-mapping
summary: Mouse side buttons on Sway (keyd) — Zowie FK1-DW + spare DeathAdder V3, profiles in keyd-devices.json edited in the sway-apps Keypad page; Ctrl+Alt hold and mic mute.
tags: [keyd, mouse, keybindings, mic, sway-apps, keypad]
related_files:
  - user/wm/sway/apps/keyd-devices.json
  - system/wm/keyd.nix
  - user/wm/sway/sway-apps/sway_apps/keypad.py
  - user/wm/sway/sway-apps/sway_apps/gui/panels_keypad.py
  - user/wm/sway/scripts/mic-toggle.sh
date: 2026-11-25
status: published
---

# Mouse Button Mapping

The mouse is a keypad device like the Razer Tartarus (SWAY-18, SWAY-25 for the mouse): its keyd profiles live in `user/wm/sway/apps/keyd-devices.json`, device `mouse`; `system/wm/keyd.nix` builds each profile into `/etc/keypad/mouse/<profile>` and `/etc/keyd/mouse.conf` includes the live one. keyd's `"*"` wildcard only matches keyboards, so a mouse is only remapped when its `vendor:product` is in that device's `ids`.

## Devices

| Mouse | id | Rear side button | Front side button |
|---|---|---|---|
| Zowie FK1-DW (since 2026-11-25) | `04a5:800a` receiver (the dock also shows as 800a), `04a5:8014` the mouse on its USB-C cable | `mouse1` (BTN_SIDE) | `mouse2` (BTN_EXTRA) |
| Razer DeathAdder V3 (spare) | `1532:00b2` | on-board remap: `space` | firmware: Hyper+M (`control+alt+meta` + `m`) |

Codes measured with evdev on 2026-11-25 (Zowie) and `keyd monitor` on 2026-11-13 (Razer). The Zowie has no on-board remap and no software; its polling rate is set with the button under it (measured 1000 Hz on the receiver, 2026-11-25).

## Profiles

| Profile | Rear | Front | Default on |
|---|---|---|---|
| `ctrl_alt_mic` — Ctrl+Alt + mic | `overload(combo_C_A, noop)`: holds Ctrl+Alt (noop on release, no stray Esc) | Hyper+Shift+F12 = `mic-toggle` | every machine, when no valid choice is saved in `/var/lib/keypad/mouse.profile` |
| `native` | Zowie: back · spare Razer: Space | Zowie: forward · spare Razer: Hyper+M = Mission Center | — |

Browser back/forward are not wanted (Diego, 2026-11-25). The `[control+alt+meta] m = C-A-M-S-f12` composite layer keeps the spare DeathAdder's front button doing the same; the Keypad page only edits the drawn buttons and leaves the layers alone. On Sway Hyper+M is Mission Center: only the mouse's Hyper+M becomes Hyper+Shift+F12. W11: AkuWM `k-mic`.

## Editing

- GUI: sway-apps → Keypad, pick **Mouse (Zowie FK1-DW)** in the header drop-down, click the wheel or a side button (left/right are drawn but not mappable: one wrong Use now would leave no click), type a keyd action (`C-a`, `macro(C-c 50ms C-v)`, `overload(shift, esc)`; `command()` is refused, it runs as root). Save, then Deploy (install.sh builds the profile files), then **Use now**.
- CLI: `sway-apps keypad set mouse rear C-a [--profile ctrl_alt_mic]`, `sway-apps keypad use mouse native`, `sway-apps keypad profiles`.
- Switching a deployed profile is instant: `sudo -n keypad-profile set mouse <profile>` (keyd reload, no rebuild).

## Checks

- `tests/test_keypad.py` (data and model), `sway-apps-e2e -k keypad` (GUI page, nested sway).
- `tests/live/mic_button.py` — a pointer-only fake Zowie and a keyboard fake DeathAdder grabbed by keyd, both mute and unmute the real source. Ask Diego first (tests/live/README).
- By hand: `sudo keyd monitor`, press the button, see what keyd emits; `journalctl -u keyd` for grab/parse errors.
