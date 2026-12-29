#!/usr/bin/env bash

set -euo pipefail

HERE="${BASH_SOURCE[0]%/*}"
[ "$HERE" != "${BASH_SOURCE[0]}" ] || HERE=.
source "$HERE/workspace-utils.sh"

go move next
