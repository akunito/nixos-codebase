# shellcheck shell=bash disable=SC2034  # mf_*, why: outputs read by the callers
# AINF-624: the ONE appmanifest reader for the shared Steam library, sourced by the Steam wrapper's guard and by
# steam-shared-tools-reclaim (system/app/shared-steam-library.nix), so the two never disagree on a manifest.
# readman PATH: 0 and $mf_installdir/$mf_appid/$mf_flags set only for a manifest that passes every rule below;
# else 1 with the reason in $why. Needs coreutils (stat, timeout, head, tr) and $BASH.
# - Regular file (lstat), and the file actually opened is that same inode (dev:ino of the opened fd == lstat before and
#   after the read): a swap to a symlink or a FIFO between the test and the open is caught; a FIFO open is killed by
#   `timeout` instead of hanging the Steam start.
# - At most 64 KiB (65537 bytes are read, more rejects); no NUL byte (`$(...)` would drop it silently: NULs become
#   \001, which the grammar rejects like every other control byte).
# - STRICT line grammar (round-4 audit): Valve KeyValues ignore key case and accept unquoted tokens, // comments, [$cond]
#   and #include/#base (not tested against Steam), so Steam could read another installdir than a lenient reader.
#   Allowed lines: ws "{", ws "}", ws "key", ws "key" ws "value" (+ optional \r). Keys and values: no ", no control
#   byte; keys no backslash; values a backslash only in the escaped pairs \\ (Steamworks Shared's nested install-script
#   paths, 228980 on DESK and DESK_A) and \" (how Steam writes a " inside a value, e.g. a game name; rejecting it would
#   make the guard refuse Steam for both users). Anything else rejects the whole manifest. installdir and appid exactly once,
#   StateFlags at most once, at the top level of the one AppState block, keys compared case-insensitively.
# - installdir: no backslash (so no \" either) at all, no "/", not starting with ".", no "..", not empty; appid: digits only.
# Measured 2026-12-01, all accepted: aga's 6 appmanifests on DESK_A (library 0 + shared) and akunito's 10 on DESK
# (2 libraries).
parse_man() {
  local LC_ALL=C line depth=0 pend="" roots=0 lk ni=0 na=0 nf=0
  local t=$'\t' rk rkv ro rc
  rk='^[ '$t']*"([^"\\[:cntrl:]]*)"$'
  rkv='^[ '$t']*"([^"\\[:cntrl:]]*)"[ '$t']+"((\\\\|\\"|[^"\\[:cntrl:]])*)"$'
  ro='^[ '$t']*[{]$'; rc='^[ '$t']*[}]$'
  mf_installdir=""; mf_appid=""; mf_flags=""; why=""
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    if [[ $line =~ $ro ]]; then
      [[ -n $pend ]] || { why="'{' without a key"; return 1; }
      pend=""; depth=$((depth + 1)); continue
    fi
    [[ -z $pend ]] || { why="a key without a value or block"; return 1; }
    if [[ $line =~ $rc ]]; then
      ((depth > 0)) || { why="unbalanced '}'"; return 1; }
      depth=$((depth - 1)); continue
    fi
    if [[ $line =~ $rkv ]]; then
      ((depth > 0)) || { why="a value outside the root block"; return 1; }
      if ((depth == 1)); then
        lk=${BASH_REMATCH[1],,}
        case $lk in
          installdir) ni=$((ni + 1)); mf_installdir=${BASH_REMATCH[2]} ;;
          appid) na=$((na + 1)); mf_appid=${BASH_REMATCH[2]} ;;
          stateflags) nf=$((nf + 1)); mf_flags=${BASH_REMATCH[2]} ;;
        esac
      fi
      continue
    fi
    if [[ $line =~ $rk ]]; then
      if ((depth == 0)); then roots=$((roots + 1)); [[ ${BASH_REMATCH[1],,} == appstate ]] || { why="root is not AppState"; return 1; }; fi
      if ((depth == 1)); then
        case ${BASH_REMATCH[1],,} in installdir) ni=$((ni + 1)) ;; appid) na=$((na + 1)) ;; stateflags) nf=$((nf + 1)) ;; esac
      fi
      pend=1; continue
    fi
    why="line not allowed by the strict grammar: ${line:0:60}"; return 1
  done <<<"$mtext"
  [[ -z $pend && $depth == 0 && $roots == 1 ]] || { why="not one balanced AppState block"; return 1; }
  [[ $ni == 1 && $na == 1 && $nf -le 1 ]] || { why="installdir/appid/StateFlags not exactly once (case-insensitive)"; return 1; }
  [[ $mf_appid =~ ^[0-9]+$ ]] || { why="appid '$mf_appid' is not a number"; return 1; }
  if [[ -z $mf_installdir || $mf_installdir == *\\* || $mf_installdir == */* || $mf_installdir == .* || $mf_installdir == *..* ]]; then
    why="installdir '$mf_installdir' is not a plain folder name"; return 1
  fi
  return 0
}
readman() {
  local LC_ALL=C p=$1 pre post out got
  mtext=""; mf_installdir=""; mf_appid=""; mf_flags=""; why=""
  [[ -f $p && ! -L $p ]] || { why="not a regular file"; return 1; }
  pre=$(stat -c %d:%i -- "$p" 2>/dev/null) || { why="cannot stat"; return 1; }
  # shellcheck disable=SC2016  # $1 expands in the child
  out=$(timeout 5 "$BASH" -c 'exec 3<"$1" || exit 1; stat -L -c %d:%i /proc/self/fd/3 || exit 1; head -c 65537 <&3 | tr "\0" "\001"' _ "$p" 2>/dev/null; printf x)
  got=${out%%$'\n'*}; mtext=${out#*$'\n'}; mtext=${mtext%x}
  post=$(stat -c %d:%i -- "$p" 2>/dev/null)
  if [[ $got != "$pre" || $post != "$pre" || -L $p || ! -f $p ]]; then mtext=""; why="changed or swapped while read"; return 1; fi
  if ((${#mtext} > 65536)); then mtext=""; why="larger than 64 KiB"; return 1; fi
  mtext=${mtext%$'\n'}  # the file's final newline (here-string below adds one)
  parse_man
}
