# AINF-644 P2: import the private part of a mixed file (class private in the public-export allow-list, or git-crypt).
# The public snapshot drops the part, so only there the importer gets `fallback`. A canonical checkout has workbench/
# (git-crypt, never exported) and MUST have the part: a renamed or deleted part fails evaluation instead of silently
# building the machine without its private config. The gate (workbench/public-export/gate.py dangling-import) accepts
# a reference to a dropped file only on the line that calls this file.
# A git-crypt part is ciphertext on a locked checkout: give one only to profiles evaluated unlocked (DESK, VPS_PROD);
# lib/ and shared module lists take plaintext private parts (Aga's machines evaluate locked). DESK_A_DEV evaluates
# locked: it takes DESK-config.nix's `withoutPrivate` (no DESK-private.nix, no domains.nix; guard
# scripts/tests/desk-a-dev-locked-eval.sh). DESK_VMDESK still imports DESK's private part (evaluated unlocked only).
path: fallback:
if builtins.pathExists path then import path
else if builtins.pathExists ../workbench then throw "importPrivate: ${baseNameOf path} is missing in a canonical checkout (AINF-644)"
else fallback
