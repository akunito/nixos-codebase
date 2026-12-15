"""L0-10 helper: pnpm config that names packages the tree no longer has.

APLANE-52. L0 and L1 prove a lockfile *resolves and compiles*; nothing proves a dependency change
achieved what it was made for. Every stage went green on 2026-11-11 with four `toml` HIGH
advisories in the tree and green again on 2026-11-12 with them gone. This stage cannot check
advisories either — that needs the network and the answer changes without a commit — so it checks
the one thing it can: **the config must not lie about the tree.**

Four lists in pnpm-workspace.yaml name packages and go stale in silence. What each has actually
cost, at COMMIT granularity (an earlier draft of this docstring got this wrong in three places and
the corrections are the point):

  overrides:                `rollup: 4.59.0` and `serialize-javascript: 7.0.5` shipped dead and
                            sat there. The three `@opentelemetry/*` pins were caught pre-commit by
                            an Opus audit and removed IN the react-doctor commit (b872805c41) —
                            they never shipped.
  catalog:                  `@tanstack/react-virtual` and `@tanstack/virtual-core` shipped dead.
                            The subtlest shape: both ARE in the tree at the pinned 3.13.12, so the
                            pin reads satisfied — but no manifest references them as `catalog:`,
                            so pnpm never recorded them in the lockfile's `catalogs:` block and
                            the version came from `@headlessui/react`'s own range.
  minimumReleaseAgeExclude: `@storybook/csf-plugin@10.5.10` shipped dead (10.6 folded that package
                            in). Inert today — no `minimumReleaseAge` is set anywhere — but switch
                            the age gate on and a list naming versions that are gone BLOCKS the
                            install instead of excusing it.
  allowBuilds:              has never shipped a dead entry. `@parcel/watcher` and
                            `msgpackr-extract` left it in the SAME commit as the dependency that
                            brought them (1bfbdcc542). It is checked because it is the same shape
                            and costs nothing, not because it has burned us.

A dead entry is not inert decoration, and not only because it reads like a decision. Measured
2026-11-12: `overrides: rollup: 4.59.0` was rewriting the recorded peer range of
`@rollup/pluginutils@5.2.0` from its declared `^1.20.0||^2.0.0||^3.0.0||^4.0.0` to the literal
`4.59.0`. pnpm's `createVersionsOverrider` is a readPackage hook over EVERY manifest it reads, and
`overrideDeps` writes `peerDeps[name] = newBareSpecifier` when the names match and the ranges
intersect — so an override falsifies the lockfile's record of what a dependency declares even when
the overridden package is absent from the tree. (True of live overrides too: `vite: "catalog:"` is
rewriting vitest's recorded `vite` peer right now. What is specific to a DEAD one is that nothing
justifies the rewrite.)

  python3 l0_10_dead_config.py REPO        -> one line per finding; exit 1 if any
  python3 l0_10_dead_config.py --selftest  -> runs the rules against known-good and known-bad
                                              fixtures; exit 1 if a rule stops working

**Run the selftest first, every time** (l3_config.sh does this for ric_scan.py). A checker whose
parser silently matches nothing passes everything, and we have shipped exactly that shape: a zsh
loop that iterated once over an unsplit variable and reported a clean pass over an EMPTY file. The
selftest therefore models the shapes the REAL file uses — scoped names (82 of 183 catalog keys),
version selectors (11 of 55 override keys) and unquoted list entries — because an audit showed
that a fixture set of plain `rollup`-shaped names stays green while a one-character regex change
stops checking 82 catalog entries. The PASS line's counts are the drift signal; FLOORS below make
a collapse fail rather than pass.

## pnpm semantics this depends on, read from the PINNED pnpm 11.3.0 bundle, not from docs

- `catalog:` and `catalog:default` are THE SAME BLOCK: `catalogNameRaw === "" ? "default" :
  catalogNameRaw`, then `catalogName === "default" ? manifest.catalog ?? manifest.catalogs?.default`.
  So a `catalog:default` reference consumes the `catalog:` entry, and calling it a named catalog
  would be a FALSE FAIL that blocks a deploy.
- `overrides:` keys may carry a parent selector: `DELIMITER_REGEX = /[^ |@]>/` and
  `parsePkgAndParentSelector` splits `parent>child`. Only the CHILD is the overridden package.
- `minimumReleaseAgeExclude` entries go through `parseVersionPolicyRule` + `createMatcher`, so a
  BARE NAME is legal and matches any version, a GLOB is legal, and `name@v1||v2` is a legal union
  of exact versions (a range after `@` throws INVALID_VERSION in pnpm, so it cannot appear).
- `allowBuilds` keys go through the same parser but are matched by SET MEMBERSHIP in
  `createAllowBuildFunction` (`expandedAllowed.has(pkgName)`), with no matcher — so a glob key
  there is silently inert and reporting it is correct, not a false fail. Two mechanisms, one
  parser; do not generalise from one to the other.
- `parseVersionPolicyRule` splits a scoped name at `indexOf("@", 1)`, not at the last `@`. This
  file uses pnpm's algorithm so the two cannot drift apart.
"""

import fnmatch
import os
import re
import sys

MAP_BLOCKS = ("overrides", "allowBuilds", "catalog")
LIST_BLOCKS = ("minimumReleaseAgeExclude",)
# Floors per block: a parse that collapses must FAIL, not pass. Set well under the real counts
# (overrides 55, catalog 183, allowBuilds 4, minimumReleaseAgeExclude 6) so an ordinary edit does
# not trip them and a broken regex does.
BLOCK_FLOORS = {"overrides": 30, "catalog": 120, "allowBuilds": 2, "minimumReleaseAgeExclude": 3}
LOCK_PACKAGE_FLOOR = 500
MANIFEST_FLOOR = 5
# pnpm's own override-selector delimiter.
PARENT_DELIMITER = re.compile(r"[^ |@]>")


def split_name_version(spec):
    """pnpm's `parseVersionPolicyRule` split: scoped names break at the FIRST @ past position 0.

    `@effect/platform@0.94.1` -> (@effect/platform, 0.94.1); `glob` -> (glob, None);
    `minimatch@10` -> (minimatch, 10), where "10" is a RANGE selector, not a version.
    """
    # `find`, not `index`: pnpm uses indexOf, which returns -1 for a scoped name carrying no
    # version (`@babel/core`). `index` raises, and the stage would die on a legal key.
    at = spec.find("@", 1) if spec.startswith("@") else spec.find("@")
    if at <= 0:
        return spec, None
    return spec[:at], spec[at + 1 :]


def override_child(key):
    """`parent>child` -> child; anything else unchanged. Only the child is the overridden package.

    The parent is NOT checked: it may legitimately be a workspace package, which never appears in
    the lockfile's `packages:` section, and a false FAIL here blocks a deploy.
    """
    m = PARENT_DELIMITER.search(key)
    return key[m.end() :] if m else key


def strip_comment(line):
    """Drop a trailing comment. Keys here are package names, so a quoted # does not occur."""
    hashpos = line.find("#")
    return line if hashpos < 0 else line[:hashpos]


def parse_workspace(path):
    """{block: [(key, line_no)]} for the blocks above. Stdlib only, no pyyaml.

    Deliberately NOT a YAML parser: it reads the indented entries under a known top-level key and
    ignores everything else, so a new block cannot silently enter the checked set.

    A COMMENT AT COLUMN 0 must not end a block. It used to: `^\\S` treated `# note` as a new
    top-level key, so a dead entry written after one was dropped and the stage passed clean — a
    silent false PASS one keystroke away, found by audit before this ever ran.
    """
    out = {b: [] for b in MAP_BLOCKS + LIST_BLOCKS}
    globs = []
    block = None
    for n, raw in enumerate(open(path, encoding="utf-8"), 1):
        line = raw.rstrip("\n")
        if not line.strip():
            continue
        if line.lstrip().startswith("#"):
            continue
        if re.match(r"^\S", line):                        # a real top-level key ends the block
            block = line.split(":")[0].strip()
            continue
        body = strip_comment(line).strip()
        if not body:
            continue
        if block == "packages":
            m = re.match(r"^-\s*'?\"?([^'\"]+)'?\"?\s*$", body)
            if m:
                globs.append(m.group(1).strip())
            continue
        if block not in out:
            continue
        if block in LIST_BLOCKS:
            m = re.match(r"^-\s*'?\"?([^'\"]+)'?\"?\s*$", body)
            if m:
                out[block].append((m.group(1).strip(), n))
            continue
        m = re.match(r"^'?\"?([^'\":]+)'?\"?\s*:", body)   # key, quoted or not
        if m:
            out[block].append((m.group(1).strip(), n))
    return out, globs


def parse_lock(path):
    """(names, name@version) from the lockfile's `packages:` section.

    `packages:` keys are plain `name@version`; the peer-suffixed monsters live in `snapshots:`,
    which this deliberately does not read — a name present ONLY there is not a package.
    """
    names, exact = set(), set()
    section = None
    for raw in open(path, encoding="utf-8"):
        if re.match(r"^\S", raw):
            section = raw.split(":")[0].strip()
            continue
        if section != "packages":
            continue
        m = re.match(r"^  '?([^'\s].*?)'?:\s*$", raw)      # exactly 2 spaces, then a non-space
        if not m:
            continue
        spec = m.group(1)
        exact.add(spec)
        names.add(split_name_version(spec)[0])
    return names, exact


def scan_dirs(globs):
    """The directory prefixes to look for workspace manifests in, DERIVED from `packages:`.

    Returns (dirs, unsupported). Hardcoding apps/ and packages/ was correct for this repo and
    would have reported every catalog entry consumed only from a new `tooling/*` member as an
    orphan — a false FAIL nothing in the floors could see. A glob shape this cannot reduce to
    "<dir>/*" is returned as unsupported and makes the stage fail rather than guess.
    """
    dirs, unsupported = [], []
    for g in globs:
        if g.startswith("!"):          # an exclusion only ever REMOVES a member; scanning the
            continue                   # excluded dir would at worst mark an entry used, not dead
        m = re.fullmatch(r"([A-Za-z0-9._-]+)/\*", g)
        if m:
            dirs.append(m.group(1))
        else:
            unsupported.append(g)
    return dirs, unsupported


def catalog_consumers(repo, dirs):
    """Names consuming the DEFAULT catalog, from workspace manifests and from `overrides:` values.

    `"pkg": "catalog:"` and `"pkg": "catalog:default"` both consume `catalog:`'s `pkg` (pnpm
    normalises the empty name to "default"). `"pkg": "catalog:other"` consumes a NAMED catalog,
    which this checker does not read — `check()` refuses to run at all if one exists rather than
    under-counting.
    """
    used = set()
    manifests = [os.path.join(repo, "package.json")]
    for top in dirs:
        d = os.path.join(repo, top)
        if not os.path.isdir(d):
            continue
        for entry in sorted(os.listdir(d)):
            m = os.path.join(d, entry, "package.json")
            if os.path.isfile(m):
                manifests.append(m)
    pair = re.compile(r'"([^"]+)"\s*:\s*"catalog:\s*([^"]*?)\s*"')
    for m in manifests:
        with open(m, encoding="utf-8") as fh:
            for key, named in pair.findall(fh.read()):
                if named in ("", "default"):
                    used.add(split_name_version(key)[0])
    # An override may take its value from the catalog (`vite: "catalog:"`, six of them here), and
    # its key may carry a version selector (`"vite@8": "catalog:"`) or a parent — pnpm resolves the
    # catalog by the target package's NAME, so strip both or the entry reads as an orphan.
    ws = os.path.join(repo, "pnpm-workspace.yaml")
    block = None
    for raw in open(ws, encoding="utf-8"):
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        if re.match(r"^\S", raw):
            block = raw.split(":")[0].strip()
            continue
        if block != "overrides":
            continue
        m = re.match(r"""^\s*'?"?([^'":]+)'?"?\s*:\s*['"]?catalog:\s*([A-Za-z0-9_-]*)""",
                     strip_comment(raw))
        if m and m.group(2) in ("", "default"):
            used.add(split_name_version(override_child(m.group(1).strip()))[0])
    return used, len(manifests)


def matches_any(pattern, names):
    """A name matcher, for the one block pnpm runs through `createMatcher`."""
    if any(c in pattern for c in "*?["):
        return any(fnmatch.fnmatchcase(n, pattern) for n in names)
    return pattern in names


def check(repo):
    """(findings, counts). A finding is a human-readable line; any finding means exit 1."""
    ws_path = os.path.join(repo, "pnpm-workspace.yaml")
    lock_path = os.path.join(repo, "pnpm-lock.yaml")
    for p in (ws_path, lock_path):
        if not os.path.isfile(p):
            return [f"{os.path.basename(p)} is missing — the guard would pass blindly"], {}

    # A named-catalog block needs its own consumer set; refuse rather than under-count.
    for line in open(ws_path, encoding="utf-8"):
        if re.match(r"^catalogs:", line):
            return ["pnpm-workspace.yaml has a `catalogs:` block — this stage only covers the "
                    "default `catalog:`, so extend it instead of letting it pass blindly"], {}

    blocks, globs = parse_workspace(ws_path)
    names, exact = parse_lock(lock_path)

    # FLOORS. Every one of these is a parser failure, not a config failure, and each must FAIL
    # rather than pass: a guard that matches nothing passes everything.
    floors = []
    if len(names) < LOCK_PACKAGE_FLOOR:
        floors.append(f"lockfile parse found only {len(names)} packages (floor {LOCK_PACKAGE_FLOOR})")
    for b, floor in BLOCK_FLOORS.items():
        if len(blocks[b]) < floor:
            floors.append(f"parsed only {len(blocks[b])} entries under `{b}:` (floor {floor})")
    if floors:
        return [f"PARSER IS BROKEN, not the config: {f}" for f in floors], {}

    dirs, unsupported = scan_dirs(globs)
    if unsupported:
        return [f"`packages:` glob {g!r} is a shape this stage cannot scan — extend scan_dirs()"
                for g in unsupported], {}

    findings = []

    for key, line in blocks["overrides"]:
        name, _ver = split_name_version(override_child(key))
        if name not in names:
            findings.append(f"overrides:{line} `{key}` names a package absent from the tree")

    # Matched by SET MEMBERSHIP in pnpm, so a glob key is inert and reporting it is correct.
    for key, line in blocks["allowBuilds"]:
        name, _ver = split_name_version(key)
        if name not in names:
            findings.append(f"allowBuilds:{line} `{key}` names a package absent from the tree")

    for item, line in blocks["minimumReleaseAgeExclude"]:
        name, vers = split_name_version(item)
        if vers is None:                       # a bare name excuses ANY version of it
            if not matches_any(name, names):
                findings.append(f"minimumReleaseAgeExclude:{line} `{item}` is not in the tree")
        elif not any(f"{name}@{v}" in exact for v in vers.split("||")):
            where = "at any version" if matches_any(name, names) is False else "at that version"
            findings.append(f"minimumReleaseAgeExclude:{line} `{item}` is not in the tree {where}")

    used, n_manifests = catalog_consumers(repo, dirs)
    if n_manifests < MANIFEST_FLOOR:
        return [f"PARSER IS BROKEN, not the config: found only {n_manifests} workspace manifests "
                f"(floor {MANIFEST_FLOOR})"], {}
    for key, line in blocks["catalog"]:
        if split_name_version(key)[0] not in used:
            findings.append(f"catalog:{line} `{key}` is an orphan — no manifest or override "
                            f"references it as `catalog:`")

    counts = {
        "overrides": len(blocks["overrides"]),
        "allowBuilds": len(blocks["allowBuilds"]),
        "minimumReleaseAgeExclude": len(blocks["minimumReleaseAgeExclude"]),
        "catalog": len(blocks["catalog"]),
        "packages": len(names),
        "manifests": n_manifests,
    }
    return findings, counts


LOCK_HEAD = "lockfileVersion: '9.0'\n\npackages:\n\n"


def selftest(tmp):
    """Fixtures for every rule in every SHAPE the real file uses, plus the blind-pass floors.

    The shapes matter more than the rules. An audit of the first version showed four one-line
    mutations that kept it green: all its known-bad names were unscoped, unversioned and
    single-quoted, so a regex tweak could stop checking 82 of 183 catalog entries undetected.
    """
    import shutil

    def write(path, text):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(text)

    real = ["glob@11.1.0", "minimatch@10.2.6", "@parcel/watcher@2.5.4", "vite@8.1.6",
            "sharp@0.34.5", "@babel/core@7.29.7", "express@4.22.0", "@storybook/react@10.6.2",
            "storybook-unquoted@1.0.0"]
    # The filler overrides must name packages the fixture tree HAS, or the known-good case fails
    # for a fixture reason and drowns the real assertions.
    real += ["ovr-%d@1.0.0" % i for i in range(BLOCK_FLOORS["overrides"] + 5)]
    pkgs = ["  filler-%d@1.0.0:\n    resolution: {integrity: sha512-x}\n" % i
            for i in range(LOCK_PACKAGE_FLOOR + 50)]
    pkgs += ["  '%s':\n    resolution: {integrity: sha512-x}\n" % s for s in real]
    # A name that exists ONLY under `snapshots:` must stay invisible. BOTH snapshot spellings are
    # here on purpose: an inline `name@ver: {}` does not end in a colon and so could never have
    # matched the packages regex, which made a "read snapshots too" mutation inert against an
    # earlier fixture that had only the inline form.
    lock = (LOCK_HEAD + "".join(pkgs)
            + "\nsnapshots:\n\n  ghost@9.9.9: {}\n\n  phantom@8.8.8:\n    dependencies:\n"
              "      glob: 11.1.0\n")

    # Every block is over its floor, and every block exercises scoped + versioned + both quoting
    # styles, because those are the shapes the real file uses.
    GOOD_HEAD = """packages:
  - packages/*
  - "!packages/excluded"

catalog:
"""
    catalog_entries = "".join('  "cat-%d": "1.0.0"\n' % i for i in range(BLOCK_FLOORS["catalog"] + 5))
    GOOD_CATALOG = """  glob: "11.1.0"
  vite: "8.1.6"
  "@babel/core": "7.29.7"
  "@storybook/react": "10.6.2"
  root-only: "1.0.0"
""" + catalog_entries
    override_filler = "".join("  ovr-%d: 1.0.0\n" % i for i in range(BLOCK_FLOORS["overrides"] + 5))
    GOOD_TAIL = """
overrides:
  glob: 11.1.0
  "minimatch@10": 10.2.6
  "@babel/core@7": 7.29.7
  vite: "catalog:"
  "@storybook/react": "catalog:"
  express>glob: 11.1.0
""" + override_filler + """
allowBuilds:
  "@parcel/watcher": true
  sharp: false
  express: true

minimumReleaseAgeExclude:
  - 'vite@8.1.6'
  - storybook-unquoted@1.0.0
  - '@storybook/react@10.6.2'
  - glob
"""
    # Consumers for every catalog key, in BOTH reference spellings.
    consumers = ['{"dependencies": {"glob": "catalog:", "@babel/core": "catalog:default"}}'] + [
        '{"dependencies": {%s}}' % ", ".join(
            '"cat-%d": "catalog:"' % i for i in range(BLOCK_FLOORS["catalog"] + 5))
    ]

    def case(name, ws, manifests=None):
        root = os.path.join(tmp, name)
        shutil.rmtree(root, ignore_errors=True)
        write(os.path.join(root, "pnpm-lock.yaml"), lock)
        write(os.path.join(root, "pnpm-workspace.yaml"), ws)
        # `root-only` is consumed HERE and nowhere else: without it, dropping the root manifest
        # from the consumer scan left the selftest green and only the real repo noisy.
        write(os.path.join(root, "package.json"),
              '{"devDependencies": {"vite": "catalog:", "@storybook/react": "catalog:default",'
              ' "root-only": "catalog:"}}')
        ms = manifests if manifests is not None else consumers
        for i in range(max(MANIFEST_FLOOR, len(ms))):
            write(os.path.join(root, "packages", "p%d" % i, "package.json"),
                  ms[i] if i < len(ms) else "{}")
        return check(root)

    GOOD = GOOD_HEAD + GOOD_CATALOG + GOOD_TAIL
    failures = []

    findings, counts = case("good", GOOD)
    if findings:
        failures.append("known-good fixture produced findings: %s" % findings)
    # MAGNITUDE assertions, not "not zero": the mutation that mattered dropped 183 keys to 101
    # while staying over any floor.
    want = {"overrides": BLOCK_FLOORS["overrides"] + 11, "catalog": BLOCK_FLOORS["catalog"] + 10,
            "allowBuilds": 3, "minimumReleaseAgeExclude": 4}
    for k, v in want.items():
        if counts.get(k) != v:
            failures.append("known-good parsed %s=%s, expected %s (a shape stopped being read)"
                            % (k, counts.get(k), v))

    bads = {
        "dead override, plain": ("  glob: 11.1.0\n", "  glob: 11.1.0\n  rollup: 4.59.0\n",
                                 "overrides", "rollup"),
        "dead override, SCOPED": ("  glob: 11.1.0\n", '  glob: 11.1.0\n  "@sentry/node": 10.26.0\n',
                                  "overrides", "@sentry/node"),
        "dead override, VERSIONED key": ("  glob: 11.1.0\n", '  glob: 11.1.0\n  "ajv@6": 6.14.0\n',
                                         "overrides", "ajv@6"),
        "dead override, parent>CHILD": ("  glob: 11.1.0\n", "  glob: 11.1.0\n  express>ajv: 6.14.0\n",
                                        "overrides", "express>ajv"),
        "dead allowBuild": ("  sharp: false\n", "  sharp: false\n  msgpackr-extract: true\n",
                            "allowBuilds", "msgpackr-extract"),
        "dead allowBuild, SCOPED": ("  sharp: false\n", '  sharp: false\n  "@swc/core": true\n',
                                    "allowBuilds", "@swc/core"),
        "stale age exclude, version": ("  - 'vite@8.1.6'\n", "  - 'vite@8.0.0'\n",
                                       "minimumReleaseAgeExclude", "vite@8.0.0"),
        "stale age exclude, UNQUOTED": ("  - storybook-unquoted@1.0.0\n", "  - gone-unquoted@1.0.0\n",
                                        "minimumReleaseAgeExclude", "gone-unquoted@1.0.0"),
        "stale age exclude, SCOPED": ("  - '@storybook/react@10.6.2'\n", "  - '@storybook/csf-plugin@10.5.10'\n",
                                      "minimumReleaseAgeExclude", "@storybook/csf-plugin@10.5.10"),
        "stale age exclude, BARE name": ("  - glob\n", "  - rollup\n",
                                         "minimumReleaseAgeExclude", "rollup"),
        "orphan catalog, plain": ('  vite: "8.1.6"\n', '  vite: "8.1.6"\n  zod: "4.6.7"\n',
                                  "catalog", "zod"),
        "orphan catalog, SCOPED": ('  vite: "8.1.6"\n', '  vite: "8.1.6"\n  "@tanstack/react-virtual": "^3.13.12"\n',
                                   "catalog", "@tanstack/react-virtual"),
        # `snapshots:`-only names are not packages.
        "snapshots are not the tree, inline form":
            ("  glob: 11.1.0\n", "  glob: 11.1.0\n  ghost: 9.9.9\n", "overrides", "ghost"),
        "snapshots are not the tree, BLOCK form":
            ("  glob: 11.1.0\n", "  glob: 11.1.0\n  phantom: 8.8.8\n", "overrides", "phantom"),
    }
    for label, (old, new, block, needle) in bads.items():
        assert old in GOOD, label
        findings, _ = case("bad", GOOD.replace(old, new, 1))
        if not any(f.startswith(block) and needle in f for f in findings):
            failures.append("known-bad %r NOT caught (findings: %s)" % (label, findings))

    # Known-GOOD shapes that must NOT be reported, each a false FAIL that would block a deploy.
    goods = {
        "catalog:default consumes catalog:": (GOOD, [
            '{"dependencies": {"glob": "catalog:default", "@babel/core": "catalog:"}}',
            consumers[1]]),
        "a catalog key consumed only by the ROOT manifest": (GOOD, None),
        "a bare-name age exclude of a present package": (
            GOOD.replace("  - glob\n", "  - 'glob'\n"), None),
        "a version UNION age exclude where one version is present": (
            GOOD.replace("  - 'vite@8.1.6'\n", "  - 'vite@8.0.0||8.1.6'\n"), None),
        "a GLOB age exclude that matches something": (
            GOOD.replace("  - glob\n", "  - '@storybook/*'\n"), None),
        "a versioned override key taking its value from the catalog": (
            GOOD.replace('  vite: "catalog:"\n', '  "vite@8": "catalog:"\n'), None),
        "a column-0 comment inside a block does not end it": (
            GOOD.replace("\noverrides:\n", "\n# a note at column zero\noverrides:\n"), None),
    }
    for label, (ws, manifests) in goods.items():
        findings, _ = case("good2", ws, manifests)
        if findings:
            failures.append("known-GOOD %r was wrongly reported: %s" % (label, findings))

    # A dead entry AFTER a column-0 comment must still be caught (the false PASS an audit found).
    findings, _ = case("comment", GOOD.replace(
        "  glob: 11.1.0\n  \"minimatch@10\"", "  glob: 11.1.0\n# note\n  rollup: 4.59.0\n  \"minimatch@10\""))
    if not any(f.startswith("overrides") and "rollup" in f for f in findings):
        failures.append("a dead override after a column-0 comment was NOT caught: %s" % findings)

    # Blind-pass floors: each must FAIL.
    for label, mk in {
        "a 1-package lockfile": lambda r: (
            write(os.path.join(r, "pnpm-lock.yaml"), LOCK_HEAD + "  glob@11.1.0:\n"),
            write(os.path.join(r, "pnpm-workspace.yaml"), GOOD),
            write(os.path.join(r, "package.json"), "{}")),
        "a collapsed catalog block": lambda r: (
            write(os.path.join(r, "pnpm-lock.yaml"), lock),
            write(os.path.join(r, "pnpm-workspace.yaml"), GOOD_HEAD + '  glob: "11.1.0"\n' + GOOD_TAIL),
            write(os.path.join(r, "package.json"), "{}")),
    }.items():
        root = os.path.join(tmp, "floor")
        shutil.rmtree(root, ignore_errors=True)
        os.makedirs(root, exist_ok=True)
        mk(root)
        findings, _ = check(root)
        if not any("PARSER IS BROKEN" in f for f in findings):
            failures.append("%s did not trip a floor: %s" % (label, findings))

    root = os.path.join(tmp, "nomanifests")
    shutil.rmtree(root, ignore_errors=True)
    write(os.path.join(root, "pnpm-lock.yaml"), lock)
    write(os.path.join(root, "pnpm-workspace.yaml"), GOOD)
    write(os.path.join(root, "package.json"), "{}")
    findings, _ = check(root)
    if not any("workspace manifests" in f for f in findings):
        failures.append("a repo with no workspace manifests did not trip the floor: %s" % findings)

    root = os.path.join(tmp, "namedcatalog")
    shutil.rmtree(root, ignore_errors=True)
    write(os.path.join(root, "pnpm-lock.yaml"), lock)
    write(os.path.join(root, "pnpm-workspace.yaml"), GOOD + "\ncatalogs:\n  extra:\n    glob: 11.1.0\n")
    write(os.path.join(root, "package.json"), "{}")
    findings, _ = check(root)
    if not any("only covers the default" in f for f in findings):
        failures.append("a named `catalogs:` block did not stop the stage: %s" % findings)

    # A glob shape scan_dirs cannot reduce must stop the stage, not be guessed at.
    findings, _ = case("oddglob", GOOD.replace("  - packages/*\n", "  - packages/**/sub\n"))
    if not any("cannot scan" in f for f in findings):
        failures.append("an unsupported `packages:` glob did not stop the stage: %s" % findings)

    # A member dir named only by the globs must be scanned (the hardcoded-dirs false FAIL).
    root = os.path.join(tmp, "newdir")
    shutil.rmtree(root, ignore_errors=True)
    write(os.path.join(root, "pnpm-lock.yaml"), lock)
    write(os.path.join(root, "pnpm-workspace.yaml"),
          GOOD.replace("  - packages/*\n", "  - packages/*\n  - tooling/*\n"))
    write(os.path.join(root, "package.json"), '{"devDependencies": {"vite": "catalog:"}}')
    write(os.path.join(root, "tooling", "t0", "package.json"),
          '{"dependencies": {"@storybook/react": "catalog:"}}')
    for i, m in enumerate(consumers):
        write(os.path.join(root, "packages", "p%d" % i, "package.json"), m)
    for i in range(len(consumers), MANIFEST_FLOOR):
        write(os.path.join(root, "packages", "p%d" % i, "package.json"), "{}")
    findings, _ = check(root)
    if any("@storybook/react" in f for f in findings):
        failures.append("a `tooling/*` member was not scanned for catalog consumers: %s" % findings)

    missing = os.path.join(tmp, "missing")
    os.makedirs(missing, exist_ok=True)
    findings, _ = check(missing)
    if not any("is missing" in f for f in findings):
        failures.append("a missing pnpm-workspace.yaml did not fail: %s" % findings)

    return failures


USAGE = "usage: l0_10_dead_config.py REPO | --selftest"


def main():
    if len(sys.argv) != 2:
        print(USAGE)
        return 2
    if sys.argv[1] == "--selftest":
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            failures = selftest(tmp)
        for f in failures:
            print("SELFTEST %s" % f)
        if failures:
            return 1
        print("selftest ok")
        return 0

    # An uncaught exception in python exits 1, which is exactly the code "there are findings"
    # uses — so a traceback would reach the gate as a normal FAIL and the caller would print
    # "0 entr(ies) name packages the tree does not have" as its headline. Measured 2026-11-12 by
    # injecting a crash. Exit 3 instead, so the caller can say which happened.
    try:
        findings, counts = check(sys.argv[1])
    except Exception:
        import traceback

        traceback.print_exc()
        print("the checker itself crashed — this is NOT a config finding")
        return 3
    for f in findings:
        print(f)
    if findings:
        return 1
    print("clean: %s" % ", ".join("%s=%s" % kv for kv in sorted(counts.items())))
    return 0


if __name__ == "__main__":
    sys.exit(main())
