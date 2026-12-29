#!/usr/bin/env bash
[ -s "$1/config.json" ] || { mkdir -p "$1" && cat "$2" > "$1/config.json"; }
