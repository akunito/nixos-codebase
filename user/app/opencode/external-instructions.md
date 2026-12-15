# opencode-external: cloud model in a sandbox

This session runs on a cloud API inside a bubblewrap sandbox (`opencode-external`, `user/app/opencode/opencode.nix`). Encrypted files (git-crypt: `secrets/`, `workbench/`, `docs/guides/`, private plans) and credentials are masked: reading them fails with "Permission denied" on purpose. Do not try to work around it (docker mounts, /proc, other users, copies) and do not treat the empty result as the real content; if a task needs a secret value, say so and stop. `sudo` does not work here, so deploys (`install.sh`, `deploy.sh`) are for a local session or Diego.

`claude` (Claude Code) is logged in here with Diego's account: delegate with `claude -p`. Its memory and transcripts stay masked.
