#!/bin/sh

set -e

MODE="${1:-area}"

TMP_DIR="${XDG_RUNTIME_DIR:-/tmp}"
TMP_FILE="$(mktemp "$TMP_DIR/screenshot-XXXXXX.png")"

cleanup() {
  rm -f "$TMP_FILE" 2>/dev/null || true
}
trap cleanup EXIT INT TERM HUP

capture() {
  if [ "$MODE" = "full" ]; then
      FOCUSED_OUTPUT=$(swaymsg -t get_outputs | jq -r '.[] | select(.focused == true) | .name')

      if [ -z "$FOCUSED_OUTPUT" ] || [ "$FOCUSED_OUTPUT" = "null" ]; then
          FOCUSED_OUTPUT=$(swaymsg -t get_outputs | jq -r '.[0].name')
      fi

      grim -o "$FOCUSED_OUTPUT" "$TMP_FILE"
  elif [ "$MODE" = "area" ]; then
      grim -g "$(slurp)" "$TMP_FILE"
  elif [ "$MODE" = "clipboard" ]; then
      if ! wl-paste --type image/png > "$TMP_FILE" 2>/dev/null; then
        echo "No image/png in clipboard"
        exit 1
      fi
  else
      echo "Usage: screenshot.sh [full|area|clipboard]"
      exit 1
  fi
}

save_screenshot() {
  SAVED_DIR="$HOME/Pictures/Screenshots"
  mkdir -p "$SAVED_DIR"
  SAVED_FILE="$SAVED_DIR/screenshot-$(date +%Y%m%d-%H%M%S).png"
  cp "$TMP_FILE" "$SAVED_FILE"
  [ -z "${XDG_RUNTIME_DIR:-}" ] || echo "$SAVED_FILE" > "$XDG_RUNTIME_DIR/last-screenshot-path"
}

copy_on_exit() {
  if swappy --help 2>&1 | grep -qE '(^|[[:space:]])-o([[:space:]]|,|$)|--output'; then
    swappy -f "$TMP_FILE" -o - | wl-copy --type image/png
  else
    swappy -f "$TMP_FILE"
    wl-copy --type image/png < "$TMP_FILE"
  fi
}

capture
save_screenshot
copy_on_exit

