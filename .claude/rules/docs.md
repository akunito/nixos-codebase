---
paths:
  - "docs/**"
  - "scripts/generate_docs_index.py"
---

# Documentation Rules

## Location Rules

- **README.md**: allowed in project root and any subdirectory (explains folder)
- **All other docs**: MUST be in `docs/` directory
- **NEVER** create .md files outside `docs/` (except README.md)

## Frontmatter (MANDATORY)

Every doc file MUST have YAML frontmatter:

```yaml
---
id: category.subcategory.identifier  # Stable, unique ID (never changes)
summary: One-line description
tags: [tag1, tag2]                   # Lowercase
related_files: [path/**]             # File globs (optional)
date: YYYY-MM-DD
status: draft | published
---
```

## Index Generation

After adding major docs/modules or restructuring, regenerate:

```bash
python3 scripts/generate_docs_index.py
```

This produces `docs/00_ROUTER.md`, `docs/01_CATALOG.md`, and `docs/00_INDEX.md` (plaintext docs and modules only) plus `docs/00_ROUTER.private.md` / `docs/01_CATALOG.private.md` (git-crypt docs; written only from an unlocked checkout). Look up encrypted docs in the private pair. Never copy a summary of an encrypted doc into a plaintext file: until 2026-12-07 the router did that for 161 docs and undid their encryption.

## Key Rules

- **UPDATE existing docs** when adding features -- don't create new files
- **APPEND** to existing sections rather than duplicating content
- **PRESERVE** document IDs -- they are stable identifiers
- Keep individual docs **under 300 lines** (~4,500 tokens)
- If a doc grows beyond 300 lines, split into subdirectory with README.md index

## Documentation During Feature Work

- When adding/modifying a Nix module: check for related doc, update it
- When adding/removing feature flags in `lib/defaults.nix`: update `docs/profile-feature-flags.md`
- After any doc changes: run `python3 scripts/generate_docs_index.py` and stage results

## Encryption (audit 2026-12-07: `workbench/public-export/AUDIT-2026-12-07.md`)

- **Public OK** (decided 2026-10-23): Diego's own domains, emails, VPS IP, hostnames, LAN and Tailscale IPs, service descriptions.
- **Never in plaintext** (files, comments, commit messages): credentials of any kind; other people's names, emails, handles (family, friends, colleagues); health, finances; legal matters; employer names and internal systems.
- Put such docs under an encrypted path (`docs/akunito/{infrastructure,plans,research,gaming,finance}/`, `workbench/`, `.claude/reference/`, `docs/handoffs/`) or add a pattern to `.gitattributes` — only for paths no Nix evaluation reads: Aga's machines evaluate a LOCKED checkout.
- git-crypt hides contents, not FILE NAMES and not commit messages: keep both neutral.
