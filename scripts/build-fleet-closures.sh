#!/usr/bin/env bash
# Build every profile's system and Home Manager closure into THIS machine's
# store so its harmonia (system/app/nix-binary-cache.nix) can serve them.
#
#   scripts/build-fleet-closures.sh            # every buildable profile
#   scripts/build-fleet-closures.sh X13 NAS    # substring filter on names
#
# The workflow it exists for (DESK_W11, same hardware as DESK, 2026-09-22):
#   ./update.sh                     # new flake.lock
#   scripts/build-fleet-closures.sh # hours, once, here
#   git commit flake.lock && git push
#   ... every other node's install.sh now downloads from 100.64.0.15:5000
#       instead of compiling on a laptop CPU.
#
# What is and is not shared with the target machine:
#   - packages, kernels, HM generations: identical drvs → served from here.
#   - the toplevel itself differs: install.sh regenerates
#     hardware-configuration.nix per host. Harmless — the client rebuilds only
#     that thin top layer and pulls everything beneath it.
#   - --impure like install.sh, so profiles that read machine-local files
#     (LAPTOP_A's /home/aga/.certificates/ca.cert.pem) evaluate; the parts that
#     depend on files this machine lacks come out different, the rest is shared.
#
# WHY A COPY OF THE TREE
# The checkout's system/hardware-configuration.nix is whatever install.sh last
# regenerated HERE — on DESK_W11 that is WSL's, with `/mnt/wslg/distro` and
# `device = ""`, which no NixOS profile evaluates against (first run, 1 s
# failure). And the tree must stay the working tree, not `git archive`: the
# secrets are git-crypt, decrypted only on disk. So: copy the tree, drop in
# the newest committed hardware-configuration.nix that is not WSL's, build
# from `path:` — the shared checkout is never touched.
# TRACKED FILES ONLY (git ls-files, intent-to-add included): a `path:` flake copies the whole tree into the
# world-readable store. The old `rsync ./` skipped .git and local/ but took every untracked file
# (workbench drafts, scratch). Same file set as `git+file` now, so nothing reaches the store that a normal
# build does not already put there. (2026-12-01: 29 `path:` copies of the checkout found on X13, from
# several sources; a `path:` of the checkout itself also carries .git/git-crypt/keys/default.)
#
# DRY_RUN=1 scripts/build-fleet-closures.sh X13   # nix build --dry-run: evaluates and lists, builds nothing
#
# Skipped by default: DESK_VMDESK (retired).
set -u
cd "$(dirname "$0")/.." || exit 1

SKIP_RE='^(DESK_VMDESK|DESK_A_AKU)' # DESK_A_AKU: homeManagerOnly, its system asserts
FILTER="${*:-}"

PROFILES=$(grep -E '^\s+[A-Za-z][A-Za-z0-9_-]+ = \./profiles/' flake.nix | sed -E 's/^\s*([A-Za-z][A-Za-z0-9_-]*).*/\1/')
[ -n "$PROFILES" ] || { echo "no profiles found in flake.nix" >&2; exit 1; }

HW_REV=""
for r in $(git log --format=%H -n 30 -- system/hardware-configuration.nix); do
    if ! git show "$r:system/hardware-configuration.nix" | grep -q wslg; then
        HW_REV=$r; break
    fi
done
[ -n "$HW_REV" ] || { echo "no non-WSL hardware-configuration.nix in the last 30 revisions" >&2; exit 1; }

TMP=$(mktemp -d -t fleet-closures.XXXXXX) || exit 1
trap 'rm -rf "$TMP"' EXIT
# --ignore-missing-args: a tracked file deleted in the working tree is simply absent, as with git+file.
git ls-files -z | rsync -a --from0 --files-from=- --ignore-missing-args ./ "$TMP"/ || { echo "copy of the tracked tree failed" >&2; exit 1; }
git show "$HW_REV:system/hardware-configuration.nix" > "$TMP/system/hardware-configuration.nix"
echo "tree: $TMP (hardware-configuration.nix from $(git log -1 --format='%h %cd' --date=short "$HW_REV"))"
FLAKE="path:$TMP"

ok=""; failed=""
T0=$(date +%s)
for p in $PROFILES; do
    [[ "$p" =~ $SKIP_RE ]] && continue
    if [ -n "$FILTER" ]; then
        hit=false
        for f in $FILTER; do [[ "$p" == *"$f"* ]] && hit=true; done
        $hit || continue
    fi
    t=$(date +%s)
    echo "=== $p ==="
    # --keep-going: one broken package must not hide the rest of the closure.
    # --print-out-paths: the two closures' roots, so a client can be pointed at
    # them (`nix-store -r <path>` there must say "from 'http://100.64.0.15:5000'").
    if nix build ${DRY_RUN:+--dry-run} --impure --no-link --keep-going --print-out-paths \
            "$FLAKE#nixosConfigurations.$p.config.system.build.toplevel" \
            "$FLAKE#homeConfigurations.$p.activationPackage"; then
        ok="$ok $p"; echo "=== $p OK ($(( $(date +%s) - t ))s)"
    else
        failed="$failed $p"; echo "=== $p FAILED ($(( $(date +%s) - t ))s)" >&2
    fi
done

echo
echo "built:  ${ok:-(none)}"
echo "failed: ${failed:-(none)}"
echo "total:  $(( $(date +%s) - T0 ))s, store $(du -sh /nix/store 2>/dev/null | cut -f1)"
[ -z "$failed" ]
