---
paths:
  - "deploy.sh"
  - "deploy-servers.conf"
  - "deploy-servers-private.conf"
  - "install.sh"
  - "scripts/deploy*"
---

# Deployment Rules

This file loads when `deploy.sh`/`install.sh` are read or edited, NOT when they are executed — read it explicitly before a deploy if it is not in context. `sudo nixos-rebuild switch` is forbidden on every machine (wrong `hardware-configuration.nix` → bricked systems; `block-nixos-rebuild.sh` denies it). Commit AND push before any deploy: nodes only deploy what is on origin/main. Since AINF-509 (2026-10-25) no normal deploy path resets a checkout with local work: install.sh fast-forwards (`scripts/dotfiles-sync`) and autoSystemDeploy refuses a dirty/ahead checkout; the only unguarded `git reset --hard` left is `deploy.sh --reset` (recovery, asks first).

**Remotes (AINF-505, since 2026-10-24):** `origin` is Gitea on VPS_PROD (`ssh://git@gitea.local.akunito.com:2223/akunito/my_nixos.git`, branch protection on main); `github` (`git@github.com:akunito/my_nixos.git`) is a read-only push mirror kept by Gitea (`pushurl = no_push`). `.dotfiles-remotes` is the manifest and `install.sh` realigns every checkout from it (`align_remotes`, only `.git/config`). The remote chain fetches `origin main` and falls back to `github main` with a red banner + Telegram note when Gitea is down; emergency push while Gitea is down = the literal GitHub URL, then `git push origin main` BEFORE the mirror's next sync (the mirror force-pushes Gitea's state to GitHub). Rollback = commit `.dotfiles-remotes` with origin back on GitHub.

**How a change reaches the fleet without a manual deploy** (push to Gitea → farm builds → DESK waybar click / autoSystemDeploy on servers Fri and on laptops weekly): `docs/akunito/infrastructure/services/nix-build-farm.md` § "How a change reaches every node".

## Deployment Methods

| Method | Command | Use For |
|--------|---------|---------|
| deploy.sh | `./deploy.sh --profile <P>` (`--dry-run`, `--redeploy`, `--reset [--yes]`) | Any remote node (preferred): probes the node and takes one of the two paths below; non-zero exit if a node failed |
| Class A: node with autoSystemDeploy | `ssh -A -p 56777 akunito@100.64.0.6 'sudo dotfiles-deploy-now'` (VPS), `ssh -A akunito@100.64.0.1 'sudo dotfiles-deploy-now'` (NAS), `ssh -A aga@<IP> 'sudo dotfiles-deploy-now'` (LAPTOP_A, LAPTOP_YOGA, DESK_A) | Forced `autoSystemDeploy-now.service`: refuses local edits/unpushed commits (exit 75), guarded reset to main, waits for the farm, hardware-config regen, switch, HM, `post-deploy-check.sh`, rollback + cooldown on failure, Telegram. Flags: `--redeploy` (same rev again), `--no-farm` (farm/Gitea down: compiles locally), `--dry-run`, `--accept-lock SHA` (take main's `flake.lock` past an enforcing lock gate, one node, one lock; `deploy.sh --profile P --accept-lock SHA` — refused with `--all`, `--group`, several `--profile` or the menu) |
| Class B: node without it | `ssh -A user@<IP> "cd ~/.dotfiles && ./install.sh ~/.dotfiles <PROFILE> -s"` (DESK, LAPTOP_X13; DESK_W11 `-s -d`) | install.sh fetches origin (else the github mirror) and runs `dotfiles-sync` (ff-only / lock-only rebuild); a checkout that ends up without origin/main prints a red banner and adds a deploy warning. Works over `ssh -A`; `sudo -n true` reporting "password required" is a false negative |
| Local | `./install.sh ~/.dotfiles <PROFILE> -s` or the waybar 󰚰 click (DESK, X13) | The machine you sit at |

Exit codes of `dotfiles-deploy-now`: 0 deployed (or already deployed, nothing to do), 75 skipped on purpose (reason printed: local changes, unpushed commits, farm failed/not ready, another deploy running, held by the lock gate in `enforce` mode), 1 failed or rolled back. One deploy per checkout is enforced by `.git/deploy.lock` (pid file shared by install.sh and autoSystemDeploy).

## Workflow (MUST follow this order)

1. Make changes locally in the dotfiles repo
2. Commit (by path) and push to origin/main; the farm builds every profile in a few minutes
3. Deploy now with `./deploy.sh --profile <P>` (or the class A/B command above), or let the schedule take it
4. NEVER edit files on the remote and run nixos-rebuild directly
5. A node whose checkout diverged (skip 75 "local changes"/"unpushed commits", or the red "does NOT contain origin/main" banner): look at it first (`git status`, `git log origin/main..HEAD` on the node); discard only on purpose with `./deploy.sh --profile <P> --reset`

## Deploy hygiene (from the 2026-09-22 dubious-ownership incident)

- **Never pipe the deploy chain through `tail`/`head`/`grep`**: `$?` becomes the filter's exit code
  and a failed `git fetch` reads as `EXIT=0`. Redirect the whole chain to a log file and grep the
  file afterwards.
- After `install.sh` finishes, `git -C ~/.dotfiles rev-parse HEAD` on the node must equal
  `origin/main`. If it doesn't, the chain broke before `install.sh` ran.
- **Deploy log** (AINF-445, 2026-10-21): every `install.sh` run writes its full output with `[phase HH:MM:SS +Ns]` markers (git update, hardware-config, nixos-rebuild, home-manager, exit) to `${XDG_STATE_HOME:-~/.local/state}/dotfiles/deploy-<PROFILE>-<YYYYmmdd-HHMMSS>.log` on the node (last 20 kept); the path is printed at exit and in the Telegram deploy note.
- **One deploy per machine at a time.** Enforced since AINF-509 by `.git/deploy.lock` (install.sh exits 1,
  autoSystemDeploy skips with 75 while another deploy holds it); still check `pgrep -af "[i]nstall.sh /home"`.
- On a checkout shared with another live Claude session (DESK_W11), never `git reset --hard`
  (or `deploy.sh --reset`) without checking that session's `git status`; plain `install.sh` is safe.
- The repo stays owned by the user for the whole run (harden.sh/soften.sh were retired on
  2026-09-22). Any file under `~/.dotfiles` owned by root after a deploy is a bug.

## install.sh Flag Reference

The letters do NOT mean "system" and "user" (see `install.sh:44-69`):

| Flag | Effect | Use When |
|------|--------|----------|
| `-s` / `--silent` | No prompts, defaults everywhere | Always for scripted/remote deploys |
| `-u` / `--update` | **Updates `flake.lock`** (runs `update.sh`) before the rebuild | Only when a flake update is the intent. Never by default: every non-nixpkgs branch input re-locks per machine → source builds |
| `-d` / `--skip-docker` | Skip docker container handling (keeps containers running) | LXC + VPS + NAS + DESK_W11 |
| `-h` / `--skip-hardware` | Skip hardware-config generation (refused if the committed one belongs to another machine) | LXC only (no real hardware) |
| `-q` / `--quick` | Shorthand for `-d -h` | Backward compatibility |
| `-n` / `--no-git-update` | Skip the interactive "repository behind remote" update | After `git-crypt unlock`; irrelevant with `-s` (silent already skips it) |
| `-f` / `--force` | Bypass the ENV_PROFILE check and the `-h` hardware-config check | First install on new hardware |
| `-b` / `--boot` | Use `nixos-rebuild boot` instead of `switch`; skips HM + post-sync hooks | When a "switch inhibitor" is reported (e.g. `dbus -> dbus-broker`, kernel major upgrade) that would break the running session |

System rebuild and Home Manager always both run; there is no flag to select one (`sync-user.sh`
is the Home-Manager-only path).

### `-b` boot-mode workflow

When `nixos-rebuild switch` refuses to apply changes live due to a switch
inhibitor (e.g. dbus implementation swap, kernel jump), use `-b` to stage
the new system for the next reboot:

```bash
# 1. Stage new generation, no live activation (install.sh only: autoSystemDeploy has no boot mode)
ssh -A user@<IP> "cd ~/.dotfiles && ./install.sh ~/.dotfiles <PROFILE> -s -b"

# 2. User reboots the machine (lands on the staged generation)
ssh -A user@<IP> 'sudo reboot'

# 3. Re-run install.sh WITHOUT -b to apply HM + post-sync hooks on the new generation
ssh -A user@<IP> "cd ~/.dotfiles && ./install.sh ~/.dotfiles <PROFILE> -s"
```

In boot mode install.sh **skips** Home Manager activation and post-sync hooks,
because they would run against the OLD still-running system and either fail or
duplicate work. They are applied on the second run after reboot.

## Flag Combinations by Machine Type

| Machine Type | Flags | Reason |
|-------------|-------|--------|
| **LXC containers** | `-s -d -h` | No docker, no real hardware |
| **VPS (VPS_PROD)** | `-s -d` | Skip docker, but DO regenerate hardware-config |
| **NAS (NAS_PROD)** | `-s -d` | Skip docker, DO regenerate hardware-config |
| **DESK_W11 (NixOS-WSL)** | `-s -d` | No `-h`: the WSL hardware config is regenerated each run |
| **Laptops/Desktops** | `-s` | Full rebuild including docker and hardware |

Add `-u` to any row only when the task is a flake.lock update.

## DESK_W11 from a Windows-side session (Claude on Windows calling `wsl.exe`)

Launch `install.sh` detached (`setsid -f … < /dev/null`) or `sudo` reads a dead pseudo-TTY and times out after 5 min without ever showing the askpass. The askpass is a **native Windows box** started through interop (`sudoAskpassWindowsNative`, `system/security/windows-password-box.ps1`), because WSLg on this machine paints only the first Linux window of a boot and every later one is an empty surface (measured with AkuWM stopped); zenity is only the fallback when interop is down. AkuWM 0.2.6 also centres WSLg windows on the pointer monitor instead of tiling them (rule `r-wslg`). If `.exe` calls from WSL die with "cannot execute binary file", binfmt lost `WSLInterop`: from PowerShell, `wsl.exe -d NixOS -u root -- sh -c "echo ':WSLInterop:M::MZ::/init:PF' > /proc/sys/fs/binfmt_misc/register"` (declarative since `wsl.interop.register = true`). Exact command: runbook `docs/akunito/infrastructure/desk-w11-wsl.md`, "The restart loop of 2026-10-02". The same text is injected on DESK_W11 by `.claude/hooks/profile-context.sh`.

## Key Points

- install.sh never `git pull`s or resets: `fetch_main` + `scripts/dotfiles-sync` (fast-forward, or rebuild local commits on a lock-only farm commit); it first restores the node's regenerated `system/hardware-configuration.nix` (one tracked file every node rewrites and DESK/DESK_W11 sometimes commit), otherwise main's commits to it would block the fast-forward
- `install.sh` and autoSystemDeploy regenerate `hardware-configuration.nix` for the current machine
- Physical machines (DESK, LAPTOP_*) work over `ssh -A` too: sudo prompts through the cached
  timestamp / GUI askpass; the pre-check's `sudo -n true` warning is a known false negative
- See `deploy-servers.conf` for the full server inventory and IP addresses
- `hardware-configuration.nix` is tracked in git (required by flake) but regenerated by `install.sh`

## SSH Connection Quick Reference

```bash
ssh -A akunito@192.168.8.96                  # DESK
ssh -A -p 56777 akunito@100.64.0.6           # VPS_PROD (via Tailscale)
ssh -A -p 56777 akunito@172.26.5.155         # VPS_PROD (via WireGuard)
ssh -A akunito@100.64.0.1                    # NAS_PROD (Tailscale, default). LAN leg: 192.168.8.193 (enp6s0, DHCP).
                                             # NOT 192.168.20.200 unless the caller has its own VLAN 100 leg:
                                             # the NAS answers 192.168.8.x via enp6s0, so a request routed in by
                                             # pfSense to bond0 returns asymmetrically and rp_filter drops it.
ssh admin@192.168.8.1                        # pfSense
```

Always use `-A` flag for SSH agent forwarding when git operations may be needed.
