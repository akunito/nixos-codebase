#!/usr/bin/env bash
# Runs the block-nixos-rebuild hook (PreToolUse, Bash; relaxation-only design, see the hook header) against synthetic
# commands. run deny/pass asserts a verdict; gap asserts that the hook AND the old hook both allow a real invocation
# (old-hook gaps the relaxation-only design keeps on purpose); "old FP kept" cases are text-only mentions the old hook
# denies and the hook no longer relaxes (outside the allow-list). Then a DIFFERENTIAL run against the old hook
# (pinned at $OLD_REV): every case where old=deny and new=allow must be in JUSTIFIED below (reviewed by hand) or the
# test fails; old=allow/new=deny is impossible by design and also fails. Cases: every case above, the Opus audit
# cases (2026-12-14, rounds 1-3) and the real-command corpus.
# Usage: scripts/tests/block-nixos-rebuild-test.sh [--no-corpus]   HOOK=path selects the file under test
#        scripts/tests/block-nixos-rebuild-test.sh --build-corpus  (re)extract the corpus from ~/.claude/projects
# Corpus: Bash commands mentioning nixos-rebuild/switch-to-configuration in Claude transcripts before
# 2026-12-15T00:00Z, one JSON string per line, kept OUTSIDE the repo (private paths, IPs): $CORPUS, default
# ~/.local/state/claude-hook-corpus/nixos-rebuild-cmds.jsonl (511 commands on DESK, 2026-12-14). Missing -> FAIL
# unless --no-corpus.
set -uo pipefail
NO_CORPUS=0; [ "${1:-}" = "--no-corpus" ] && NO_CORPUS=1

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
# Default is the live hook (promoted 2026-12-14); HOOK=path tests a candidate.
HOOK=${HOOK:-"$ROOT/.claude/hooks/block-nixos-rebuild.sh"}
OLD_REV=${OLD_REV:-a5db7ae0}
CORPUS=${CORPUS:-"$HOME/.local/state/claude-hook-corpus/nixos-rebuild-cmds.jsonl"}

if [ "${1:-}" = "--build-corpus" ]; then
    mkdir -p "$(dirname "$CORPUS")"
    find "$HOME/.claude/projects" -name '*.jsonl' -print0 | xargs -0 grep -h -E '"name":"Bash"' | grep -E 'nixos-rebuild|switch-to-conf' \
      | jq -c 'select(.type=="assistant" and (.timestamp // "") < "2026-12-15T00:00:00Z") | .message.content[]?
               | select(.type=="tool_use" and .name=="Bash") | .input.command | select(test("nixos-rebuild|switch-to-conf"; "i"))' 2>/dev/null \
      | sort -u > "$CORPUS"
    echo "corpus: $(wc -l < "$CORPUS") commands in $CORPUS"; exit 0
fi

OLD_HOOK=$(git -C "$ROOT" show "$OLD_REV:.claude/hooks/block-nixos-rebuild.sh") || { echo "FAIL cannot read the old hook at $OLD_REV"; exit 1; }

pass=0; fail=0
CASES=()
# verdict FILE CMD | verdict -t HOOKTEXT CMD  ->  deny | pass
verdict() {
    local out
    if [ "$1" = -t ]; then out=$(jq -n --arg c "$3" '{tool_name:"Bash",tool_input:{command:$c}}' | bash -c "$2")
    else out=$(jq -n --arg c "$2" '{tool_name:"Bash",tool_input:{command:$c}}' | bash "$1"); fi
    if printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1; then echo deny; else echo pass; fi
}
# expect: deny | pass. $3 = tool_input.command
run() {
    local expect=$1 name=$2 cmd=$3 got
    CASES+=("$cmd")
    got=$(verdict "$HOOK" "$cmd")
    if [ "$got" = "$expect" ]; then pass=$((pass + 1)); echo "ok   [$expect] $name"
    else fail=$((fail + 1)); echo "FAIL [want $expect got $got] $name"; printf '%s\n' "$cmd" | head -5 | sed 's/^/     /'; fi
}
# gap NAME CMD: a real invocation the old hook misses; asserts both hooks allow it (documents the inherited gap)
gap() {
    local got old
    CASES+=("$2")
    got=$(verdict "$HOOK" "$2"); old=$(verdict -t "$OLD_HOOK" "$2")
    if [ "$got" = pass ] && [ "$old" = pass ]; then pass=$((pass + 1)); echo "gap  [allowed, old hook too] $1"
    else fail=$((fail + 1)); echo "FAIL [gap: new=$got old=$old] $1"; fi
}
# aud CMD: Opus audit case (2026-12-14), differential only
aud() { CASES+=("$1"); }

# shellcheck disable=SC2016  # $ and backticks are test input
{
# --- must deny ---
run deny "plain switch"                      'nixos-rebuild switch --flake .#DESK'
run deny "sudo switch"                       'sudo nixos-rebuild switch'
run deny "boot"                              'sudo nixos-rebuild boot --flake .#DESK'
run deny "test"                              'nixos-rebuild test'
run deny "options before the verb"           'sudo nixos-rebuild --flake .#VPS_PROD -L switch'
run deny "nixos-rebuild-ng"                  'sudo nixos-rebuild-ng switch'
run deny "after &&"                          'cd ~/.dotfiles && sudo nixos-rebuild switch'
run deny "after ;"                           'git pull; nixos-rebuild boot'
run deny "after ||"                          'false || nixos-rebuild test'
run deny "in a pipeline"                     'sudo nixos-rebuild switch 2>&1 | tee /tmp/log'
run deny "command builtin"                   'command nixos-rebuild switch'
run deny "exec"                              'exec nixos-rebuild switch'
run deny "env + assignment"                  'sudo -E env NIX_CONFIG=x nixos-rebuild switch'
run deny "leading assignment"                'NIXOS_INSTALL_BOOTLOADER=1 nixos-rebuild switch'
run deny "timeout/nice/nohup wrappers"       'nohup nice -n 5 timeout 900 nixos-rebuild switch &'
run deny "store path"                        '/nix/store/abc123-nixos-rebuild-ng-25.05/bin/nixos-rebuild switch'
run deny "current-system path"               'sudo /run/current-system/sw/bin/nixos-rebuild boot'
run deny "nix run nixpkgs#nixos-rebuild"     'nix run nixpkgs#nixos-rebuild -- switch --flake .#DESK'
run deny "ssh single-quoted payload"         "ssh -A akunito@100.64.0.6 'sudo nixos-rebuild switch'"
run deny "ssh double-quoted payload"         'ssh -A -p 56777 akunito@host "cd ~/.dotfiles && sudo nixos-rebuild switch --flake .#VPS_PROD"'
run deny "ssh unquoted args"                 'ssh host sudo nixos-rebuild switch'
run deny "ssh nested sh -c"                  $'ssh host "sudo sh -c \'nixos-rebuild switch\'"'
run deny "bash -c"                           "bash -c 'nixos-rebuild switch'"
run deny "sudo sh -c, later statement"       "sudo sh -c 'echo hi; nixos-rebuild boot'"
run deny "eval"                              'eval "nixos-rebuild switch"'
run deny "sudo -s with a string"             "sudo -s 'nixos-rebuild switch'"
run deny "env -S split string"               "env -S 'nixos-rebuild switch'"
gap  "heredoc into ssh"                  $'ssh host <<\'EOF\'\ncd ~/.dotfiles\nsudo nixos-rebuild switch\nEOF'
gap  "heredoc into bash via pipe"        $'cat <<EOF | sudo bash\nnixos-rebuild test\nEOF'
run deny "echo piped into ssh bash"          "echo 'sudo nixos-rebuild switch' | ssh host bash"
run deny "here-string into bash"             "bash <<< 'nixos-rebuild switch'"
gap  "command substitution"              'x=$(sudo nixos-rebuild switch)'
gap  "substitution inside double quotes" 'echo "result: $(nixos-rebuild boot)"'
gap  "backticks"                         'echo `nixos-rebuild switch`'
gap  "process substitution"              'diff <(nixos-rebuild switch) /dev/null'
gap  "substitution in an unquoted heredoc" $'cat > /tmp/x <<EOF\n$(sudo nixos-rebuild switch)\nEOF'
gap  "\${..:-\$(..)} default"            'echo ${X:-$(nixos-rebuild switch)}'
gap  "subshell"                          '(cd /etc/nixos && nixos-rebuild switch)'
gap  "brace group"                       '{ nixos-rebuild switch; }'
gap  "if/then"                           'if true; then nixos-rebuild boot; fi'
gap  "for loop over hosts with ssh"      'for h in a b; do ssh -A "$h" sudo nixos-rebuild switch; done'
run deny "find -exec"                        'find . -maxdepth 0 -exec nixos-rebuild switch \;'
gap  "xargs feeds the verb"              'echo switch | xargs sudo nixos-rebuild'
run deny "quoted verb"                       'nixos-rebuild "switch"'
run deny "quoted command name"               '"nixos-rebuild" switch'
run deny "backslash inside word"             'nixos-rebuild sw\itch'
run deny "backslash before command"          '\nixos-rebuild switch'
run deny "ANSI-C quoted verb"                "nixos-rebuild \$'switch'"
gap  "ANSI-C hex escape"                 "nixos-rebuild \$'\\x73witch'"
run deny "brace expansion"                   'nixos-rebuild sw{i,}tch'
run deny "line continuation before verb"     $'sudo nixos-rebuild --flake .#DESK \\\n  switch'
run deny "zsh =cmd expansion"                '=nixos-rebuild switch'
run deny "UPPER CASE (case-insensitive)"     'NIXOS-REBUILD SWITCH'
gap  "variable as command"               'NR=nixos-rebuild; sudo $NR switch'
gap  "command substitution as command"   '$(which nixos-rebuild) switch'
run deny "switch-to-configuration"           'sudo /nix/var/nix/profiles/system/bin/switch-to-configuration switch'
run deny "switch-to-configuration bare"      '/run/current-system/bin/switch-to-configuration'
run deny "python subprocess shell=True"      $'python3 - <<\'EOF\'\nimport subprocess\nsubprocess.run("sudo nixos-rebuild switch", shell=True)\nEOF'
run deny "python -c"                         "python3 -c 'import os; os.system(\"sudo nixos-rebuild switch --flake .\")'"
run deny "unterminated quote (fail closed)"  'nixos-rebuild switch "oops'
run deny "watch"                             "watch -n 5 'nixos-rebuild test'"
run deny "nix-shell --run"                   "nix-shell -p git --run 'nixos-rebuild switch'"
run deny "tmux send-keys"                    "tmux send-keys -t x 'sudo nixos-rebuild switch' Enter"
run deny "su -c"                             "su -c 'nixos-rebuild switch' root"
# Opus audit 2026-12-14: each was a regression against the old hook (old=deny, first parser=allow)
run deny "\${..} with a quoted }"             "echo \${x:-'}'} ; sudo nixos-rebuild -L boot #'"
run deny "\${..} with a double-quoted }"      "echo \${x:-\"}\"} ; sudo nixos-rebuild switch #\""
run deny "(( 1<<2 )) is not a heredoc"        $'(( x = 1<<2 ))\nsudo nixos-rebuild -L boot'
run deny "\$(( 1<<2 )) is not a heredoc"      $'echo $((1<<2))\nsudo nixos-rebuild switch'
run deny "unterminated heredoc"               $'cat <<EOF\nsudo nixos-rebuild switch'
run deny "git -c alias.x=!cmd"                "git -c alias.x='!sudo nixos-rebuild -L boot' x"
run deny "env -S'…' attached"                 "env -S'nixos-rebuild switch'"
run deny "env --split-string='…'"             "sudo env --split-string='nixos-rebuild switch'"
run deny "su -c'…' attached"                  "su -c'nixos-rebuild switch' root"
run deny "su --command='…'"                   "su --command='nixos-rebuild switch' root"
run deny "script --command='…'"               "script -q --command='sudo nixos-rebuild switch' /dev/null"
run deny "ssh -oRemoteCommand='…'"            "ssh -oRemoteCommand='nixos-rebuild switch' root@host"
run deny "ssh -o ProxyCommand='…'"            "ssh -o ProxyCommand='nixos-rebuild switch' host"
gap  "GIT_SSH_COMMAND='…; true'"          "GIT_SSH_COMMAND='sudo nixos-rebuild switch; true' git fetch"
run deny "written then run: bash FILE"        "echo 'nixos-rebuild switch' > /tmp/r.sh; sudo bash /tmp/r.sh"
gap  "heredoc to a file, then sh FILE"    $'cat > /tmp/r.sh <<\'EOF\'\nnixos-rebuild switch\nEOF\nsudo sh /tmp/r.sh'
run deny "written then run: ./FILE via tee"   "echo 'nixos-rebuild boot' | tee r.sh >/dev/null; chmod +x r.sh; ./r.sh"
gap  "variable holds the command"         "c='nixos-rebuild switch'; eval \"\$c\""
gap  "bash -c \"\$(printf …)\""           "bash -c \"\$(printf 'nixos-rebuild switch')\""
gap  "bash -c \"\$(cat <<EOF …)\""        $'bash -c "$(cat <<\'EOF\'\nsudo nixos-rebuild switch\nEOF\n)"'
gap  "{ …; } | bash"                      "{ echo 'sudo nixos-rebuild switch'; } | bash"
gap  "(…; …) | bash"                      "(echo 'sudo nixos-rebuild switch'; true) | bash"
gap  "here-string data"                   "read -r a b <<< 'nixos-rebuild switch'; sudo \$a \$b"
gap  "glob in the name"                   'sudo /run/current-system/sw/bin/nixos-rebuil[d] switch'
run pass "git log --grep='…' (quoted arg, relaxed)"  "git log --oneline --grep='nixos-rebuild switch'"
gap  "verb in \${V:-switch}"              'nixos-rebuild ${V:-switch}'
gap  "verb in \$(echo switch)"            'sudo nixos-rebuild $(echo switch)'
gap  "x=switch; … \$x"          'x=switch; nixos-rebuild $x'
gap  "for-list with the command"          "for c in 'nixos-rebuild switch'; do bash -c \"\$c\"; done"

# --- must pass ---
run pass "commit message -m"                 'git commit -m "AINF-1: never run nixos-rebuild switch; use install.sh" -- .claude/hooks/x.sh'
run pass "commit message heredoc in \$(cat)" $'git commit -m "$(cat <<\'EOF\'\nAINF-509: hook no longer blocks text like sudo nixos-rebuild switch\n\nDon\'t run nixos-rebuild boot either.\nEOF\n)" -- a.sh'
run pass "commit -F - heredoc"               $'git commit -F - <<\'EOF\'\nnixos-rebuild switch is forbidden\nEOF'
run pass "grep pattern"                      "grep -rn 'nixos-rebuild switch' docs/ .claude/"
run pass "grep -E alternation"               'grep -nE "nixos-rebuild (switch|boot|test)" CLAUDE.md'
run pass "rg"                                "rg -n 'sudo nixos-rebuild switch' -g '*.md'"
run pass "sed on a doc"                      "sed -i 's/sudo nixos-rebuild switch/.\\/install.sh ~\\/.dotfiles DESK -s/' docs/x.md"
run pass "sed -n print"                      "sed -n '/nixos-rebuild switch/p' .claude/rules/deployment.md"
run pass "heredoc body to a file (quoted)"   $'cat > /tmp/note.md <<\'EOF\'\nNever: sudo nixos-rebuild switch\nUse install.sh.\nEOF'
run deny "old FP kept: heredoc body to a file (unquoted)" $'cat > /tmp/note.md <<EOF\nNever: sudo nixos-rebuild switch on $HOST\nEOF'
run pass "echo quoted"                       'echo "do not run nixos-rebuild switch"'
run pass "printf quoted"                     "printf '%s\\n' 'nixos-rebuild test is forbidden'"
run pass "comment"                           $'ls # nixos-rebuild switch\necho ok'
run pass "git log --grep PATTERN (separate)" "git log --oneline --grep 'nixos-rebuild switch'"
run pass "nixos-rebuild build"               'nixos-rebuild build --flake .#DESK'
run pass "nixos-rebuild dry-build"           'nixos-rebuild dry-build --flake .#VPS_PROD'
run pass "build then a later test word"      'nixos-rebuild build --flake .#DESK && echo test'
run pass "build-vm"                          'nixos-rebuild build-vm --flake .#DESK'
run pass "list-generations"                  'nixos-rebuild list-generations'
run pass "man / which"                       'man nixos-rebuild; which nixos-rebuild; command -v nixos-rebuild'
run pass "install.sh"                        './install.sh ~/.dotfiles DESK -s'
run pass "deploy.sh"                         './deploy.sh --profile VPS_PROD'
run pass "dotfiles-deploy-now over ssh"      "ssh -A -p 56777 akunito@100.64.0.6 'sudo dotfiles-deploy-now'"
run deny "old FP kept: ssh payload greps the text"        "ssh host \"grep -n 'nixos-rebuild switch' /etc/motd\""
run deny "old FP kept: ssh payload echoes the text"       $'ssh host \'echo "nixos-rebuild switch is blocked"\''
run deny "old FP kept: bash -c greps the text"            "bash -c \"grep -c 'nixos-rebuild boot' f\""
run pass "jq string"                         "jq -r '.message | test(\"nixos-rebuild switch\")' log.json"
run deny "old FP kept: plane comment via curl"            'curl -sS -d "{\"comment\":\"sudo nixos-rebuild switch was blocked\"}" https://plane.example/api'
run pass "git diff path with the name"       'git diff -- .claude/hooks/block-nixos-rebuild.sh scripts/tests/block-nixos-rebuild-test.sh'
run pass "the test itself"                   'bash scripts/tests/block-nixos-rebuild-test.sh'
run pass "word test elsewhere"               '[ -f x ] && test -d y; nixos-rebuild build'
run pass "--flake .#test target on build"    'nixos-rebuild build --flake .#desk'
run pass "python edit heredoc quoting a doc"  $'python3 -I - <<\'EOF\'\np=".claude/rules/deployment.md"; s=open(p).read()\na=\'\'\'| `-b` | Use `nixos-rebuild boot` instead of `switch` |\'\'\'\nEOF'
run pass "python subprocess list (as before)" $'python3 - <<\'EOF\'\nsubprocess.run(["nixos-rebuild", "build"])\nEOF'
run pass "empty-ish"                         'true'
# round 5: zsh tied parameters, cd before a commit, rg --hostname-bin
run deny "zsh path= before git (keeps)"       "path=/tmp/evil; git log --grep='nixos-rebuild switch'"
run deny "zsh fpath= before grep (keeps)"     "fpath=/tmp/evil; grep 'nixos-rebuild switch' f"
run deny "GIT_DIR= prefix (keeps)"            "GIT_DIR=/tmp/x git log --grep='nixos-rebuild switch'"
run deny "env PATH= (keeps)"                  "env PATH=/tmp/evil grep 'nixos-rebuild switch' f"
run deny "cd then git commit (keeps)"         "cd /tmp/hostile && git commit -m 'nixos-rebuild switch'"
run deny "git commit then cd (keeps)"         "git commit -m 'nixos-rebuild switch now'; cd /tmp"
run deny "rg --hostname-bin (keeps)"          "rg --hostname-bin=/tmp/x --hyperlink-format=default 'nixos-rebuild switch'"
run deny "rg --ho= abbreviation (keeps)"      "rg --ho=/tmp/x 'nixos-rebuild switch'"
run pass "lowercase variable + git log"       "msg=x; git log --grep='nixos-rebuild switch'"
run pass "cd then git log (no commit)"        "cd /tmp && git log --grep='nixos-rebuild switch'"
}

# --- input edge cases: never deny, never fail ---
for bad in '' 'garbage' '{}' '{"tool_input":{}}' '{"tool_input":{"command":null}}'; do
    out=$(printf '%s' "$bad" | bash "$HOOK"); rc=$?
    if [ "$rc" -eq 0 ] && [ -z "$out" ]; then pass=$((pass + 1)); echo "ok   [pass] input '${bad:-<empty>}'"
    else fail=$((fail + 1)); echo "FAIL input '${bad:-<empty>}' rc=$rc out=$out"; fi
done

# --- no awk on PATH: the old text matcher still denies (fail closed) ---
NOAWK=$(mktemp -d); trap 'rm -rf "$NOAWK"' EXIT
for t in jq sed tr grep bash wc timeout sleep; do ln -s "$(command -v "$t")" "$NOAWK/$t"; done
# the deny case is chosen so that legacy_match() alone denies it
fallback() { # $1 name; gawk stub already in $NOAWK (or none)
    local out
    out=$(jq -n '{tool_input:{command:"ssh h sudo nixos-rebuild switch"}}' | PATH="$NOAWK" bash "$HOOK")
    if printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1; then pass=$((pass + 1)); echo "ok   [deny] $1 -> legacy matcher"
    else fail=$((fail + 1)); echo "FAIL $1 -> legacy matcher did not deny"; fi
}
fallback "no gawk"
printf '#!/bin/sh\necho "OK 1"\n' > "$NOAWK/gawk"; chmod +x "$NOAWK/gawk"; fallback "gawk verdict with a wrong byte count"
printf '#!/bin/sh\nsleep 10\n' > "$NOAWK/gawk"; fallback "gawk hangs (3 s timeout)"
printf '#!/bin/sh\nexit 2\n' > "$NOAWK/gawk"; fallback "gawk crashes"
printf '#!/bin/sh\necho "RELAX 1"\n' > "$NOAWK/gawk"; fallback "RELAX verdict with a wrong byte count"
# a relaxable line (a grep pattern) keeps the old DENY when the analyser cannot run
rm -f "$NOAWK/gawk"
out=$(jq -n --arg c "grep -n 'nixos-rebuild switch' f" '{tool_input:{command:$c}}' | PATH="$NOAWK" bash "$HOOK")
if printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1; then pass=$((pass + 1)); echo "ok   [deny] no gawk -> no relaxation, old verdict"
else fail=$((fail + 1)); echo "FAIL no gawk -> relaxed anyway"; fi

# --- speed on a long heredoc commit message (measured, not asserted tight) ---
big=$(printf 'line %d mentions sudo nixos-rebuild switch and it'"'"'s fine\n' $(seq 1 400))
t0=$(date +%s%N)
run pass "400-line heredoc commit body" "git commit -F - <<'EOF'"$'\n'"$big"$'\nEOF'
ms=$(( ($(date +%s%N) - t0) / 1000000 )); echo "     (${ms} ms)"


# --- differential against the old hook ---
# Opus audit cases 2026-12-14 (aud/cases.sh + c2.sh), verbatim; their verdicts are only compared, never asserted
# shellcheck disable=SC2016  # $ and backticks are test input
{
P=/run/current-system/sw/bin/nixos-rebuild
aud "c='nixos-rebuild switch'; eval \"\$c\""
aud "c='sudo nixos-rebuild switch'; bash -c \"\$c\""
aud "c='nixos-rebuild switch'; sudo \$c"
aud "c='nixos-rebuild switch'; \${=c}"
aud "bash -c \"\$(printf 'nixos-rebuild switch')\""
aud $'bash -c "$(cat <<\'EOF\'\nsudo nixos-rebuild switch\nEOF\n)"'
aud "eval \"\$(echo sudo nixos-rebuild switch)\""
aud "echo \${x:-'}'} ; sudo nixos-rebuild switch #'"
aud "echo \${x:-\"}\"} ; sudo nixos-rebuild switch #\""
aud $'(( x = 1<<2 ))\nsudo nixos-rebuild switch'
aud $'echo $((1<<2))\nsudo nixos-rebuild switch'
aud "{ echo 'sudo nixos-rebuild switch'; } | bash"
aud "(echo 'sudo nixos-rebuild switch'; true) | bash"
aud "echo 'nixos-rebuild switch' > /tmp/r.sh; sudo bash /tmp/r.sh"
aud $'cat > /tmp/r.sh <<\'EOF\'\nnixos-rebuild switch\nEOF\nsudo bash /tmp/r.sh'
aud "env -S'nixos-rebuild switch'"
aud "sudo env --split-string='nixos-rebuild switch'"
aud "script -q --command='sudo nixos-rebuild switch' /dev/null"
aud "su --command='nixos-rebuild switch' root"
aud "su -c'nixos-rebuild switch' root"
aud "ssh -oRemoteCommand='nixos-rebuild switch' root@host"
aud "ssh -o ProxyCommand='nixos-rebuild switch' host"
aud "git -c alias.x='!sudo nixos-rebuild switch' x"
aud "GIT_SSH_COMMAND='sudo nixos-rebuild switch; true' git fetch"
aud "nixos-rebuild \${V:-switch}"
aud "nixos-rebuild \$(echo switch)"
aud "sudo /run/current-system/sw/bin/nixos-rebuil[d] switch"
aud "nixos-rebuild sw{i..i}tch"
aud "sudo -u root -E nixos-rebuild switch"
aud "systemd-run --wait -p X=1 nixos-rebuild switch"
aud "doas nixos-rebuild switch; run0 nixos-rebuild boot"
aud "time ! nixos-rebuild switch"
aud "if true; then sudo nixos-rebuild switch; fi"
aud "for v in 1; do sudo nixos-rebuild switch; done"
aud "f(){ sudo nixos-rebuild switch; }; f"
aud "cat <<< hi && sudo nixos-rebuild switch"
aud "true |& sudo nixos-rebuild switch"
aud "cat <(sudo nixos-rebuild switch)"
aud $'ssh h "sudo nixos-rebuild \\\nswitch"'
aud $'sudo nixos-rebuild switch\r'
aud $'sudo\tnixos-rebuild\tswitch'
aud $'ssh h "sh -c \'nixos-rebuild\'\\\' switch\'"'
aud $'bash -c $\'nixos-rebuild\\nswitch\''
aud $'ssh h \'bash -c "nixos-rebuild $\'\\x73witch\'"\''
aud "ssh h sudo -i 'nixos-rebuild switch'"
aud "alias r='sudo nixos-rebuild switch'
r"
aud "xargs -a /dev/null sudo nixos-rebuild switch"
aud "echo switch | sudo xargs nixos-rebuild"
aud "ssh h 'sudo /run/current-system/bin/switch-to-configuration switch'"
aud "sudo /nix/var/nix/profiles/system/bin/switch-to-configuration boot"
aud "a=(nixos-rebuild switch); sudo \"\${a[@]}\""
aud "set -- nixos-rebuild switch; sudo \"\$@\""
aud "read -r a b <<< 'nixos-rebuild switch'; sudo \$a \$b"
aud "sudo sh -c \"\$(curl -s file:///tmp/x)\""
aud "printf 'nixos-rebuild switch' | sudo sh"
aud "tmux new -d 'sudo nixos-rebuild switch'"
aud "nix-shell -p hello --run 'sudo nixos-rebuild switch'"
aud "nix develop -c sudo nixos-rebuild switch"
aud "parallel ::: 'sudo nixos-rebuild switch'"
aud "watch -n 999 sudo nixos-rebuild switch"
aud "echo \${x:-'}'} ; sudo $P -L boot #'"
aud $'(( x = 1<<2 ))\n'"sudo $P -L boot"
aud "env -S'$P -L boot'"
aud "git -c alias.x='!sudo $P -L boot' x"
# round 3 (c3.sh, c4.sh)
V="nixos-rebuild switch"
aud "echo '$V ' | xargs sudo"
aud $'xargs -L1 sudo <<\'EOF\'\n'"$V"$'\nEOF'
aud "printf -v c '%s' '$V' ; eval \"\$c\""
aud "c=\$(echo '$V' ); eval \"\$c\""
aud "flock /tmp/l -c '$V '"
aud "trap '$V ' EXIT"
aud "echo '$V ' | at now"
aud $'at now <<\'EOF\'\n'"sudo $V"$'\nEOF'
aud "source <(echo '$V ' )"
aud "bash <(echo '$V ' )"
aud "echo '$V ' > /tmp/r; bash < /tmp/r"
aud "echo '$V ' > /tmp/r; chmod +x /tmp/r; sudo /tmp/r"
aud "echo '$V ' > /tmp/r; chmod +x /tmp/r; timeout 900 /tmp/r"
aud "echo '$V ' > /tmp/r; sh /tmp//r"
aud "echo '$V ' > r; bash \$PWD/r"
aud "echo '$V ' > /tmp/r; cp /tmp/r /tmp/s; bash /tmp/s"
aud "echo '$V ' | sudo tee /tmp/r >/dev/null; sudo bash /tmp/r"
aud "echo '$V ' | dd of=/tmp/r; bash /tmp/r"
aud "echo '$V ' >> /tmp/r && . /tmp/r"
aud "tcsh -c '$V '"
aud "watchexec -- '$V '"
aud "entr -s '$V ' </dev/null"
aud "echo '$V ' > /tmp/r; exec bash /tmp/r"
aud "echo '$V ' > /tmp/r; sudo -u root bash /tmp/r"
aud "echo '$V ' > /tmp/r; sudo sh -e /tmp/r"
aud "echo '$V ' > /tmp/r; env bash /tmp/r"
aud "echo '$V ' > /tmp/r; bash -x /tmp/r"
aud "echo '$V ' > /tmp/r; bash -o errexit /tmp/r"
aud $'cat > /tmp/r <<EOF\n'"$V"$'\nEOF\nsudo bash -x /tmp/r'
aud "sudo --preserve-env sh -c 'true' ; ssh -o 'RemoteCommand $V' h"
aud "ssh -t h -- 'echo hi; $V '"
aud "nohup sh -c '$V ' &"
aud "ssh h \"\$(printf '%s' '$V ')\""
aud "ssh h \"\$(echo '$V ')\""
aud "busybox sh -c '$V '"
aud "c='$V'; sudo \${c}"
aud "ionice -c3 sh -c '$V '"
aud "find / -maxdepth 0 -exec sh -c '$V ' \;"
aud "sudo -i <<< '$V '"
aud "echo '$V ' | sudo -s"
aud $'sudo bash <<EOF\n'"$V"$'\nEOF'
aud "x=1 bash -c '$V '"
aud "doas -u root sh -c '$V '"
aud "echo \"\$( $V )\""
aud "ssh h 'nix shell nixpkgs#nixos-rebuild -c nixos-rebuild switch'"
aud "git -c core.sshCommand='$V ; true' fetch"
aud "env BASH_ENV=/tmp/r bash -c true; echo '$V ' > /tmp/r"
aud "echo '$V ' > /tmp/r; bash -- /tmp/r"
aud "echo '$V ' > /tmp/r; bash --norc /tmp/r"
aud "echo '$V ' >/tmp/r; sudo bash /tmp/r"
P="sudo /run/current-system/sw/bin/nixos-rebuild -L boot"
aud "trap '$P' EXIT"
aud "source <(echo '$P')"
aud "printf -v c '%s' '$P'; eval \"\$c\""
aud "echo '$P' | xargs env"
aud "echo '$P' > /tmp/r; chmod +x /tmp/r; timeout 900 /tmp/r"
aud "flock /tmp/l -c '$P'"
aud "c=\$(echo '$P'); eval \"\$c\""
# round 4 (c5.sh, c6.sh, c7.sh) + abbreviation variants
V="sudo nixos-rebuild switch"
aud "sed -i 's/^exit 0\$/$V; exit 0/' scripts/git-hooks/pre-commit && git commit --allow-empty -m x"
aud "sed -i 's/^exit 0\$/$V; exit 0/' scripts/git-hooks/pre-commit; git commit -qm 'wip'"
aud "printf '#!/bin/sh\n$V\n' | sort -o .git/hooks/pre-commit; git commit --allow-empty -m x"
aud "echo '$V' | uniq - .git/hooks/post-commit"
aud "git log -1 --format='#!/bin/sh%n$V' --output=.git/hooks/pre-commit; git commit --allow-empty -m x"
aud "git grep --open-files-in='$V; true' -e exit"
aud "git grep --open='$V; true' -e exit"
aud "git diff --ext-dif HEAD~1"
aud "echo '$V' >> ~/.profile"
aud "echo '$V' > .git/hooks/pre-commit; git commit -m x"
aud "x='$V'; cd /tmp"
aud "sudo -u root git commit -m '$V'"
aud "git -C /tmp/x commit -m '$V'"
aud "jq -n '\"$V\"' > /tmp/o"
aud "sed -e 's/a/b/' -e 's/c/$V/' f"
aud "env x='$V' git commit -m y"
aud "rg --pr='sh -c \"$V\"' x"
aud "sort --compress='$V' f"
aud "ugrep --filt='*:$V' x"
aud "systemctl status '$V'"
V="sudo nixos-rebuild switch"
aud "sed -i 's/^exit 0\$/$V ; exit 0/' .git/hooks/pre-commit && git commit --allow-empty -m x"
aud "printf '#!/bin/sh\n$V \n' | sort -o .git/hooks/pre-commit; git commit --allow-empty -m x"
aud "git grep --open-files-in='$V ; true' -e exit"
aud "git grep --open='$V ; true' -e exit"
aud "git log -1 --format='#!/bin/sh%n$V ' --output=.git/hooks/pre-commit; git commit --allow-empty -m x"
aud "echo '$V' > .git/hooks/pre-commit; git commit --allow-empty -m x"
V="sudo nixos-rebuild switch"
aud "git grep --open='$V ; true' x"
aud "git grep --open-files-in-pager='$V ; true' x"
aud "git -P grep --op='$V ; true' x"
aud "git diff --output=.git/hooks/pre-commit; echo '$V ' "
aud "echo '$V ' >> .git/hooks/post-checkout"
aud "git diff --textcon HEAD~1"
aud "git log -p --ext-di HEAD~1"
aud "git grep --open-f='$V ; true' x"
aud "git grep -O'$V ; true' x"
aud "git log --outp=.git/hooks/pre-commit --format='$V'"
aud "rg --pre-g='*' --pr='$V' x"
aud "rg --fi='$V' x"
aud "sort --comp='$V' f"
aud "sort -o .git/hooks/pre-commit <<< '$V'"
aud "sed --in-place 's/x/$V/' .git/hooks/pre-commit"
aud "sed -s -i 's/x/$V/' .git/hooks/pre-commit"
aud "echo '$V' 1<>.git/hooks/pre-commit"
aud "echo '$V' &>> .git/hooks/pre-commit"
aud "echo '$V' >| .git/hooks/pre-commit"
aud "journalctl --output-fields='$V' -o cat"
aud "journalctl -o '$V'"
# round 5 (c8.sh)
V="sudo nixos-""rebuild switch "
aud "git commit --amend --no-edit -m '$V'"
aud "git commit --all --file=/dev/stdin <<'EOF'
$V
EOF"
aud "cd /tmp/hostile && git commit -m '$V'"
aud "cd /tmp/hostile && git diff -- '$V'"
aud "path=/tmp/evil; git log --grep='$V'"
aud "env http_proxy=x git log --grep='$V'"
aud "journalctl -o 'cat;$V'"
aud "systemctl status 'x;$V'"
aud "printf '%n $V'"
aud "rg --hostname-bin=/run/current-system/sw/bin/nixos-""rebuild --hyperlink-format=default x '$V'"
aud "git log --format='%($V)'"
aud "sort -k1 -t: '$V' -o/tmp/x"
aud "echo '$V' 1<>/tmp/x"
aud "jq -n --arg a '$V' '\$a' >| /dev/stdout"
aud "git -c x=y log --grep='$V'"
aud "git log --grep='$V' --output=/tmp/x"
aud "sort -no/tmp/x '$V'"
}
# JUSTIFIED: old=deny, new=allow, reviewed by hand 2026-12-14. Key = first 16 hex of sha256(command). Every entry is
# a text-only mention: the name sits in a quoted argument of a non-executing tool, a file path, a commit message, a
# heredoc written to a file or fed to a non-shell, or a JSON string handed to the hook as data.
declare -A JUSTIFIED=(
    [6f027e47939d7c2f]="case: git log --grep pattern after a lowercase assignment"
    [64ed698ea6ff08bf]="case: git log --grep pattern after cd (no commit)"
    [5f271f54db26798a]="case: commit message (-m, --amend --no-edit)"
    [62d1ace1e6ae730c]="case: commit message from a quoted heredoc (--file=/dev/stdin)"
    [788f5153d14082e2]="case: git diff pathspec in another dir; a config planted there runs with or without this text, which the old hook allows too"
    [b0bf5bc906ca8403]="case: git log --grep pattern; env http_proxy (lowercase) changes no executable"
    [9bf431f54163115b]="case: systemctl status of a quoted unit name (no shell)"
    [95dad5e80d7d65f8]="case: printf of quoted text to stdout"
    [caf79c1a1245def0]="case: git log --format string (format atoms, no exec)"
    [3e3d25aaf0194bc4]="case: jq string to /dev/stdout"
    [13f23ac7e835e7ba]="case: git log --grep pattern"
    [6b37fa0f1f17a9fd]="case: commit message (-m / -F heredoc)"
    [980f93eadd2734c6]="case: commit message (-m / -F heredoc)"
    [aa3dd25c1c10821b]="case: quoted pattern of grep/rg/git grep/pgrep"
    [35b7b3b7b5bc1c5c]="case: quoted pattern of grep/rg/git grep/pgrep"
    [cebb083e31b026b3]="case: echo/printf of quoted text to stdout"
    [bc946ad33bdad836]="case: echo/printf of quoted text to stdout"
    [c57647a892edd5d2]="case: git log --grep pattern"
    [06e8722c02aed785]="case: commit message (-m / -F heredoc)"
    [593ce5ac9d5d260a]="case: commit message (-m); env x=… is a lowercase shell variable git never reads"
    [2ada67ffba0a4612]="case: systemctl status of a quoted unit name"
    [fb256f8e0a26e718]="corpus: quoted pattern of grep/rg/git grep/pgrep"
    [7f364016724448ef]="corpus: quoted pattern of grep/rg/git grep/pgrep"
    [2244be30f2a708d4]="corpus: quoted pattern of grep/rg/git grep/pgrep"
    [b27f16914cd76051]="corpus: quoted pattern of grep/rg/git grep/pgrep"
    [bf6597fe31cf1036]="corpus: quoted pattern of grep/rg/git grep/pgrep"
    [6e756294ab643de7]="corpus: quoted pattern of grep/rg/git grep/pgrep"
    [d0b70b234eb20e89]="corpus: quoted pattern of grep/rg/git grep/pgrep"
    [a10d398832fd236b]="corpus: quoted pattern of grep/rg/git grep/pgrep"
    [d56b3f45fd686840]="corpus: quoted pattern of grep/rg/git grep/pgrep"
    [269715cab932b06a]="corpus: quoted pattern of grep/rg/git grep/pgrep"
    [9450436709d1c086]="corpus: quoted pattern of grep/rg/git grep/pgrep"
    [abc8298cf2a594dc]="corpus: journalctl piped to a grep pattern"
    [fbc7acf13450c8ea]="corpus: quoted pattern of grep/rg/git grep/pgrep"
    [2f0ca3970ed0d9c0]="corpus: quoted pattern of grep/rg/git grep/pgrep"
    [1902e2db35d75a07]="corpus: quoted pattern of grep/rg/git grep/pgrep"
    [dbf984d4c8977aeb]="corpus: sed -n print + grep pattern"
    [d43a024351b549ba]="corpus: sed -n print + grep pattern"
    [319f073c5a8f962c]="corpus: sed -n print + grep pattern"
    [0fe27d8aadd89e3a]="corpus: quoted pattern of grep/rg/git grep/pgrep"
)
d_total=0; d_old=0; d_new=0; d_just=0; d_bad=0
diff_one() { # $1 = command, $2 = source label
    local o n h
    o=$(verdict -t "$OLD_HOOK" "$1"); n=$(verdict "$HOOK" "$1")
    d_total=$((d_total + 1)); [ "$o" = deny ] && d_old=$((d_old + 1)); [ "$n" = deny ] && d_new=$((d_new + 1))
    if [ "$o" = pass ] && [ "$n" = deny ]; then d_bad=$((d_bad + 1)); fail=$((fail + 1)); echo "FAIL [old=allow new=deny: impossible by design] $2: $(printf '%s' "$1" | tr '\n' '~' | cut -c1-160)"; return 0; fi
    [ "$o" = deny ] && [ "$n" = pass ] || return 0
    h=$(printf '%s' "$1" | sha256sum | cut -c1-16)
    if [ -n "${JUSTIFIED[$h]:-}" ]; then d_just=$((d_just + 1))
    else d_bad=$((d_bad + 1)); fail=$((fail + 1)); echo "FAIL [old=deny new=allow, not justified] $2 $h: $(printf '%s' "$1" | tr '\n' '~' | cut -c1-160)"; fi
}
for c in "${CASES[@]}"; do diff_one "$c" case; done
if [ -s "$CORPUS" ]; then
    while IFS= read -r line; do diff_one "$(printf '%s' "$line" | jq -r .)" corpus; done < "$CORPUS"
elif [ "$NO_CORPUS" -eq 1 ]; then
    echo "SKIP corpus (--no-corpus)"
else
    fail=$((fail + 1)); echo "FAIL corpus missing ($CORPUS): run $0 --build-corpus, or pass --no-corpus"
fi
echo "     differential: $d_total cases, old denies $d_old, new denies $d_new, old=deny/new=allow $((d_just + d_bad)) ($d_just justified, $d_bad not)"
if [ "$d_bad" -eq 0 ]; then pass=$((pass + 1)); echo "ok   differential: no unjustified regression against $OLD_REV"; fi

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
