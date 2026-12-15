#!/usr/bin/env bash
# AINF-644: every NEW path (added, or the target of a rename) must be git-crypt or have a row in the public-export
# allow-list workbench/public-export/rules/classes.tsv; otherwise the commit is refused. Called by pre-commit (and so by
# pre-merge-commit). Reads only the paths, the .gitattributes of the index and the decrypted classes.tsv of the working
# tree: never the content of a staged file. Row syntax and matching = workbench/public-export/classes.py (exact path,
# `dir/` prefix, or a glob whose only wildcard is `*`, which crosses `/` in [[ == ]] as in fnmatch).
# Silent no-op where classes.tsv is absent or still ciphertext (locked checkout): stage.py quarantines such paths.
set -uo pipefail
top=$(git rev-parse --show-toplevel 2>/dev/null) || exit 0
classes=${DOTFILES_CLASSES_TSV:-$top/workbench/public-export/rules/classes.tsv}
[ -f "$classes" ] || exit 0
[ "$(head -c 9 "$classes" | tr -d '\0')" != GITCRYPT ] || exit 0

# --no-renames: a rename shows up as its new path (A), which needs its own class. Through a file, not `< <(…)`: mapfile
# cannot see a process substitution fail, so a failed diff read as "nothing added" (2026-12-14 audit, measured)
list=$(mktemp) || exit 1
trap 'rm -f "$list"' EXIT
if ! git diff --cached --name-only -z --no-renames --diff-filter=A > "$list"; then
    echo "check-export-class: git diff --cached failed; commit refused" >&2
    exit 1
fi
mapfile -d '' -t added < "$list"
[ ${#added[@]} -gt 0 ] || exit 0

declare -A crypt=() exact=()
while IFS= read -r -d '' f && IFS= read -r -d '' _ && IFS= read -r -d '' v; do
    [[ $v == git-crypt* ]] && crypt["$f"]=1
done < <(printf '%s\0' "${added[@]}" | git check-attr --cached -z --stdin filter)

dirs=() globs=()
while IFS=$'\t' read -r p _rest; do
    case $p in '' | '#'*) continue ;; esac
    if [[ $p == */ ]]; then dirs+=("$p")
    elif [[ $p == *'*'* ]]; then globs+=("$p")
    else exact["$p"]=1
    fi
done < "$classes"

bad=0
for f in "${added[@]}"; do
    [ -n "${crypt[$f]:-}" ] && continue
    [ -n "${exact[$f]:-}" ] && continue
    for d in "${dirs[@]}"; do [[ $f == "$d"* ]] && continue 2; done
    for g in "${globs[@]}"; do
        # shellcheck disable=SC2053  # $g unquoted on purpose: it is the pattern
        [[ $f == $g ]] && continue 2
    done
    printf "pre-commit: new path '%s' has no public-export class (AINF-644): add the row '%s<TAB>public|mixed|private' to workbench/public-export/rules/classes.tsv (private = never published; docs/ and .claude/ need their own row), or encrypt it in .gitattributes (git-crypt)\n" "$f" "$f" >&2
    bad=1
done
exit $bad
