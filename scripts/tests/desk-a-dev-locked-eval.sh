#!/usr/bin/env bash
# DESK_A_DEV must evaluate from a LOCKED checkout (git-crypt key absent on that box): every git-crypt file ciphertext,
# secrets/domains.nix included. Checks a commit (default HEAD) the way the box sees it:
#   1. `git worktree add` of the commit into a temp dir with the smudge filter forced to `cat` and NO git-crypt key
#      link in its worktree git dir, so every git-crypt file stays ciphertext (asserted on secrets/domains.nix and
#      profiles/DESK-private.nix before any eval). Nothing is copied from the unlocked tree.
#   2. nixos toplevel + Home Manager drvPath of DESK_A_DEV with domains.nix as ciphertext (the box's real state);
#   3. the same with domains.nix = secrets/domains.nix.template: the drvPaths must be equal (the profile reads no
#      secret at all, the template included).
# Not covered: install.sh-time evals (homelab.secretFiles), activation-time reads. Uncommitted changes are NOT tested: commit first (or pass another rev). 44 s on DESK with a warm eval cache
# (measured 2026-12-14). Negative check done that day: a commit without the babybuddyMcpToken override FAILs here.
# Usage: scripts/tests/desk-a-dev-locked-eval.sh [REV]    exit 0 = pass
set -u
repo=$(cd "$(dirname "$0")/../.." && pwd)
rev=${1:-HEAD}
sha=$(git -C "$repo" rev-parse --verify "$rev^{commit}") || exit 64
W=$(mktemp -d "${TMPDIR:-/tmp}/desk-a-dev-locked.XXXXXX")
wt="$W/tree"
cleanup() { git -C "$repo" worktree remove --force "$wt" >/dev/null 2>&1; git -C "$repo" worktree prune; rm -rf "$W"; }
trap cleanup EXIT
fail() { echo "desk-a-dev-locked-eval: FAIL $*"; exit 1; }

git -C "$repo" -c filter.git-crypt.smudge=cat -c filter.git-crypt.required=false worktree add -q --detach "$wt" "$sha" \
  || fail "worktree add"
gd=$(git -C "$wt" rev-parse --git-dir)
[ ! -e "$gd/git-crypt" ] || fail "the temp worktree has a git-crypt key link ($gd/git-crypt)"
for f in secrets/domains.nix profiles/DESK-private.nix; do
  [ "$(head -c 9 "$wt/$f" | tr -d '\0')" = GITCRYPT ] || fail "$f is not ciphertext in the temp worktree"
done

ev() { # ev ATTR -> drvPath on stdout; error tail on stderr
  local out
  # --no-eval-cache: a clean tree's cache key is the rev while nix reads the working-tree files (nix 2.35, measured
  # 2026-12-14), so an unlocked eval of the same commit could answer from the cache without reading the ciphertext
  if out=$(cd "$wt" && nice -n 19 nix eval --no-eval-cache --raw "git+file://$wt#$1" 2> "$W/err"); then echo "$out"; else
    tr -c '[:print:]\n' '?' < "$W/err" | grep -v '^warning' | tail -n 8 >&2; return 1; fi
}
sys=nixosConfigurations.DESK_A_DEV.config.system.build.toplevel.drvPath
hm=homeConfigurations.DESK_A_DEV.activationPackage.drvPath
s1=$(ev "$sys") || fail "nixos eval with ciphertext domains.nix"
h1=$(ev "$hm") || fail "home-manager eval with ciphertext domains.nix"
cp "$wt/secrets/domains.nix.template" "$wt/secrets/domains.nix"
s2=$(ev "$sys") || fail "nixos eval with the template domains.nix"
h2=$(ev "$hm") || fail "home-manager eval with the template domains.nix"
[ "$s1" = "$s2" ] || fail "nixos drvPath depends on domains.nix: $s1 vs $s2"
[ "$h1" = "$h2" ] || fail "home-manager drvPath depends on domains.nix: $h1 vs $h2"
echo "desk-a-dev-locked-eval: PASS at ${sha:0:8} (locked, domains.nix not read)"
echo "  nixos $s1"
echo "  home  $h1"
