# entry — runs INSIDE the games sandbox as games: starts the game with the pinned Proton through umu.
# Header (Nix): JQ UMU. Env from bwrap: GAME_SLUG GAMES_JSON HOME (this game's home), UMU_RT_DIR, DISPLAY, PULSE_SERVER.
set -euo pipefail
game=$("$JQ" -ce --arg s "$GAME_SLUG" '.[$s]' "$GAMES_JSON")
get() { "$JQ" -r "$1" <<<"$game"; }
# the runtime is seeded by games-launcher@ outside the sandbox; $UMU_RT_DIR is this game's overlay of it
[ -f "$UMU_RT_DIR/.installed.ok" ] || { echo "entry: runtime missing at $UMU_RT_DIR" >&2; exit 1; }
export PROTONPATH WINEPREFIX GAMEID UMU_RUNTIME_UPDATE=0 WINEDLLOVERRIDES
PROTONPATH=$(get .proton); WINEPREFIX="$HOME/prefixes/$GAME_SLUG"; GAMEID=$(get .gameId)
WINEDLLOVERRIDES=$(get .dllOverrides)
while IFS= read -r kv; do export "${kv?}"; done < <("$JQ" -r '.env | to_entries[] | "\(.key)=\(.value)"' <<<"$game")
mkdir -p "$WINEPREFIX" "$HOME/run"
preload=$(get '.preload // empty')
exe="$(get .dir)/$(get .exe)"
mapfile -t args < <("$JQ" -r '.args[]' <<<"$game")
cd "$(dirname "$exe")"
if [ -n "$preload" ]; then export LD_PRELOAD="$HOME/$preload"; fi
exec "$UMU" "$exe" "${args[@]}"
