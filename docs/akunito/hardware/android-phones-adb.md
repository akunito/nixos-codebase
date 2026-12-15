---
id: hardware.android-phones-adb
summary: Reaching the Realme (USB) and Diego's Pixel 9a (wireless debugging) over adb from DESK, pairing, and Edge remote DevTools
tags: [android, adb, pixel, realme, devtools, testing]
date: 2026-11-24
status: published
---

# Android phones over adb (DESK, LAPTOP_X13)

How Claude reaches the test phones from DESK for hand tests (installed PWAs, Plane, babybuddy). No secrets live here. A pairing code is used once and never written down. The trust is the adb key in `~/.android/adbkey` on DESK, which is never read, copied or printed.

| Phone | Link | adb serial | Browser with DevTools |
|---|---|---|---|
| Realme GT2 (RMX3311, Android, 1080×2400, DPR 3) | USB (DESK hub) | `603a358f` | Edge Canary owns `chrome_devtools_remote` |
| Pixel 9a (Diego's, Android 17, 1080×2424, 420 dpi) | Wi-Fi, wireless debugging | `<ip>:<port>` (changes) | Edge Canary + Chrome installed |

## Pixel 9a over Wi-Fi (wireless debugging)

DESK and the phone must be on the home LAN (192.168.8.0/24; the Pixel had `192.168.8.195` from DHCP on 2026-11-24, which may change).

1. Diego: Settings → System → Developer options → Wireless debugging → on. The screen shows `IPv4 <ip>:<connect port>`. The connect port changes every time wireless debugging is toggled or the phone reboots.
2. **Already paired** (DESK appears under "Paired devices" on the phone): `adb connect <ip>:<connect port>`. No code needed.
3. **Not paired** (the list is empty, or `adb connect` says `failed to connect` while the port is open): Diego taps "Pair device with pairing code" and keeps that dialog open. He gives the six-digit code. The dialog's pairing port differs from the connect port. If he does not give it, find it with `nmap -Pn -p 30000-49999 --min-rate 3000 <ip>`: two open ports, the connect port plus the pairing port. Then run `adb pair <ip>:<pairing port> <code>` and `adb connect <ip>:<connect port>`. DESK was paired on 2026-11-24 (guid `adb-62271JEBF09264-…`).
4. Check with `adb devices -l`: `model:Pixel_9a device:tegu`.

Gotchas, measured 2026-11-24:
- DESK's adb (android-tools 37.0.0p1) is built **without mDNS** (`adb mdns check` → "not supported"), so the phone is never discovered automatically. Always use IP and port.
- `failed to connect to '<ip>:<port>': No route to host` on the first try was the phone's Wi-Fi asleep. A `ping` woke it and the next error was the real one (not paired).
- If several devices are attached, always pass `-s <serial>`. The Realme stays on USB at the same time.
- The pairing dialog on Android 17 may show an **mDNS hostname** (`Android_VKIP9PQ8.local:37377`) instead of an IP. adb cannot resolve it, but the host can: `getent hosts Android_VKIP9PQ8.local` (or `avahi-resolve -n …`) → `192.168.8.199` on 2026-11-26. Then `adb pair <ip>:<pairing port> <code>` as usual.
- **LAPTOP_X13 is paired too** (2026-11-26, same guid, X13's own `~/.android/adbkey`; adb 1.0.41, also no mDNS). Each host pairs separately. A home-made Python connect-scan of 30000–49999 (400 threads, 0.3 s timeout) found nothing although the connect port was 46745, so use the `nmap` line above or read the port from the screen.
- The Pixel runs **stock Android 17** (`google/tegu/tegu:17/CP3A.261005.005`, release-keys), not GrapheneOS (checked 2026-11-26).
- **IP unknown** (old ones dead, 2026-11-28 the Pixel had moved to `192.168.8.213`): `nmap -sn -n 192.168.8.0/24` for live hosts, then `nmap -Pn -n -p 30000-49999 --min-rate 3000 --open <candidates>`; the one with a single open high port is the Pixel (pairing persisted, `adb connect` worked with no code).
- Diego can turn wireless debugging off when done. Pairing survives that; only the connect port changes.

## Realme over USB

`adb -s 603a358f …`. If it disappears after a DESK suspend: `adb kill-server; adb start-server`. This drops every `adb reverse` and `adb forward`, including the babybuddy session's, so tell that session. Nav-bar settings for viewport tests are in the plane-up memory.

## Remote DevTools (Edge on Android)

```bash
adb -s <serial> forward tcp:9333 localabstract:chrome_devtools_remote   # Edge Canary on both phones
curl -s localhost:9333/json/version; curl -s localhost:9333/json/list   # targets
adb -s <serial> forward --remove tcp:9333                                # always remove afterwards
```
`chrome_devtools_remote_<pid>` is Chrome, not Edge. `Page.navigate` on a background tab hangs. Open URLs with `adb shell am start -a android.intent.action.VIEW -d <url> -p com.microsoft.emmx.canary` instead. A CDP helper that runs `Runtime.evaluate` lives in the babybuddy repo (`tests/cdp.mjs`).
