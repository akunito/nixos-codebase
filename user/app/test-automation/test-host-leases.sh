# test-host lease store: runs on the VPS (`sh -s -- OP ARGS < this` over ssh). One file, one line per project:
#   PROJECT HOST EXPIRY_EPOCH HOLDER SINCE_EPOCH
# Every operation runs under flock; expired lines are dropped (and the file rewritten) only when there are some, so a
# crashed session's lease dies by TTL and a plain `list` writes nothing.
#   list | lease PROJECT HOST TTL_SECS HOLDER | release PROJECT
# Output: data lines, or `OK …`; any failure prints `ERR <reason>` and exits 5 (store) or 64 (usage), never 255/124
# (those mean "unreachable" to the client) — except a failing `exec 9>>lock` redirection, which ends the script
# without the ERR line (the client then reports a store error from the exit status). Written for plain sh without
# errexit: a rewrite goes to a temp file whose awk/printf must succeed before `mv` replaces the store.
# The caller validated every argument ([A-Za-z0-9._:@-]); expiry is computed here (one clock for every machine).
set -u
err() { echo "ERR $2"; exit "$1"; }
d=${TH_LEASE_DIR:-$HOME/.local/state/test-host}
mkdir -p "$d" || err 5 "cannot create $d"
f=$d/leases
: >> "$f" || err 5 "cannot create $f"
exec 9>>"$d/lock" || err 5 "cannot open $d/lock"
flock -w 10 9 || err 5 "lock timeout"
now=$(date +%s) || err 5 "date failed"
op=${1:-list}
[ $# -gt 0 ] && shift
# write FILTER-AWK-PROGRAM [extra line]: rewrite the store through a temp file, atomically
rewrite() {
  awk -v now="$now" -v p="${2:-}" "$1" "$f" > "$f.tmp" || { rm -f "$f.tmp"; err 5 "awk failed"; }
  if [ -n "${3:-}" ]; then printf '%s\n' "$3" >> "$f.tmp" || { rm -f "$f.tmp"; err 5 "write failed"; }; fi
  mv -f "$f.tmp" "$f" || { rm -f "$f.tmp"; err 5 "mv failed"; }
}
expired=$(awk -v now="$now" '!(NF >= 5 && $3 > now)' "$f" | wc -l) || err 5 "read failed"
[ "$expired" -gt 0 ] && rewrite 'NF >= 5 && $3 > now'
case $op in
  list) cat "$f" || err 5 "read failed" ;;
  lease)
    [ $# -eq 4 ] || err 64 "lease needs PROJECT HOST TTL HOLDER"
    case $3 in '' | *[!0-9]*) err 64 "TTL must be seconds" ;; esac
    rewrite '$1 != p' "$1" "$1 $2 $((now + $3)) $4 $now"
    echo "OK $1 $2 $((now + $3))" ;;
  release)
    [ $# -eq 1 ] || err 64 "release needs PROJECT"
    n=$(awk -v p="$1" '$1 == p' "$f" | wc -l) || err 5 "read failed"
    [ "$n" -gt 0 ] && rewrite '$1 != p' "$1"
    echo "OK released $n" ;;
  *) err 64 "unknown op $op" ;;
esac
exit 0
