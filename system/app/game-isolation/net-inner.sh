# net-inner CMD... — runs as root of pasta's user+network namespace (games-owned, opt-in network only): loads the egress
# allowlist into THIS namespace, then execs CMD (bwrap, which drops every capability for the game and maps it back to
# the games uid in a nested user namespace, so the game cannot change these rules: measured "Operation not permitted").
# Measured 2026-12-14: without these rules the LAN and the tailnet were reachable through pasta (pfSense 443, NAS 5000).
# Header (Nix): NFT RULES (nft file: internet + the resolvers only)
set -euo pipefail
"$NFT" -f "$RULES"
exec "$@"
