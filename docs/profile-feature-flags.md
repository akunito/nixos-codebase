---
id: docs.profile-feature-flags
summary: Guide to creating and using feature flags for profile-specific module enabling. Explains the pattern of setting defaults to false and enabling features only in specific profiles.
tags: [profiles, feature-flags, modules, nixos, home-manager, configuration, best-practices]
related_files:
  - lib/defaults.nix
  - profiles/DESK-config.nix
  - profiles/LAPTOP-config.nix
key_files:
  - lib/defaults.nix
  - profiles/*-config.nix
activation_hints:
  - When creating a new module that should only be enabled for specific profiles
  - When adding a new feature that shouldn't be enabled by default
  - When deciding whether to enable a module in a profile
---

# Profile Feature Flags Pattern

## Overview

When creating a new module or feature that should only be enabled for specific profiles (like DESK or LAPTOP), use the **feature flag pattern**: set the feature to `false` by default in `lib/defaults.nix`, and enable it only in the profiles that need it.

## Why Use Feature Flags?

- **Opt-in by default**: Features are disabled unless explicitly enabled
- **Profile-specific control**: Each profile can independently enable/disable features
- **Clear intent**: Makes it obvious which profiles use which features
- **Easy maintenance**: Centralized defaults with profile overrides

## Pattern Structure

### Step 1: Define Default in `lib/defaults.nix`

Add your feature flag to the appropriate settings section (`systemSettings` or `userSettings`) with a default value of `false`:

```nix
# In lib/defaults.nix

systemSettings = {
  # ... other settings ...
  
  # New feature - disabled by default
  newFeatureEnable = false;
};

# OR for user-level features:

userSettings = {
  # ... other settings ...
  
  # New user feature - disabled by default
  newUserFeatureEnable = false;
};
```

### Step 2: Use the Flag in Your Module

In your module file, conditionally enable the feature based on the flag:

```nix
# In user/app/newfeature/newfeature.nix

{ config, pkgs, lib, systemSettings, ... }:

{
  # Only enable if the flag is set to true
  programs.newFeature = lib.mkIf systemSettings.newFeatureEnable {
    enable = true;
    # ... configuration ...
  };
}
```

### Step 3: Enable in Specific Profiles

In the profile configuration files (e.g., `profiles/DESK-config.nix`), override the default to enable the feature:

```nix
# In profiles/DESK-config.nix

{
  systemSettings = {
    # ... other settings ...
    
    # Enable new feature for DESK profile
    newFeatureEnable = true;
  };
}
```

## Real-World Examples

### Example 1: NixVim (User Module)

**Default (disabled):**
```nix
# lib/defaults.nix
userSettings = {
  nixvimEnabled = false;  # Disabled by default
};
```

**Profile override (enabled for DESK and LAPTOP):**
```nix
# profiles/DESK-config.nix
systemSettings = {
  nixvimEnabled = true;  # Enable for desktop
};

# profiles/LAPTOP-config.nix
systemSettings = {
  nixvimEnabled = true;  # Enable for laptop
};
```

**Module usage:**
```nix
# user/app/nixvim/nixvim.nix
{ config, pkgs, lib, systemSettings, ... }:

{
  programs.nixvim = lib.mkIf systemSettings.nixvimEnabled {
    enable = true;
    # ... configuration ...
  };
}
```

### Example 2: SwayFX for DESK (System Module)

**Default (disabled):**
```nix
# lib/defaults.nix
systemSettings = {
  enableSwayForDESK = false;  # Disabled by default
};
```

**Profile override (enabled only for DESK):**
```nix
# profiles/DESK-config.nix
systemSettings = {
  enableSwayForDESK = true;  # Only enable for DESK profile
};
```

**Module usage:**
```nix
# user/wm/sway/default.nix
{ lib, systemSettings, ... }:

{
  imports = lib.optionals (systemSettings.enableSwayForDESK == true) [
    ./swayfx-config.nix
    # ... other Sway modules ...
  ];
}
```

### Example 3: Multiple Feature Flags

**Defaults:**
```nix
# lib/defaults.nix
systemSettings = {
  aichatEnable = false;
  lmstudioEnabled = false;
  sunshineEnable = false;
  sambaEnable = false;
};
```

**Profile-specific enabling:**
```nix
# profiles/DESK-config.nix
systemSettings = {
  aichatEnable = true;      # Enable for desktop
  lmstudioEnabled = true;   # Enable for desktop
  sunshineEnable = true;    # Enable for desktop
  sambaEnable = true;       # Enable for desktop
};

# profiles/LAPTOP-config.nix
systemSettings = {
  aichatEnable = true;      # Enable for laptop
  sunshineEnable = true;    # Enable for laptop
  # lmstudioEnabled = false; # Not needed on laptop (uses default)
  # sambaEnable = false;     # Not needed on laptop (uses default)
};
```

## Naming Conventions

Use consistent naming patterns for feature flags:

- **Boolean flags**: Use `featureNameEnable` or `featureNameEnabled`
  - `aichatEnable`
  - `nixvimEnabled`
  - `sunshineEnable`
  - `sambaEnable`

- **Be consistent**: Choose one pattern (`Enable` vs `Enabled`) and stick with it, or follow existing patterns in the codebase

## Best Practices

### 1. Always Default to `false`

✅ **Good:**
```nix
systemSettings = {
  newFeatureEnable = false;  # Opt-in by default
};
```

❌ **Bad:**
```nix
systemSettings = {
  newFeatureEnable = true;  # Don't enable by default
};
```

### 2. Use Descriptive Names

✅ **Good:**
```nix
enableSwayForDESK = true;  # Clear what it does and where
```

❌ **Bad:**
```nix
sway = true;  # Too vague
```

### 3. Document in Profile Configs

Add comments explaining why a feature is enabled/disabled:

```nix
# profiles/DESK-config.nix
systemSettings = {
  # Enable SwayFX as second WM option alongside Plasma6
  enableSwayForDESK = true;
  
  # Enable NixVim for Cursor IDE-like experience
  nixvimEnabled = true;
  
  # Disable Samba on laptop (not needed)
  sambaEnable = false;
};
```

### 4. Use `lib.mkIf` for Conditional Enabling

✅ **Good:**
```nix
programs.newFeature = lib.mkIf systemSettings.newFeatureEnable {
  enable = true;
  # ... config ...
};
```

❌ **Bad:**
```nix
programs.newFeature = {
  enable = systemSettings.newFeatureEnable;  # Less clear
  # ... config ...
};
```

### 5. Group Related Flags

Keep related feature flags together in the defaults file:

```nix
# lib/defaults.nix
systemSettings = {
  # AI/ML Features
  aichatEnable = false;
  lmstudioEnabled = false;
  
  # Gaming Features
  sunshineEnable = false;
  gamemodeEnable = false;
  
  # Network Features
  sambaEnable = false;
  wireguardEnable = false;
};
```

## Common Patterns

### Pattern 1: Import Conditional Modules

```nix
# user/wm/sway/default.nix
{ lib, systemSettings, ... }:

{
  imports = lib.optionals systemSettings.enableSwayForDESK [
    ./swayfx-config.nix
    ./waybar.nix
  ];
}
```

### Pattern 2: Conditional Service/Program

```nix
# user/app/newfeature/newfeature.nix
{ config, pkgs, lib, systemSettings, ... }:

{
  programs.newFeature = lib.mkIf systemSettings.newFeatureEnable {
    enable = true;
    settings = {
      # ... configuration ...
    };
  };
}
```

### Pattern 3: Conditional Package Installation

```nix
# In profile config
systemSettings = {
  newFeatureEnable = true;
};

# In module
{ config, pkgs, lib, systemSettings, ... }:

{
  home.packages = lib.optionals systemSettings.newFeatureEnable [
    pkgs.newFeaturePackage
  ];
}
```

## When to Use Feature Flags

**Use feature flags when:**
- ✅ Feature should be opt-in (not enabled by default)
- ✅ Feature is only needed on specific profiles
- ✅ Feature has significant dependencies or overhead
- ✅ Feature is experimental or optional

**Don't use feature flags when:**
- ❌ Feature is core functionality needed everywhere
- ❌ Feature is always enabled (just configure it directly)
- ❌ Feature is a small, lightweight addition

## Migration Example

If you have an existing module that's always enabled and want to make it profile-specific:

**Before:**
```nix
# user/app/oldfeature/oldfeature.nix
{ config, pkgs, ... }:

{
  programs.oldFeature = {
    enable = true;  # Always enabled
    # ... config ...
  };
}
```

**After:**
```nix
# Step 1: Add flag to lib/defaults.nix
systemSettings = {
  oldFeatureEnable = false;  # Disable by default
};

# Step 2: Update module
# user/app/oldfeature/oldfeature.nix
{ config, pkgs, lib, systemSettings, ... }:

{
  programs.oldFeature = lib.mkIf systemSettings.oldFeatureEnable {
    enable = true;  # Only if flag is true
    # ... config ...
  };
}

# Step 3: Enable in specific profiles
# profiles/DESK-config.nix
systemSettings = {
  oldFeatureEnable = true;  # Enable for DESK
};
```

## Flag Reference: Sway Output Ownership

| Flag | Default | On in | Effect |
|------|---------|-------|--------|
| `bootEspPrivate` | `false` | VPS_PROD, LAPTOP_X13 | Forces `fmask=0077,dmask=0077` on the vfat `bootMountPath` (the generated hardware config copies the live 0022, leaving `/boot/loader/random-seed` world-readable). Only for a vfat ESP: LAPTOP_YOGA's `/boot` is ext4 inside LUKS. Implemented in `profiles/work/configuration.nix` and `profiles/vps/base.nix`; applies from the next boot. |
| `nvmeNoAcpi` | `false` | — | `nvme.noacpi=1`: drops the platform "simple suspend" quirk (host-managed low-power state across s2idle instead of D3). On X13 (WD SN730) it HUNG the first s2idle resume (2026-10-23, AINF-478): do not use on that drive. |
| `nvmeApstDisable` | `false` | — | `nvme_core.default_ps_max_latency_us=0` (APST off, more idle draw). Considered for X13 (AINF-478) and dropped before any s2idle test: with the simple-suspend quirk APST is not on the resume path (reasoned, not measured). |
| `swayAppsOwnsOutputs` | `false` | DESK, LAPTOP_X13 | sway-apps is the only writer of the output layout: `output "<make model serial>" {mode, position, scale, transform, adaptive_sync, enable/disable}` and `xwayland_dpi` are rendered into `~/.config/sway/sway-apps.conf` from `settings.displays` in `user/wm/sway/apps/<PROFILE>.json`. kanshi (`kanshi.nix`), the `include ~/.config/sway/outputs` line and the enableSwayForDESK kanshi restart are dropped. Needs `swayAppsEnable`. Edit through the GUI Monitors canvas (Apply, then Keep within 15 s or it reverts) or `sway-apps displays …` (`list`, `exact-scales`, `set`, `keep`, `revert`, `import-nwg`, `save-live`, `dpi`). |
| `swayXwaylandZeroScaling` | `false` | DESK, LAPTOP_X13 | Patched wlroots + sway: X11 at physical pixels. `swayXwaylandDpi` (DESK 144, X13 106) is only the default when the profile JSON sets no `xwayland_dpi`; the include emits `xwayland_dpi` only on machines with this flag (an unpatched sway rejects it). |
| `swayWindowStacking` | `false` | DESK, LAPTOP_X13 | Local sway patch `patches/sway-window-stacking.patch` (see `docs/patches.md`): peek (`lift_tiled_on_press`), `pin` band, `z raise|lower`, `window:move` events for floating drag/resize. Bindings: Hyper+wheel = z raise/lower, Hyper+middle click = pin toggle (window under the pointer). Rebuilds sway; relogin. |

Gotchas: `swaymsg reload` resets every output to the config and drops runtime `output` changes (measured 2026-10-14, nested sway 1.11), so a live change is only durable after Keep regenerates the include. The HM activation regenerates the include before HM's sway reload (`onFilesChange`), otherwise a deploy would reload against the old include and drop the layout. X13's lid script still disables eDP-1 with swaymsg; sway-apps never saves that runtime state, and when no output is left active (lid closed, dock unplugged) the watch daemon enables the connected ones (what kanshi's `output * enable` did).

## Flag Reference: Docker Rootless on Workstations

AINF-407, plan `docs/akunito/plans/docker-rootless-workstations.md`.

| Flag | Default | On in | Effect |
|---|---|---|---|
| `dockerRootlessEnable` (user) | `false` | DESK, LAPTOP_X13, NAS_PROD, VPS_PROD | Rootless daemon; coexists with `dockerEnable` (hybrid). On workstations it comes from `system/app/docker-rootless-workstation.nix`: `ip=127.0.0.1` default bind, no forced DNS, linger, the user's `docker.service` started at activation. |
| `dockerRootRequiresSudo` (user) | `false` | DESK, LAPTOP_X13 | The user is not in the root-equivalent `docker` group; the root daemon is socket-activated only and reached with `sudo docker`. |
| `dockerRootlessHostLoopback` (system) | `true` | off on DESK, LAPTOP_X13 | `false` sets rootlesskit `--disable-host-loopback`: containers cannot reach the host's 127.0.0.1 via 10.0.2.2. |
| `reaSandboxEnable` (system) | `false` | DESK, LAPTOP_X13 | REA sandbox (AINF-408): `rea-case`/`rea-cli`/`rea-run`/`rea-claude`/`claude-raw` (`user/app/rea/rea.nix`), the Nix-built image (Ghidra 12.1.4 + tools, `user/app/rea/image.nix`) and the `noexec,nosuid,nodev` bind mount of `~/rea/cases` (`system/app/rea-cases-mount.nix`). Needs `dockerRootlessEnable` + `dockerRootlessKrunEnable`. |
| `dockerRootlessKrunEnable` (system) | `false` | DESK, LAPTOP_X13 | Registers the `krun` runtime (crun + libkrun from pkgs-unstable): `docker run --runtime krun` runs the container in its own KVM microVM. |

## Flag Reference: Tailscale roaming toggle (2026-11-12)

Design, variant matrix and live results: `docs/akunito/plans/dns-fail-open-roaming.md`. Logic: `system/app/tailscale-lan-toggle.sh`; decision test: `scripts/tests/tailscale-lan-toggle-test.sh`.

| Flag | Default | On in | Effect |
|---|---|---|---|
| `tailscaleLanAutoToggle` | `false` | LAPTOP_X13, LAPTOP_A, DESK (off again in DESK_VMDESK, DESK_A_DEV) | `tailscale-lan-toggle` owns accept-routes/accept-dns: both off on the home uplink; away, accept-dns on only while the public resolvers answer directly and quad-100 answers, accept-routes on unless a subnet home advertises is on-link. NM dispatcher + 2-min timer. `tailscale-lan-toggle --dry-run` prints facts and decision. |
| `tailscaleLanRoutedSubnets` | `[ ]` | LAPTOP_X13, LAPTOP_A, DESK (`192.168.20.0/24`) | Subnets home advertises besides `tailscaleLanSubnet`; accept-routes stays off while one is on-link. |
| `tailscaleLanForeignWifiMetric` | `0` | LAPTOP_X13, DESK (`50`) | With a home default route and a non-home wifi default route both present, the wifi gets at most this route metric at runtime once the home link has failed to reach the internet twice 10 s apart and the wifi does reach it; restored when the home WAN answers again 90 s later. Read only by the toggle; with the toggle on it needs loose rpfilter (asserted). The hotspot stays connected after the hand-back, and IPv6 keeps using it when the home LAN has none. |
| `tailscaleLanDnsProbeResolvers` | `1.1.1.1 9.9.9.9` | — | Asked directly (UDP, then DoH) before accept-dns goes on, and pinged through a link to judge its WAN; keep in step with `headscaleDnsGlobal`. |

## Flag Reference: Gitea origin, build farm, store sweep (AINF-505)

Design: `docs/akunito/plans/nix-build-farm-vps-v2.md`, `-v3-gitea.md`; runbook `docs/akunito/infrastructure/services/nix-build-farm.md`.

| Flag | Default | On in | Effect |
|---|---|---|---|
| `giteaClientEnable` | `false` | all 9 profiles | `system/security/gitea-client.nix`: pins Gitea's RSA + ed25519 host keys in `programs.ssh.knownHosts` (bare alias and `[host]:2223` spellings, tailnet/loopback/WireGuard IPs) so the deploy chain's BatchMode fetch from origin = Gitea never dies on an unknown key. `giteaClientHost/Port/HostAliases` tune the names. |
| `giteaPackagePin` | `false` | VPS_PROD | `system/app/gitea.nix`: gitea PACKAGE from the fixed flake input `nixpkgs-gitea` (1.27.3, never in `nixBuildFarmUpdateInputs`); the module stays the system's. A nixpkgs-stable bump (28.4.0 since `8c5f4a7`, forward-only DB migrations) does not upgrade Gitea; eval fails if the input yields anything but 1.27.x. `settings.server.DOMAIN` only while the module declares it (gitea restarts once when a lock with the 28 module lands). 1.27.3 gets no further security fixes. Lift = AINF-638, when the `docs/akunito/plans/gitea-28-migration.md` cutover is done. Row in `docs/akunito/infrastructure/package-pins.md`. |
| `giteaRehearsalEnable` | `false` | VPS_PROD (until the AINF-638 cutover) | `system/app/gitea-rehearsal.nix`: throwaway NixOS container `gitea28` (veth 10.250.28.1↔.2, no egress, own PostgreSQL 17) running the host's Gitea settings on a COPY of the data; never autostarted (a failing container would fail post-deploy-check and roll the lock back) — `nixos-container start gitea28` by hand; its gitea unit starts by hand after the restore; eval warning while nixpkgs-stable still has 1.27.x. Host side under the flag: mangle rules drop NEW packets from `ve-gitea28` and anything forwarded to/from it. Host gitea/postgresql units identical on vs off; firewall only gains those lines (2026-12-02). Runbook: `docs/akunito/plans/gitea-28-migration-runbook.md` §4. |
| `giteaRehearsalPhase` | `"upgrade"` | — | `"upgrade"`: container on nixpkgs-stable (28.x), `/var/lib/gitea28` + DB `gitea28` (the cutover's paths). `"rollback"`: same stable module with `nixpkgs-gitea`'s package (1.27.3, as production under `giteaPackagePin`), `/var/lib/gitea` + DB `gitea` (proves the DB lock and 1.27.3 on untouched data). |
| `nixBinaryCacheServeEnable` | `false` | DESK, VPS_PROD | harmonia serves this host's store on port 5000 (tailscale0 only). On the VPS the rootless-docker uid is refused on lo (`firewallContainerLoopbackBlockPorts`). |
| `firewallEgressObserveEnable` | `false` | VPS_PROD | AINF-498 phase 1: LOG (prefix `egress-odd: `) + count (`host_egress_odd_new_total`) NEW public connections of the rootless-docker uid to ports outside `firewallEgressExpectedTcpPorts` / `firewallEgressExpectedUdpPorts`; never drops. |
| `nixBuildFarmEnable` | `false` | VPS_PROD | `system/app/nix-build-farm.nix` + `scripts/nix-farm.sh`: user `nix-farm`, read-only Gitea deploy key, git-crypt key copy, poll `nixBuildFarmPollSeconds` (60) of `nixBuildFarmRepo`/`Branch`, builds every `nixBuildFarmProfiles` toplevel with `nixBuildFarmCores` (4) / `MaxJobs` (1), keeps `nixBuildFarmKeepRevs` (3) gcroots per profile, skips below `nixBuildFarmMinFreeGB` (50), evaluator capped by `nixBuildFarmMemoryMax` (12G). Build-only in phase 1. |
| `lockRolloutEnable` | `false` | DESK | AINF-637 phase 6: `lock-rollout` CLI (`system/app/lock-rollout.nix`, `scripts/lock-rollout` copied into the store): forced flake.lock rollout — farm candidate (`nix-farm-candidate-now` on the VPS) → DESK uncommitted + `install.sh -s` → one confirmation → lock-only commit pushed to main → NAS_PROD (16:00–22:00) → VPS_PROD, each ring waiting for `deployed` in the farm's rollout record; `--resume`, `--dry-run`, `status`, `abort`. Runbook: `docs/akunito/infrastructure/services/nix-build-farm.md` "Forcing an early lock rollout". |
| `nixBuildFarmCommit` | `false` | — (activation step 5) | The weekly run (`nixBuildFarmWeeklyEnable`, Fri 13:00) commits the green candidate `flake.lock` to main as the nix-farm user and builds that commit (per-profile status = its rev + lock), opening a `weekly` rollout record. Off = observation (candidate built, reported, not committed). Never commits a lock listed as reverted. Checklist: `docs/akunito/infrastructure/services/nix-build-farm.md` "Turning on the staged rollout". |
| `nixBuildFarmRevert` | `false` | — (activation step 4) | AINF-637 phase 7: the rollout collector reverts a `failed` gate ring of the bot's `weekly` lock — one lock-only commit (main's tree + the saved previous lock) pushed with the nix-farm push key, record `mode: revert`, one Telegram line; once per record; refused (one line) for a human lock, a lock a human moved or re-committed, a lock-rollout candidate's lock, a missing `prev.lock`, a failure of informational rings only. Off = `would_revert` recorded only. |
| `nixBuildFarmRolloutAlerts` | `false` | — (activation step 1) | AINF-637 phase 7: Telegram when a rollout record turns `done` and once when it is still rolling after 48 h (missing gate rings, cooldown stamps). The `stalled` mark in the record (waybar tooltip) is written either way. |
| `nixStoreSourceSweepEnable` | `false` | DESK, VPS_PROD | `system/security/store-source-sweep.nix`: `keep-derivations = false` + hourly root sweep deleting every `/nix/store/*-source` that holds `secrets/domains.nix` (a flake eval copies the DECRYPTED checkout into the store; 34 copies on the VPS and 13 on DESK on 2026-10-24, servable by harmonia). Metric `nix_store_secrets_copies`, alert `NixStoreSecretsCopies`. Mandatory wherever `nixBinaryCacheServeEnable` is on. |
| `autoSystemDeployEnable` | `false` | VPS_PROD (Fri 17:00), NAS_PROD (Fri 16:30), LAPTOP_A, LAPTOP_YOGA, DESK_A | `system/security/auto-deploy.nix` + `scripts/autoSystemDeploy.sh`: fetch origin main with a per-host read-only deploy key (`dotfiles-deploy-pubkey`), refuse if the checkout has local commits or changes beyond `system/hardware-configuration.nix`, reset to main, skip if already deployed, wait for `farm.local` to report the rev built (`autoSystemDeployRequireFarm`), hardware-config regen with the old autoSystemUpdate guards, switch, home-manager as the owner, then `scripts/post-deploy-check.sh`; critical failures → switch back to the previous generation, re-check, Telegram, cooldown stamp `/var/lib/auto-deploy/cooldown`. `autoSystemDeployInstallFlags` (`-d`), `OnCalendar`, `User`, `RetryEvery` (laptops, `3h` from LAPTOP-base: retry + resume kick + AC, and deploy only when main's flake.lock moved or the last deploy is older than `autoSystemDeployMinAgeDays` = 6), `FarmProfile` (farm status to trust for a profile the farm does not build: LAPTOP_YOGA → LAPTOP_A). Enabled also on LAPTOP_A, LAPTOP_YOGA, DESK_A (Fri 18:30, owner aga); LAPTOP_X13 off since 2026-10-25 (waybar click only, like DESK). Never `-u`. Replaces `autoSystemUpdate*`. |
| `autoSystemDeployLockGate` | `"off"` | NAS_PROD, VPS_PROD, DESK_A, LAPTOP_A, LAPTOP_YOGA (`"log"`) | AINF-637 staged lock rollout (`docs/akunito/plans/lock-rollout.md` §3.3): when main's `flake.lock` differs from the deployed one, read the farm's rollout record and decide hold/pass (fail closed when the index is unreachable or describes another lock; a `revert` record holds). `log` = one log line + `autodeploy_gate.prom`, nothing held. `enforce` = a hold is exit 75 before the checkout is touched, `nixos_autodeploy_lock_gate_held 1`, one Telegram line per node and lock (laptop mode: after 7 days held; forced runs: every time); `dotfiles-deploy-now --accept-lock SHA` (forced only) passes it for main's lock. With `autoSystemDeployLockAfter` (rings that must be `confirmed`/`n/a` first: VPS `[ "NAS_PROD" ]`, DESK_A and laptops `[ "VPS_PROD" ]`; forced runs accept `deployed`) and `autoSystemDeployLockMinAgeHours` (scheduled runs only: DESK_A 26, laptops 44). `enforce` is activation step 3. |
| `autoSystemDeployRecheckAfterHours` | `null` | NAS_PROD, VPS_PROD (`4`) | AINF-637 second pass (plan §3.4): `autoSystemDeploy-recheck.timer` (hourly at :40) runs `scripts/autoSystemDeploy-recheck.sh`; once `/var/lib/auto-deploy/lock-status.json` has said `deployed` for this many hours, `post-deploy-check.sh` runs again under `systemd-inhibit --what=sleep` with the pre-switch failed units ignored and only units failed after the deploy counted. Green → phase `confirmed`; red → `suspect` + one Telegram line per lock, retried hourly (a later green → `confirmed`); network-degraded decides nothing. Never rolls back or reverts. `null` = no unit. |
| `autoSystemDeployRecheckWindow` | `null` | NAS_PROD (`"16:30-22:30"`) | `"HH:MM-HH:MM"` (same day, asserted) the second pass may run in; outside it the hourly run exits at once. The NAS sleeps 23:00–16:00; nas-suspend's root `systemctl suspend` most likely overrides the sleep inhibitor (systemctl skips the inhibitor check for root; not measured), so the window is what keeps the pass away from 23:00. |
| `rebootNoticeEnable` | `false` | NAS_PROD, VPS_PROD | AINF-637 phase 5 (plan §5), node side, needs `prometheusHostHealthEnable`: host-health runs `scripts/reboot-signal.sh` every minute → `nixos_reboot_required{reason}` (kernel, modules, params; docker-restart when the running rootless dockerd is not the configured one), `nixos_boot_pending{part}` (initrd, firmware: note only) and `nixos_reboot_state{profile,reasons,booted_kernel,configured_kernel,…,blocked_lock,boot_time,since}` = write time. Compares `/run/booted-system` with the system profile, not `/run/current-system`. autoSystemDeploy adds the reboot line to the deploy note (info, status unchanged). |
| `rebootTicketEnable` | `false` | VPS_PROD | `system/app/reboot-ticket.nix` + `scripts/reboot-ticket.py`, every 30 min, DynamicUser, Plane key by `LoadCredential` from `/etc/secrets/claude-mcp.env`, Telegram through the infra-bot relay `POST /deploy`: one AINF ticket per profile in `rebootTicketProfiles` (`[ "NAS_PROD" "VPS_PROD" ]`) and need (`[reboot] …`, `[deploy] … needs a boot-mode deploy`), opened after `rebootTicketHoldHours` (1), due in `rebootTicketDueDays` (7), body + `rebootTicketChecklists.<P>`; Plane only on transitions; adopts hand-made `[reboot] <P>:` tickets. |

Gotchas measured 2026-10-24: `nix build --out-link` into a root-owned directory fails for the farm user ("Permission denied") — the gcroot tree must belong to it; Gitea 1.27.3 does not generate a missing `SSH_SERVER_HOST_KEYS` file; with `HostKeyAlias` OpenSSH looks the key up under the bare alias; any absolute host path in a profile (DESK's old `pkiCertificates = /home/akunito/…`) makes it unevaluable on the farm.

## Flag Reference: NAS on-demand stacks and suspend sweep (AINF-526)

| Flag | Default | Effect |
|------|---------|--------|
| `nasOnDemandImageKeepProjects` | `[ ]` | On-demand stacks whose images `nas-svc` tags `nas-ondemand/*` so the reaper keeps them |
| `nasUnlistedSweepEnable` | `false` | Before suspend, take down running containers in no `nas*DockerProjects` list |
| `nasSweepExcludeContainers` | `[ ]` | Container names the sweep skips (own lifecycle) |
| `infraOnDemandAliases` | `{ }` | Extra names accepted by `/start` and `/stop` |
| `infraOnDemandLinks` | `{ }` | Service -> URL shown once started |
| `infraOnDemandStopConfirm` | `[ ]` | Services whose `/stop` asks to confirm |

## Flag Reference: Baby Buddy digest and feed-gap alert (AINF-578 phase 6)

- `babybuddyDigestEnable` (false), `babybuddyDigestTime` ("08:00", Europe/Warsaw): one message a day per child about the last complete day, in the IRIN topic of the PLANE Home group, posted by the Plane bot. Turn it on only after the Baby Buddy image with `manage.py evolution_digest` is deployed (`scripts/babybuddy/deploy.sh`); a rollback to an older image means turning it off.
- `babybuddyFeedGapAlertEnable` (false): every 10 min, an alert when no feed was logged for longer than the child's `feed_gap_h` target. No threshold = no message even when on. Built and off.
- Module `system/app/babybuddy-notify.nix`, imported by `profiles/vps/base.nix` when either is on; secret file `/etc/secrets/babybuddy-notify.env` holds the bot token only; the eval fails unless exactly one `planeBotChats` entry has an `IRIN` topic.

## Flag Reference: Cloudflare Access origin check

- `cfAccessVerifyEnable` (false): `system/app/cf-access-verify.nix`. It validates the Cloudflare Access JWT (`Cf-Access-Jwt-Assertion`) of every request to a `nginxLocalServices.<name>.cfAccessPublic = { host; port; }` server, the plain-HTTP loopback origin of a remotely-managed tunnel hostname. While it is off, no `cfAccessPublic` server is generated: it is the kill switch for every public Access origin.
  - `cfAccessVerifyPort` (3020): loopback. It must be in `firewallLoopbackNginxOnlyPorts`; an assertion enforces this. A `cfAccessPublic.port` must NOT be there (cloudflared connects to it).
  - `cfAccessVerifyTeam` (""): the `<team>` of `<team>.cloudflareaccess.com`; gives the issuer and the JWKS URL.
  - `cfAccessVerifyAud` (""): the AUD tag of the one Access application in front. One verifier instance serves one application.
  - `cfAccessVerifyUsers` ({}): Access email (ASCII only, matched after ASCII lowercasing, nothing stripped; any non-ASCII email is refused) → local user name, sent to the backend as `Remote-User`. Empty AUD or users: the unit refuses to start and the public server answers 500 (an eval warning says so).

## Flag Reference: Plasma homes with the Sway terminal setup (AINF-607, AINF-620)

User flags (all false by default), used by DESK_A_AKU (Diego's account on Aga's Plasma desktop). They only touch the Home Manager of the profile that sets them.

- `plasmaTmuxEnable`: `user/wm/plasma6/plasma6.nix` also imports `user/app/terminal/tmux.nix`, which only Sway imported. That brings tmux.conf, the tmux-server user service and resurrect/continuum persistence (sessions come back after a reboot). kitty already starts `kitty-tmux`.
- `plasmaGamingOverlaysEnable`: plasma6.nix also imports `mangohud.nix` and `vkbasalt.nix`. vkBasalt still needs `vkbasaltEnable`; Steam's FHS only gets the layer from the SYSTEM profile's flag.
- `terminalThemePlasmaEnable`: kitty colours and the tmux status pills come from `themes/<theme>/<theme>.yaml` through `lib/base16-palette.nix`, the same values as `config.lib.stylix.colors`, because stylix does not work under Plasma 6. kitty also runs with `hide_window_decorations yes`; move and resize it with Alt+drag. The tmux keybinding menus stay stylix-only, so Plasma keeps the hard-coded bind block.

## Flag Reference: Nolvus (AINF-699)

- `nolvusEnable` (system; DESK): `system/app/nolvus.nix`: `nolvus-dashboard` command = buildFHSEnv (dotnet-runtime_10 + CEF libs) that runs the sableeyed/NolvusDashboard Linux release extracted in `nolvusDashboardDir`; `programs.nix-ld` with Fluorine Manager's library list (Fluorine runs on the host, FUSE breaks inside bwrap); `nolvusInstanceDir` non-empty → tmpfiles `L /Nolvus` link to it (Wine MAX_PATH: instance path ≤ 13 chars). Plan: `docs/akunito/gaming/skyrim-nolvus-2026.md`.

## Flag Reference: shared game library (AINF-623)

Used by DESK_A (aga) and DESK_A_AKU (akunito): every game is installed once and set up for every gaming user.

- `sharedGamesEnable` (system): `system/app/shared-games.nix`: `sharedGamesDir` (default `/home/games`, same filesystem as the homes, so moving a game in is a rename) with mode 2770 root:gamers and default ACLs, a `/Games` link, the `gamers` group with members `sharedGamesUsers`, and `shared-games-perms-<user>` (boot + daily, runs as that user on their own files) to restore group access after installers or a 077 umask strip it.
- `lutrisSharedLibraryRegistry` (user): path to a games registry (a Nix list of games). `user/app/games/lutris-shared-library.nix` writes `<slug>-shared.yml`, upserts the `pga.db` row (keeps playtime) and installs each game's cover and banner. Proton is pinned through `user/app/games/gaming-pins.nix` (`PROTONPATH` = store path). A new game = one registry entry.
- `lutrisPrefixFixed` (user): `""` gives each game its own prefix `~/Games/<slug>`; a path puts every registry game in that one prefix.
- `sharedSteamLibraryEnable` (system, needs `sharedGamesEnable` + `steamPackEnable`; DESK_A, inherited by DESK_A_AKU): AINF-624 shared Steam library `<sharedGamesDir>/SteamLibrary`. `system/app/shared-steam-library.nix` creates it (root:gamers 2770 + default ACLs; `steamapps/compatdata` and `steamapps/shadercache` empty root:root 0755) and wraps Steam so that, inside each user's Steam namespace, those two dirs are bind-mounted from `~/.local/share/steam-shared-library/`: Proton prefixes (saves) and shader caches stay per user. The two dirs are immutable, and the wrapper refuses to start Steam (fail closed) for a library member when they are not intact or Proton / the Steam Linux Runtime sits in the shared library (Steamworks Shared and Steam Controller Configs only warn). `steam-shared-autoupdate-<user>` (timer, every 10 min, as each user on their own appmanifests, only while no Steam runs) sets every shared game to "update only when launched" (`AutoUpdateBehavior` 1). `user/app/games/steam-shared-library.nix` adds the library to each user's `libraryfolders.vdf` at every HM activation (skipped while that user's Steam runs). Existing games move in only with `scripts/steam-shared-library-migrate.sh` (dry run by default, renames only, undo script written before the first move; never Steam's "Move install folder"). Details: `docs/user-modules/gaming.md` (Shared Steam library).
- `gamingStackPinEnable` (user, needs `protongamesEnable`; DESK, DESK_A): AINF-615 pinned gaming stack, the same on every machine that sets it. GE-Proton and the umu Steam Linux Runtime come from `user/app/games/gaming-pins.nix` (by hash). Lutris gets `runners/wine/GE-Proton-pinned` as its wine default and runtime auto-update off, umu-run runs with `UMU_RUNTIME_UPDATE=0` on the pinned runtime, and Steam lists the pinned GE-Proton (`programs.steam.extraCompatPackages`). Details: `docs/user-modules/gaming.md` (Pinned gaming stack).
- `amdgpuStackPinEnable` (system, gpuType "amd"; meant for DESK and DESK_A): AINF-616 kernel + linux-firmware from the fixed flake input `nixpkgs-amdgpu` (`system/hardware/amdgpu-stack-pin.nix`, versions asserted from `system/hardware/amdgpu-stack-pins.nix`), so `-u` never moves them; Mesa stays on nixpkgs-stable with its series gated (`mesaSeries`). Bump: `scripts/amdgpu-stack-bump.sh`. Details: `docs/user-modules/gaming.md` (Pinned AMD GPU stack).
- `amdgpuPinCheckEnable` (system, VPS_PROD): AINF-616 weekly check (`system/app/amdgpu-pin-check.nix`, `scripts/amdgpu-pin-check.py`) that opens one Plane ticket `[amdgpu-pin] bump recommended` in AINF when the pin above should move. Tunables: `amdgpuPinCheckCalendar`, `amdgpuPinCheckMaxPatchBehind` (3), `amdgpuPinCheckMaxAgeDays` (28), `amdgpuPinCheckFirmwareDays` (60), `amdgpuPinCheckTelegram` (true). Details: `docs/user-modules/gaming.md` (Pinned AMD GPU stack).

## Flag Reference: game save sync (AINF-579)

Every Wine/Proton prefix and Bottles bottle links its save folders into `~/GameSaves` (`scripts/redirect-game-saves.sh`), so this one tree is synced to the NAS.

- `gameSavesHubEnable` (system, NAS_PROD): `system/app/gamesaves-hub.nix`. One hub per person under `gameSavesHubDir` (default `/mnt/ssdpool/workstation_backups/game-saves`, a dataset with 15-min ZFS snapshots): `<hub>/saves` is the synced tree, `<hub>/.unison` the server archives. `gameSavesHubKeys = { <hub> = [ "from=\"<tailnet IP>\" ssh-ed25519 …" ]; }`: each key is forced to a Unison server in a bubblewrap sandbox that sees only its own hub (keys log in as the NAS user, whose sshd AllowUsers is the only one); the sandbox sees only its hub and Unison's store closure.
- `gameSavesSyncEnable` (user): `user/app/games/gamesaves-sync.nix`. Two-way Unison `~/GameSaves` ↔ `gameSavesSyncHub` on `gameSavesSyncHost` (NAS over the tailnet, host key pinned by `gameSavesSyncHostKey`, login `gameSavesSyncHostUser` = the NAS's own user, whatever the local username; the key picks the hub): 3 min after the user manager starts, every 10 min, and when the user manager stops (shutdown; logout only without linger). `gameSavesSyncEnable` also pulls in `system/app/gamesaves-client.nix`, which orders `user@` after tailscaled/NetworkManager so that last sync still has a network. The newer file wins a conflict and the other one stays beside it as `<name> (conflict_on_YYYY-MM-DD)` (`-copyonconflict`); a delete-vs-modify conflict deletes the file and keeps the content only as `… (conflict_on_…_was_deleted)`, so rename it back by hand. Plain overwrites are backed up locally (`~/.local/share/gamesaves-sync/backups`) and on the hub (`<hub>/backups`). A run that would delete everything under one top-level bucket (`Documents`, `Local`, `LocalLow`, `Roaming`, `SavedGames`, one `-path` each) aborts; partial deletions propagate. After losing `~/.local/state/gamesaves-sync`, run `gamesaves-sync -ignorearchives` once. The activation creates `~/.ssh/gamesaves_ed25519` (no passphrase, usable only for that hub); add its `.pub` to `gameSavesHubKeys.<hub>` and deploy the NAS. New machine on an existing hub: register the key with ~/GameSaves still absent or empty, run `gamesaves-sync` once (pulls the hub), and only then run `scripts/redirect-game-saves.sh` on its prefixes; linking first lets fresh new-game slots win as the newer copy. Run by hand: `gamesaves-sync`. Log: `~/.local/state/gamesaves-sync/unison.log`.

## Flag Reference: user isolation on a shared machine (AINF-609, AINF-613)

On in DESK_A (system) and DESK_A_AKU (Home Manager); every default keeps the other profiles as they were. Audit and reasons: `docs/akunito/plans/desk-a-user-isolation-audit.md`, `docs/akunito/plans/desk-a-app-logins.md`.

- `resticWrapper` (system, default `true`): `false` drops the `cap_dac_read_search` restic binary (owner-only, reads any file). `home_backup` then gets `BACKUP_RESTIC_BIN=/run/current-system/sw/bin/restic` (the script defaults to the wrapper path); it backs up only its user's `$HOME`. `backupMonitoringEnable` needs the wrapper (asserted).
- `swapRandomEncryptionDevice` (system, default `null`): `/dev/disk/by-partuuid/…` (or by-id) of the swap partition. It becomes the only swap entry (`mkForce`, so the plain one that `install.sh`/autodeploy regenerate into `hardware-configuration.nix` is dropped), re-keyed from `/dev/urandom` at every boot. by-uuid/by-label are refused (the signature lives inside the mapping and changes every boot), and so are `hibernateEnable` and `swapFileEnable`; logind hibernate, hybrid sleep and suspend-then-hibernate are turned off (`systemd.sleep` Allow*=no).
- `coredumpStorageNone` (system, default `false`): `Storage=none` in coredump.conf. Crashes still reach the journal with a backtrace; no core file is kept. The 2G `ProcessSizeMax`/`ExternalSizeMax` cap (AINF-605) stays global.
- `sudoTimestampType` (system, default `"global"`): written next to `sudoTimestampTimeoutMinutes`. DESK_A: `"tty"` and 15 min (was global, 180). `pam_ssh_agent_auth` authenticates `sudo` over `ssh -A` on every call, so the timestamp does not matter there.
- `extraLoginUsers.*.uid` / `.umask` (system): `uid` pins the uid the account already has; `umask` (needs `uid`) adds `UMask=` to `user@<uid>.service`, which the user manager and the whole graphical session inherit. DESK_A: akunito, 1002, `0077`.
- `userPrivateFilesEnable` (user, default `false`): `umask 077` in `hm-session-vars.sh` (every zsh, login shells) and bash's `bashrcExtra`; `TMPDIR=~/.cache/tmp` (0700, user tmpfiles, files untouched for 10 days are removed; on disk on purpose, not `$XDG_RUNTIME_DIR`, which Wine/umu extraction can fill). The shared game library keeps group access through its default ACLs, which override the umask.
- `userTeamsEnable` (user, default `true`): `teams-for-linux` in `userBasicPkgs`.
- `claudeAiConnectorsDisable` (system, read by Home Manager, default `false`): `ENABLE_CLAUDEAI_MCP_SERVERS=false` in the session environment (shell and `environment.d`) and in `settings.json` `env` (force-synced, never removed: turning the flag off needs a hand edit). Claude Code then never loads the account's claude.ai connectors; whoever holds the OAuth token can still use them.
- DESK_A also takes `input` out of `userSettings.extraGroups` (both users): gamepads and `/dev/uinput` work through logind's uaccess ACL.

## Flag Reference: encrypted homes (AINF-628)

Module `system/security/fscrypt-home.nix`; design, runbook and hand tests in `docs/akunito/plans/desk-a-akunito-home-encryption.md`. DESK_A: phase A (machinery on, only the test account `fscrypttest` is marked encrypted).

- `fscryptEnable` (system, default `false`): `security.pam.enableFscrypt`, pam_unix `required` in the password stack of `passwd` and `login` (otherwise pam_fscrypt never rewraps the login protector), `unlock_only` on the fscrypt session rule of `login sshd su sudo runuser runuser-l systemd-run0`, an optional `pam_exec` wait before pam_fscrypt in `login`/`sshd`, the fscrypt CLI. No `/etc/fscrypt.conf` (written by `fscrypt setup`). Assertions keep `fscrypt` before `systemd` and `kwallet` in login's session stack (KWallet reads its salt from the unlocked home).
- `extraLoginUsers.*.encryptedHome` (system, absent = false; needs `uid` and `fscryptEnable`): `home-lock-<name>.service` (started from `ExecStopPost` of `user@<uid>`, retried every 10 min by its timer): GC pins in `/nix/var/nix/gcroots/encrypted-homes`, final save sync and Steam tool reclaim as the user, waits for the user's backup/autoupdate jobs and processes, then `fscrypt lock --all-users`. `ExecCondition` on `home_backup_<name>` and `steam-shared-autoupdate-<name>` (skip while locked); `KillUserProcesses` for these users only; autodeploy step 5b defers their Home Manager activation while locked. Asserted: no linger, no autologin, no fingerprint on `login`.
- `extraLoginUsers.*.extraGroups` (system): overrides `userSettings.extraGroups` for that account (the test account sets `[ ]`; it still gets `gamemode`, which `system/app/gamemode.nix` adds to every extraLoginUsers entry).
- `sshPasswordUnlockUsers` (system, default `[ ]`; needs `fscryptEnable`): `[ { name; keys; } ]`. Those users may ssh in with a key from `/etc/ssh/authorized_keys.d` AND their password (`Match User` → `AuthenticationMethods publickey,password`), which unlocks the home. sshd's PAM auth gets pam_unix (`unixAuth` forced); everyone else stays key-only.

## Flag Reference: nix-daemon trust for admin users

- `nixTrustAdminUsers` (system, default `true`): `nix.settings.trusted-users` gets `@wheel` (`profiles/work/configuration.nix`) or the primary user (`profiles/wsl/configuration.nix`). A trusted user is root through the daemon: any substituter, unsigned imports, `--option sandbox false`, `post-build-hook`, `builders`, `--repair`. `false` leaves only NixOS's own `root`. On `false` in DESK_A (first rollout, 2026-12-02); DESK, LAPTOP_X13, LAPTOP_YOGA and DESK_W11 carry it commented until DESK_A passes `scripts/tests/nix-untrusted-user-test.sh` (deployed mode) as aga and as akunito; each of them also runs it with `--pre-check` before its own flag goes off. DESK_A has no remote builder, so DESK and LAPTOP_X13 additionally need the install.sh Home Manager path checked on themselves (U08/U09 run only where `/etc/nix/machines` has the VPS builder). Untrusted users keep building, substituting from the daemon's configured caches (a subset passed through `NIX_CONFIG`, as `warm-binary-caches.sh` does, is accepted), Home Manager, `nix shell/run/develop`, GC roots and `nix copy --to file://`. What stops: a user-run build with the VPS remote-builder config (`builders` is refused, `max-jobs = 0` is kept), so for an untrusted caller `scripts/remote-build-preflight.sh` gives `sync-user.sh` no builder config and `install.sh` drops it before Home Manager (the system build runs as root and stays remote); unsigned imports into the local store as the user (`nix copy --from`, incoming `nix copy --to ssh-ng://user@host`) and `--repair` need sudo.

## Flag Reference: brave-claude, the CDP browser for Claude (AINF-646)

- `claudeBrowserEnable` (system, read by Home Manager, default `false`; DESK on): `user/app/claude-code/claude-browser.nix`. Socket `brave-claude-cdp.socket` on `127.0.0.1:claudeBrowserCdpPort` (default 9233, wanted by `sway-session.target`); the first connection starts `brave-claude.service` (Brave under XWayland with `--disable-gpu-vsync` — native Wayland stops rendering on a hidden workspace, see the module header; own profile `~/.local/share/brave-claude`, X11 class `brave-claude`, CDP on port + 1) and the `systemd-socket-proxyd` bridge. `brave-claude [start|show|stop|status]`. The `brave` server of `.mcp.json` is `claude-mcp brave` (nixpkgs `playwright-mcp` in the bwrap/pasta sandbox, only the CDP port forwarded in); without the flag the generated `settings.json` puts `brave` in `disabledMcpjsonServers`, so it shows as rejected rather than failed. `mcp__brave__browser_run_code_unsafe` is denied everywhere. Needs a Sway session.
- `claudeBrowserWorkspace` (default `null`; DESK `23`, the vertical monitor's third): `assign` + `no_focus` for `class=brave-claude`.
- `claudeBrowserCdpPort` (default `9233`).

## Flag Reference: call audio on DESK (2026-12-07)

- `pipewireRealtimeEnable` (system, default `false`; DESK on, inherited by DESK_VMDESK/DESK_A_DEV): `system/wm/pipewire.nix`. Adds the user to `pipewire` (nixpkgs' `@pipewire` limits: rtprio 95, nice -19, memlock 4194304 KB) so module-rt sets realtime itself, and drop-ins `98-rt-no-portal` (pipewire, pipewire-pulse, client, wireplumber) with `module.rt.args = { rtportal.enabled = false; rt.time.soft/hard = 200000; }`: xdg-desktop-portal 1.20.4's Realtime fails on kernel 7.3 and module-rt never falls back to RTKit after a portal error. The group needs a new user manager: with linger, a reboot. Verify: `ps -L -o tid,cls,rtprio,ni,comm -p $(pgrep -x pipewire)` shows `FF 88` on `data-loop.0`. Scope: every session process may then take RT <= 95.
- `nixDaemonCpuIdle` (system, default `false`; DESK on): with `nixDaemonBackgroundEnable`, nix-daemon `SCHED_IDLE` instead of `batch` (`system/hardware/performance.nix`). Small expected gain (cgroup weight already 10; Home Manager's eval runs in the client); local builds may starve under sustained load.

## Flag Reference: games user sandbox (AINF-709, 2026-12-14)

- `gameIsolationEnable` (system, default `false`; DESK on, DESK_VMDESK/DESK_A_DEV off): `system/app/game-isolation.nix`. Untrusted Windows games run as the system user `games` (`gameIsolationUid`, default 2900: below DynamicUser and every subuid range), never as the human. Lutris (linux runner, its own gamescope off) runs `games-run <slug> [-- <gamescope flags>]`, a client of the owner's user socket `%t/games-session.sock`; `games-session@` (owner's user manager, host namespaces: Lutris's FHS hides gamescope's X socket in a private tmpfs) re-checks the ACLs on the game dir's path, starts the `games-pulse` user unit (a sandboxed PulseAudio with only a tunnel sink into a separate restricted pipewire-pulse) and gamescope; its child `games-launch` checks that DISPLAY is that gamescope's private Xwayland, grants only that X server and socket and connects to `/run/games-launch/socket` (owner-only), passing a pidfd of its gamescope; the socket-activated `games-launcher@` (User=games, one instance per connection; no sudo: Lutris's FHS bwrap sets NoNewPrivs) checks the peer, validates against the game map and checks that the X socket is served by the passed gamescope and builds a bwrap sandbox from an empty root (store, `/etc` entries pointing straight at their store targets, `/sys` read-only, own machine-id, no LAN hosts, no `/etc/ssh` or `/etc/static`; tmpfs `/run`, `/tmp`, `/var`; that game's own home `sandbox-home/<slug>` and saves `saves/<slug>`, the umu runtime seeded once by the launcher as a per-game overlay; the game dir as an overlay; `/dev/dri` and the pads of `games-pads` (udev: joystick, not keyboard/mouse/touchpad) with only their udev data), seccomp (denylist on x86_64 and i386; x86_64 only: socket families UNIX/INET/INET6/NETLINK ROUTE+KOBJECT_UEVENT, INET protocols 0/ICMP/TCP/UDP/ICMPv6, socketpair AF_UNIX; i386 `socketcall` stays allowed because i386 glibc uses only it; no new network namespace, clone3 ENOSYS), game output to the owner stripped of control characters, not a secrecy boundary for `/nix/store` (world-readable), no capabilities, no_new_privs, pid/ipc/uts/net namespaces; killing `games-run` (Lutris "Stop") ends gamescope and the sandbox; offline unless the game sets `network = true` (pasta + an nftables egress allowlist inside the namespace). Polkit rule `00-games-deny.rules` and a system-bus policy refuse the user. Gate: `scripts/tests/game-isolation-gate.sh`.
- `kernelRareNetProtoBlacklist` (system, default `false`; DESK on): `system/security/rare-net-protocols.nix`. tipc, sctp, l2tp_*, rds*, kcm, smc, dccp, ax25, netrom, rose, x25, appletalk, ipx, can*, atm, ieee802154*, nfc, phonet, caif*, llc2, qrtr never load: `blacklist` plus `install <mod> false` (kmod 31: `blacklist` alone still resolves the `net-pf-*`/`net-pf-2-proto-*` autoload alias, measured with `modprobe -n -v`). Closes for every process what seccomp cannot see on i386 (`socketcall`). vsock is kept (REA VM). Applies to modules not loaded yet.
- `gameIsolationGames` (attrset slug -> `{ dir exe proton network args env dllOverrides preload gameId }`; DESK: `profiles/DESK-isolated-games.nix`), `gameIsolationVolumeRoots` (NTFS roots for `games-grant`'s ACLs), `gameIsolationPadIds` (`"vvvv:pppp"` -> group `games-pads`), `gameIsolationImageGB` (size of the sparse ext4 image `/var/lib/games/home.img`, `e2fsck -p` before every mount, mounted `nodev,nosuid` at `/home/games`, default 150; outside `/home` so no owner snapshot/backup includes it), `gameIsolationSavesSyncEnable` + `gameIsolationSavesHub` (sandboxed system unit, own NAS hub, unison `-links false`; needs the hub key on NAS_PROD).
- With the flag, `lib/flake-base.nix` adds `patches/gamescope-no-host-selection.patch`: gamescope started with `GAMESCOPE_NO_HOST_SELECTION=1` (set by `games-session`, enforced by `games-launch`) does not forward the game's X selections to the host (measured on a headless Sway); host-to-game reading was only checked by reading 3.17.0's code. A `postPatch` check fails the build if a gamescope bump moves the hunk.

## Related Documentation

- [Configuration Guide](configuration.md) - General configuration patterns
- [Profiles Documentation](profiles.md) - Profile system overview
- [User Modules Guide](user-modules/README.md) - Creating user-level modules
- [System Modules Guide](system-modules/README.md) - Creating system-level modules
