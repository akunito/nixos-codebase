#!/usr/bin/env bash
# Fork test suite on the VPS runner (APLANE-12, P5f). Usage:
#   fork-suite.sh unit  [ref]            L1: vitest in apps/web, apps/live, packages/codemods and packages/editor, plus packages/inventory and packages/shopping-app on refs that have them
#   fork-suite.sh build [ref]            L0: source grep for user-facing Gitea labels; build web + typecheck (≤ baseline) + requestIdleCallback scan; then apps/live typecheck+build, packages/propel typecheck, and one workspace-wide check:types for everything but web (0 errors each)
#   fork-suite.sh e2e   [ref] [pw args]  L5/VR: L3-00 safety, reseed, Playwright against dev, reseed after
#
# The fork is checked out read-only over HTTPS into ~/.cache/plane-tests/plane-up at <ref>
# (default: the akunito/mobile-v1.4.1 branch tip). Node comes from the host, pnpm through corepack,
# browsers from the dotfiles flake's nixpkgs playwright-driver (same version as @playwright/test).
source "$(dirname "$0")/common.sh"

cmd=${1:?usage: fork-suite.sh unit|build|e2e [ref] [playwright args]}
ref=${2:-akunito/mobile-v1.4.1}
shift $(( $# >= 2 ? 2 : $# ))
# 2 pre-existing upstream errors (filters.tsx TS2538, base-list-root.tsx TS2345); was 27 until
# APLANE-13 declared currentWorkspaceFavorites on IFavoriteStore. Only ever lower this.
TYPE_ERROR_BASELINE=2

repo=$HOME/.cache/plane-tests/plane-up
mkdir -p "$(dirname "$repo")"
# One fork-suite run at a time in this checkout. l2_pytest.sh and build_images.sh already lock the
# OTHER tree (~/.cache/plane-build) for exactly this reason — "a manual L2 run during a deploy would
# otherwise `git checkout --force` the tree the image build is reading" — but this tree had no lock,
# so nothing stopped a manual `run.sh build` from colliding with the e2e stage of a live deploy.
#
# Demonstrated the hard way on 2026-11-09: a manual L0 run during a deploy's E2E stage re-ran
# `checkout` and `turbo run build --filter=web` in the same directory, rewriting
# apps/web/build/client/assets while the gate was reading it, and L0-04 failed on a ref that had
# passed twenty minutes earlier. Blocking rather than failing fast, like l2_pytest.sh: a manual run
# should wait its turn, not abort.
exec 8>"$HOME/.cache/plane-tests/.checkout.lock"
flock 8 || die "cannot take the fork-suite checkout lock"
export COREPACK_HOME=$HOME/.cache/plane-tests/corepack COREPACK_ENABLE_DOWNLOAD_PROMPT=0 CI=true
# turbo spawns `pnpm` as a binary, so a shell function is not enough: put a shim on PATH
shims=$HOME/.cache/plane-tests/bin
mkdir -p "$shims"
printf '#!/bin/sh\nexec corepack pnpm "$@"\n' >"$shims/pnpm"
chmod +x "$shims/pnpm"
export PATH="$shims:$PATH"

checkout() {
  if [ ! -d "$repo/.git" ]; then
    log "cloning the fork"
    git clone -q https://github.com/akunito/plane-up.git "$repo"
  fi
  git -C "$repo" fetch -q origin "+refs/heads/*:refs/remotes/origin/*"
  local sha
  sha=$(git -C "$repo" rev-parse --verify -q "origin/$ref^{commit}" || git -C "$repo" rev-parse --verify "$ref^{commit}")
  git -C "$repo" checkout -q --force "$sha"
  git -C "$repo" clean -qfdx -e node_modules -e apps/web/tests/e2e/.auth -e '*-snapshots'
  log "fork at $(git -C "$repo" log --oneline -1)"
  (cd "$repo" && pnpm install --frozen-lockfile >/dev/null) || die "pnpm install failed"
}

case "$cmd" in
  unit)
    checkout
    # @plane/* workspace packages resolve to their dist/: build web's dependencies (not web itself)
    (cd "$repo" && pnpm turbo run build --filter='web^...') >/dev/null || die "building workspace packages failed"
    (cd "$repo/apps/web" && pnpm test)
    # apps/live was in NO stage of this suite: L0 builds and typechecks only `web`, L1 ran only
    # apps/web, L2 is the Python API suite, and L5 drives the browser. Its own vitest files existed
    # and nothing executed them. Found while preparing the APLANE-30 zod bump, which broke the
    # convert-document 400 path (`ZodError.errors` is gone in zod 4) with no layer to say so.
    #
    # It DOES need a workspace dist: tests/lib/pdf/pdf-rendering.test.ts imports `@/lib/pdf`, whose
    # barrel re-exports node-renderers.tsx, which imports `@plane/editor`. That happens to be built
    # by web's filter above, so borrowing it would work today and break the moment web's filter
    # narrows or these two lines are reordered. Built explicitly instead; `live^...` is 11 packages
    # of which 9 overlap web's and hit turbo's cache, so the extra cost is @plane/decorators and
    # @plane/logger.
    (cd "$repo" && pnpm turbo run build --filter='live^...') >/dev/null || die "building live's workspace packages failed"
    (cd "$repo/apps/live" && pnpm test)
    # packages/codemods, the third package with a `test` script that no stage ran (APLANE-44).
    # Two files, and they need no workspace dist — measured 2026-11-09, they pass standalone.
    (cd "$repo/packages/codemods" && pnpm test)
    # packages/editor had NO tests at all until APLANE-30 — no files, no runner, no script — and no
    # E2E spec touches the editor or description_html, so the 144-file tiptap 2 -> 3 migration would
    # have had nothing behind it but tsc, in the component that stores user content. Its tests
    # serialise the real extensions through @tiptap/html's generateHTML, which uses zeed-dom and so
    # needs no browser and no jsdom; measured 2026-11-09, they need no workspace dist either.
    (cd "$repo/packages/editor" && pnpm test)
    # package.json, not the directory (APLANE-65, measured 2026-11-21): a checkout of a ref without these
    # packages keeps the directory, holding only the ignored node_modules of an earlier ref, and the prod
    # deploy of main died at L1 with ERR_PNPM_NO_IMPORTER_MANIFEST_FOUND before any image swap.
    # packages/inventory (APLANE-61): pure TS, no workspace dist; its derive test reads the API's
    # fixture by relative path, so it must run from the full checkout. Conditional until the feature
    # reaches main: this one script serves every ref. Its check:types runs in L0's workspace-wide call.
    if [ -f "$repo/packages/inventory/package.json" ]; then
      (cd "$repo/packages/inventory" && pnpm test)
    fi
    # packages/shopping-app (APLANE-62): the standalone app's component tests, jsdom, against a fake API
    # over the inventory package's engine model (which it imports by relative path: full checkout).
    # Conditional for the same reason as above.
    if [ -f "$repo/packages/shopping-app/package.json" ]; then
      (cd "$repo/packages/shopping-app" && pnpm test)
    fi
    ;;

  build)
    checkout
    # L0-09: the same lie as L0-04, at the SOURCE and across the trees no bundle check reaches.
    # L0-04 greps apps/web/build, and L0-01 below builds apps/web ONLY — apps/admin and apps/space
    # are built in the image build (see "NO build stage for admin/space" further down), so until now
    # nothing checked their copy at all. That is how B-32 relabelling apps/web only left "Sign up
    # with Gitea" on every published board (APLANE-45) and the whole admin panel describing Gitea
    # over fields holding Pocket ID's host and secret, with gitea.com as the host's DEFAULT value
    # (APLANE-49).
    #
    # Runs before the build on purpose: it is a grep, it takes under a second, and a reintroduced
    # label should not cost a full web build to discover. Running it pre-build also means dist/ does
    # not exist yet, so this reads source and never a stale artifact.
    #
    # The pattern is the capitalised word and gitea.com, nothing else: lowercase `gitea` is
    # load-bearing everywhere (the /auth/gitea/ routes, the GITEA_* instance configuration rows,
    # every existing user's provider_id) and renaming it would log the instance out.
    #
    # THREE HOLES, measured rather than assumed — this is a tripwire for the known defect, not proof
    # that no such string exists:
    #   1. lowercase `gitea` in user-facing copy ("Sign in with gitea") walks straight through.
    #   2. so does a user-facing string on a line that STARTS with //, *, /* or {/* — the comment
    #      filter cannot tell a comment from a template literal continuation.
    #   3. it cannot see an ICON. The admin panel rendered gitea-logo.svg beside its label, and a
    #      text grep passes a correct label next to the wrong logo (measured on the APLANE-45 e2e
    #      test, where getByText walked past `alt="Gitea Logo"`). Those three svgs are deleted
    #      rather than left unreferenced so that a re-import fails a BUILD — but only L0-01's, for
    #      apps/web. For admin and space it fails in build_images.sh during the deploy, minutes
    #      later and in another log, because vite declares a WILDCARD `declare module '*?url'`
    #      (apps/admin/node_modules/vite/client.d.ts:254) and admin's tsconfig pulls in
    #      vite/client, so L0-08's tsc typechecks an import of an svg that is not there.
    #
    # `|| true` swallows grep's exit 2 as well as its exit 1, so a tree that moved or was renamed
    # would make this stage PASS while checking nothing. Checked explicitly first.
    gitea_dirs="apps/web apps/space apps/admin apps/live packages/constants packages/i18n packages/ui packages/propel packages/types"
    for d in $gitea_dirs; do
      [ -d "$repo/$d" ] || { echo "FAIL L0-09-no-gitea-labels $d is missing — the guard would pass blindly"; exit 1; }
    done
    # *.json because packages/i18n is 535 json files against 18 ts: with --include='*.ts' alone this
    # tree was in the list and covered almost nothing. node_modules and dist are excluded so the
    # result cannot depend on what happens to be installed or built.
    gitea_labels=$(cd "$repo" && grep -rnE --include='*.ts' --include='*.tsx' --include='*.json' \
                     --exclude-dir=node_modules --exclude-dir=dist \
                     '\bGitea\b|gitea\.com' $gitea_dirs \
                   | grep -vE '^[^:]*/tests?/' | grep -vE ':[0-9]+:[[:space:]]*(//|\*|/\*|\{/\*)' || true)
    if [ -z "$gitea_labels" ]; then
      echo "PASS L0-09-no-gitea-labels"
    else
      echo "FAIL L0-09-no-gitea-labels $(grep -c . <<<"$gitea_labels") user-facing Gitea strings"
      head -20 <<<"$gitea_labels"
      exit 1
    fi
    # L0-10: pnpm config that names packages the tree no longer has (APLANE-52). Four lists in
    # pnpm-workspace.yaml go stale in silence: `overrides:`, `catalog:`,
    # `minimumReleaseAgeExclude:` and `allowBuilds:`.
    #
    # What each has cost, at COMMIT granularity, because the first draft of this comment got it
    # wrong and the corrections are the point. SHIPPED dead: `overrides: rollup` and
    # `serialize-javascript`; `catalog: @tanstack/react-virtual` and `@tanstack/virtual-core`;
    # `minimumReleaseAgeExclude: @storybook/csf-plugin@10.5.10`. Caught pre-commit by an Opus audit
    # and never shipped: three `@opentelemetry/*` overrides, removed IN b872805c41 itself.
    # **`allowBuilds` has never shipped a dead entry** — `@parcel/watcher` and `msgpackr-extract`
    # left it in the same commit as the dependency that brought them (1bfbdcc542) — it is checked
    # because it is the same shape and costs nothing, not because it burned us. Of the five that
    # shipped, two were already documented as dead in HEAD and three were found by this checker on
    # its first run.
    #
    # It exists because of the gap the whole of L0 has: **the gate cannot check the thing a
    # dependency change is MADE for.** Every stage went green on 2026-11-11 with four `toml` HIGH
    # advisories in the tree and green again on 2026-11-12 with them gone. This stage does not fix
    # that — it refuses the adjacent, checkable failure: config that lies about the tree.
    #
    # Deliberately NOT `pnpm audit`: that needs the network and its answer changes without a
    # commit, so a stage going red because an advisory was published overnight would train everyone
    # to ignore it. Re-measuring the advisory set stays a human step (recipe on APLANE-44).
    #
    # Pre-build, for L0-09's reasons: pure text, well under a second, and it reads source rather
    # than an artifact. It reads 23 files, not two — the workspace yaml, the lockfile, and every
    # workspace manifest, because a `catalog:` entry's consumers are the manifests.
    #
    # **Like L0-09 it asserts a property of the TREE, so any ref that predates the cleanup now
    # fails it** — including `--ref <old sha>`. That is acceptable only because image rollback
    # bypasses the suite entirely (`plane-deploy --rollback prod`, deploy.sh), so incident recovery
    # is not blocked by this stage. If anyone ever makes `--ref <old sha>` the incident path, this
    # stage has to gain a bypass.
    #
    # **The selftest runs first and its failure is fatal** (l3_config.sh does the same for
    # ric_scan.py). A checker whose parser stops matching passes everything, and we have shipped
    # that exact shape — a zsh loop that iterated once over an unsplit variable and reported a
    # clean pass over an EMPTY file. Measured 2026-11-12: nine one-line mutations of the checker
    # (reject scoped keys, ignore versioned keys, require single quotes, skip the root manifest,
    # take the parent instead of the child of `a>b`, read `snapshots:` as packages, skip the
    # catalog or allowBuilds check, treat `catalog:default` as a named catalog) are ALL caught by
    # the selftest; four of them were silent against its first version.
    python3 "$here/l0_10_dead_config.py" --selftest >/dev/null 2>&1 || {
      echo "FAIL L0-10-no-dead-pnpm-config the checker's own selftest failed"
      python3 "$here/l0_10_dead_config.py" --selftest
      exit 1
    }
    # Exit 1 is findings, 2 is usage, 3 is the checker itself crashing. That third code had to be
    # invented: an uncaught python exception exits **1**, the same code as "there are findings", so
    # a traceback arrived here as a normal FAIL and this printed "0 entr(ies) name packages the
    # tree does not have" as its headline. Measured 2026-11-12 by injecting a crash.
    dead=$(python3 "$here/l0_10_dead_config.py" "$repo") && rc=0 || rc=$?
    if [ "$rc" = 0 ]; then
      echo "PASS L0-10-no-dead-pnpm-config ${dead#clean: }"
    elif [ "$rc" = 1 ]; then
      echo "FAIL L0-10-no-dead-pnpm-config $(grep -c . <<<"$dead") entr(ies) name packages the tree does not have"
      echo "$dead"
      exit 1
    else
      echo "FAIL L0-10-no-dead-pnpm-config the checker exited $rc (see the traceback above)"
      exit 1
    fi
    (cd "$repo" && pnpm turbo run build --filter=web) >/dev/null || die "L0-01 build failed"
    echo "PASS L0-01-build"
    errors=$(cd "$repo/apps/web" && pnpm run check:types 2>&1 | grep -cE "error TS[0-9]+" || true)
    if [ "$errors" -le "$TYPE_ERROR_BASELINE" ]; then echo "PASS L0-02-typecheck $errors errors (baseline $TYPE_ERROR_BASELINE)"
    else echo "FAIL L0-02-typecheck $errors errors > baseline $TYPE_ERROR_BASELINE"; exit 1; fi
    python3 "$here/ric_scan.py" --selftest >/dev/null && python3 "$here/ric_scan.py" "$repo/apps/web/build/client/assets" \
      && echo "PASS L0-03-requestidlecallback-guarded" || { echo "FAIL L0-03-requestidlecallback-guarded"; exit 1; }
    if grep -rqs "with Pocket ID" "$repo/apps/web/build/client/assets" && ! grep -rqs "with Gitea" "$repo/apps/web/build/client/assets"; then
      echo "PASS L0-04-pocket-id-label"
    else echo "FAIL L0-04-pocket-id-label"; exit 1; fi
    # apps/live, which no stage of this suite used to touch (APLANE-30). Its workspace packages
    # have to be built first or every @plane/* import is a TS2307 — that is the whole difference
    # between 24 errors and 0, and the reason this cannot be measured on a workstation.
    #
    # NO baseline, unlike web's 2: measured 2026-11-09 on this runner, apps/live typechecks
    # completely clean, so any error at all is a regression. Only ever keep it at 0.
    (cd "$repo" && pnpm turbo run build --filter='live^...') >/dev/null || die "building live's workspace packages failed"
    # Keyed on tsc's EXIT CODE, not on a grep count like L0-02 above. That is the one advantage of
    # having no baseline, and it closes the hole in the counting shape: a tsc that fails to RUN
    # prints no "error TS" lines, so a count-based check would report 0 and PASS.
    live_tsc=$(mktemp)
    if (cd "$repo/apps/live" && pnpm run check:types) >"$live_tsc" 2>&1; then
      echo "PASS L0-05-live-typecheck 0 errors (no baseline — apps/live is clean)"
    else
      echo "FAIL L0-05-live-typecheck $(grep -cE "error TS[0-9]+" "$live_tsc" || true) errors, and apps/live has no baseline"
      # Both: the grep for a real type error, and the tail for the case the exit-code keying exists
      # for — a tsc that fails to RUN prints no "error TS" lines, so the grep alone reports a FAIL
      # with no diagnostic at all.
      grep -E "error TS[0-9]+" "$live_tsc" | head -20 || true
      tail -20 "$live_tsc"
      rm -f "$live_tsc"
      exit 1
    fi
    rm -f "$live_tsc"
    # And BUILD apps/live, which no stage did either. `live^...` above excludes `live` itself
    # (measured: 11 packages without it, 12 with), and apps/live's build is `tsc --noEmit && tsdown`
    # — so L0-05 ran the typecheck half and rolldown never ran anywhere. A bundling failure from a
    # dependency bump (an exports map, an ESM/CJS condition) would first appear during the image
    # build in Dockerfile.live. Its own step, not a widened filter, so the failure says what broke.
    (cd "$repo" && pnpm turbo run build --filter=live) >/dev/null && echo "PASS L0-06-live-build" \
      || { echo "FAIL L0-06-live-build"; exit 1; }
    # packages/propel's typecheck, which nothing ran either (APLANE-43/44). Its `build` is `tsdown`
    # alone, so `check:types` — which DOES cover the 39 src/**/*.stories.tsx that import
    # @storybook/* — ran in no stage, and a storybook bump breaking them would have been invisible.
    # Zero baseline, measured clean on this runner 2026-11-09, and keyed on the exit code for the
    # same reason as L0-05.
    (cd "$repo" && pnpm turbo run build --filter='@plane/propel^...') >/dev/null \
      || die "building propel's workspace packages failed"
    propel_tsc=$(mktemp)
    if (cd "$repo/packages/propel" && pnpm run check:types) >"$propel_tsc" 2>&1; then
      echo "PASS L0-07-propel-typecheck 0 errors (no baseline — packages/propel is clean)"
    else
      echo "FAIL L0-07-propel-typecheck $(grep -cE "error TS[0-9]+" "$propel_tsc" || true) errors, and packages/propel has no baseline"
      grep -E "error TS[0-9]+" "$propel_tsc" | head -20 || true
      tail -20 "$propel_tsc"
      rm -f "$propel_tsc"
      exit 1
    fi
    rm -f "$propel_tsc"
    # Everything else in the shipped image, in ONE stage. web keeps its own baselined L0-02.
    #
    # The gap this closes: deployments/aio/community/Dockerfile:37-39 copies web, space AND admin
    # into the AIO image this fork deploys, and all three build with `react-router build`, which
    # contains no tsc — vite strips types without checking them. Measured 2026-11-10 by breaking it
    # rather than reasoning about it: `const x: number = "definitely not a number"` in
    # apps/admin/app/(all)/(dashboard)/ai/form.tsx made `check:types` exit 2 with TS2322 while
    # `turbo run build --filter=admin` returned exit 0, "8 successful, 8 total". Eleven @plane/*
    # packages were uncovered the same way, ten of them `tsdown`-only (the hole L0-07 exists for).
    # Sixteen packages in total, all measured clean on this runner that day.
    #
    # No manual `--filter='X^...'` pre-build: turbo.json:59-62 declares check:types with
    # `dependsOn: ["^build"]`, so turbo builds each package's deps itself. Without a dist every
    # @plane/* import is a TS2307, which is why the older stages pre-build by hand.
    #
    # L0-05 and L0-07 are now SUBSETS of this stage and stay on purpose: they fail with a specific
    # stage name before this broad net runs, and turbo caches, so the repeat costs nothing.
    #
    # NO build stage for admin/space, and the reason is NOT the one a first version of this comment
    # gave ("unlike apps/live, their build runs in the image build") — that was false:
    # Dockerfile.live:48, Dockerfile.admin:74 and Dockerfile.space:75 all run `turbo run build`.
    # The real reasons, both measured:
    #   - Env faithfulness. Dockerfile.admin and Dockerfile.space carry 24 VITE_* ARG/ENV lines each
    #     (12 distinct names, all of them in turbo.json's globalEnv) plus NODE_ENV=production;
    #     Dockerfile.live carries ZERO. So L0-06 IS a faithful reproduction of live's image build and
    #     a gate build of admin/space would not be — it could fail on config the image sets, or go
    #     green while proving nothing about the shipped bundle.
    #   - The image build is strictly STRONGER here: all three `turbo prune --scope=<app> --docker`
    #     (:21), so a source import of a workspace package missing from that app's dependencies is
    #     dropped by prune and fails inside Docker, while the gate's full node_modules resolves it.
    #   A bundling failure therefore fails the deploy at build_images.sh (which `die`s per image,
    #   :30-33, before the AIO is assembled) instead of reaching dev or prod. The cost is latency,
    #   not coverage: backend, proxy and live build first, so it surfaces minutes later than here.
    #
    # TYPECHECK ONLY. Their runtime coverage is L3-08 (both routes answer 200 + text/html) plus
    # L7-02b/L7-02c, added the same day, which fetch each shell and check that every JS/CSS asset it
    # references loads with a matching content type — "the bundle is intact", not "the app works":
    # L7-02b/c pass on a shell rendering an error boundary, since the error page ships the same
    # assets. L5-80/L5-81 close that half (the first E2E specs ever to open either app, 2026-11-10),
    # and they found a real bug doing it: /spaces still offered "Sign up with Gitea" for the
    # repurposed Pocket ID slot. check:lint and check:format still run in no stage, for any package.
    #
    # Keyed on the exit code, no baseline, for the same reason as L0-05 — and the `|| true` on the
    # grep below is load-bearing: common.sh sets `set -euo pipefail`, so with no "error TS" line in
    # the output (a tsc that failed to RUN: OOM, a react-router typegen failure) the pipe returns 1,
    # set -e fires, and the tail diagnostic and the rm never execute. Measured 2026-11-10.
    ws_tsc=$(mktemp)
    if (cd "$repo" && pnpm turbo run check:types --filter='!web') >"$ws_tsc" 2>&1; then
      echo "PASS L0-08-workspace-typecheck 0 errors (apps/admin, apps/space, apps/live, every @plane/*)"
    else
      echo "FAIL L0-08-workspace-typecheck $(grep -cE "error TS[0-9]+" "$ws_tsc" || true) errors, and nothing in it has a baseline"
      grep -E "error TS[0-9]+" "$ws_tsc" | head -20 || true
      tail -20 "$ws_tsc"
      rm -f "$ws_tsc"
      exit 1
    fi
    rm -f "$ws_tsc"
    ;;

  e2e)
    creds=$DEV_DIR/qa-credentials.env
    bash "$here/l3_00_dev_safety.sh" >/dev/null || die "dev is not safe — refusing to run E2E"
    checkout
    log "reseeding qa (tests start from known data)"
    bash "$here/seed-qa.sh" >/dev/null || die "seed failed"
    trap 'log "reseeding qa after E2E"; bash "$here/seed-qa.sh" >/dev/null 2>&1 || echo "WARN: reseed failed" >&2; rm -rf "$PT_TMP"' EXIT
    # The browsers come from the dotfiles flake at its COMMITTED revision, never from the working
    # tree: install.sh re-locks flake.lock per machine, and a drifted lock silently handed us
    # Playwright 1.63's browsers (revision 1243) for a suite pinned to 1.61.1 (1228). The failure
    # then arrives 5 minutes in as "Executable doesn't exist", which says nothing about the cause.
    dotfiles_rev=$(git -C "$HOME/.dotfiles" rev-parse HEAD)
    nixpkg() { nix build --no-link --print-out-paths --impure --expr \
      "let f = builtins.getFlake \"git+file://$HOME/.dotfiles?rev=$dotfiles_rev\"; in f.inputs.nixpkgs.legacyPackages.x86_64-linux.$1" 2>/dev/null | head -1; }
    nixeval() { nix eval --raw --impure --expr \
      "let f = builtins.getFlake \"git+file://$HOME/.dotfiles?rev=$dotfiles_rev\"; in f.inputs.nixpkgs.legacyPackages.x86_64-linux.$1" 2>/dev/null; }

    # Contract: the npm package decides which browser revision it looks for, so it must be the
    # exact version nix builds. Check it in seconds instead of debugging a launch failure.
    want=$(sed -n 's/^ *"@playwright\/test": *"\([0-9.]*\)".*/\1/p' "$repo/pnpm-workspace.yaml" | head -1)
    have=$(nixeval playwright-driver.version)
    [ -n "$want" ] && [ -n "$have" ] || die "could not read the Playwright versions (fork: '$want', nix: '$have')"
    [ "$want" = "$have" ] || die "Playwright mismatch: the fork pins $want, nixpkgs at dotfiles $dotfiles_rev has $have.
Bring them back together: bump @playwright/test in the fork's pnpm-workspace.yaml to $have, or
deploy the dotfiles commit whose nixpkgs still has $want."
    browsers=$(nixpkg playwright-driver.browsers)
    # Headless WebKit (iPhone project) needs an EGL display; this GPU-less server has no
    # hardware.graphics, so give it nixpkgs' software Mesa (llvmpipe) for this run only.
    mesa=$(nixpkg mesa)
    glvnd=$(nixpkg libglvnd)
    [ -n "$browsers" ] && [ -n "$mesa" ] && [ -n "$glvnd" ] || die "could not build browsers / mesa / libglvnd"
    rc=0
    (
      cd "$repo/apps/web"
      env PT_BASE_URL=https://plane-dev.local.akunito.com \
        PT_MANIFEST="$DEV_DIR/qa-manifest.json" \
        PT_QA_PASSWORD="$(envval "$creds" PT_QA_PASSWORD)" \
        PLAYWRIGHT_BROWSERS_PATH="$browsers" PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS=true \
        __EGL_VENDOR_LIBRARY_DIRS="$mesa/share/glvnd/egl_vendor.d" LIBGL_DRIVERS_PATH="$mesa/lib/dri" \
        GBM_BACKENDS_PATH="$mesa/lib/gbm" LD_LIBRARY_PATH="$glvnd/lib:$mesa/lib" LIBGL_ALWAYS_SOFTWARE=1 \
        corepack pnpm exec playwright test --reporter=line "$@"
    ) || rc=$?
    exit $rc
    ;;

  *) die "unknown command $cmd" ;;
esac
