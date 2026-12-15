#!/usr/bin/env bash
# Runs .claude/hooks/agent-model-guard.sh (PreToolUse, Agent|Task) against synthetic tool_input objects: calls that
# must be denied (no model, anything outside the opus/sonnet/fable allow-list, homoglyphs, an extra Model key, fable
# without a FABLE-REQUESTED line in the prompt) and calls that must pass.
# Usage: scripts/tests/agent-model-guard-test.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
HOOK=${HOOK:-"$ROOT/.claude/hooks/agent-model-guard.sh"}

pass=0; fail=0
# expect: deny | pass. $3 = tool_input JSON; $4 = tool_name (default Agent)
run() {
    local expect=$1 name=$2 input=$3 tool=${4:-Agent} out got
    out=$(jq -n --arg t "$tool" --argjson i "$input" '{session_id:"t",hook_event_name:"PreToolUse",tool_name:$t,tool_input:$i}' | bash "$HOOK")
    if printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1; then got=deny; else got=pass; fi
    if [ "$got" = "$expect" ]; then pass=$((pass + 1)); echo "ok   [$expect] $name"
    else fail=$((fail + 1)); echo "FAIL [want $expect got $got] $name"; printf '%s\n' "$out" | cut -c1-200 | sed 's/^/     /'; fi
}

# --- must deny ---
run deny "no model"                       '{"description":"audit","prompt":"review x","subagent_type":"general-purpose"}'
run deny "no model, no subagent_type"     '{"description":"audit","prompt":"review x"}'
run deny "no model, web-fetch (policy)"   '{"description":"a","prompt":"p","subagent_type":"web-fetch"}'
run deny "no tool_input"                  '{}'
run deny "empty model"                    '{"description":"a","prompt":"p","model":""}'
run deny "blank model"                    '{"description":"a","prompt":"p","model":"   "}'
run deny "tab model"                      '{"description":"a","prompt":"p","model":"\t"}'
run deny "null model"                     '{"description":"a","prompt":"p","model":null}'
run deny "non-string model"               '{"description":"a","prompt":"p","model":3}'
run deny "array model"                    '{"description":"a","prompt":"p","model":["opus"]}'
run deny "haiku"                          '{"description":"a","prompt":"p","model":"haiku"}'
run deny "HAIKU"                          '{"description":"a","prompt":"p","model":"HAIKU"}'
run deny "full haiku id"                  '{"description":"a","prompt":"p","model":"claude-haiku-4-5"}'
run deny "haiku with a space"             '{"description":"a","prompt":"p","model":"hai ku"}'
run deny "x<tab>haiku"                    '{"description":"a","prompt":"p","model":"x\thaiku"}'
run deny "homoglyph: Cyrillic a in haiku" '{"description":"a","prompt":"p","model":"hаiku"}'
run deny "homoglyph: Cyrillic o in opus"  '{"description":"a","prompt":"p","model":"оpus"}'
run deny "homoglyph: Greek omicron opus"  '{"description":"a","prompt":"p","model":"οpus"}'
run deny "fullwidth opus"                 '{"description":"a","prompt":"p","model":"ｏpus"}'
run deny "zero-width space in opus"       '{"description":"a","prompt":"p","model":"op​us"}'
run deny "garbage"                        '{"description":"a","prompt":"p","model":"garbage"}'
run deny "dash"                           '{"description":"a","prompt":"p","model":"-"}'
run deny "opus-ish suffix"                '{"description":"a","prompt":"p","model":"opus-haiku"}'
run deny "claude- id of another family"   '{"description":"a","prompt":"p","model":"claude-mythos-1"}'
run deny "claude-opus with a bad char"    '{"description":"a","prompt":"p","model":"claude-opus-5_5"}'
run deny "extra Model field (haiku)"      '{"description":"a","prompt":"p","model":"sonnet","Model":"haiku"}'
run deny "extra MODEL field (opus)"       '{"description":"a","prompt":"p","model":"sonnet","MODEL":"opus"}'
run deny "only Model, no model"           '{"description":"a","prompt":"p","Model":"opus"}'
run deny "haiku even with marker"         '{"description":"a","prompt":"FABLE-REQUESTED","model":"haiku"}'
run deny "Fork is not fork"               '{"description":"a","prompt":"p","subagent_type":"Fork","model":"haiku"}'
run deny "tab-fork is not fork"           '{"description":"a","prompt":"p","subagent_type":"\tfork"}'
run deny "fable without marker"           '{"description":"a","prompt":"p","model":"fable"}'
run deny "fable, marker inside a sentence" '{"description":"a","prompt":"do not use FABLE-REQUESTED here","model":"fable"}'
run deny "fable, marker lowercase line"   '{"description":"a","prompt":"x\nfable-requested\ny","model":"fable"}'
run deny "fable, marker only in description" '{"description":"FABLE-REQUESTED","prompt":"p","model":"fable"}'
run deny "fable, marker in another field" '{"description":"a","prompt":"p","model":"fable","name":"FABLE-REQUESTED"}'
run deny "claude-fable id without marker" '{"description":"a","prompt":"p","model":"claude-fable-1"}'
run deny "Task tool, no model"            '{"description":"a","prompt":"p","subagent_type":"Explore"}' Task
run deny "Task tool, haiku"               '{"description":"a","prompt":"p","model":"haiku"}' Task

# --- must pass ---
run pass "opus"                           '{"description":"a","prompt":"p","model":"opus"}'
run pass "sonnet"                         '{"description":"a","prompt":"p","model":"sonnet","subagent_type":"Explore"}'
run pass "Opus with blanks, mixed case"   '{"description":"a","prompt":"p","model":" Opus "}'
run pass "full opus id"                   '{"description":"a","prompt":"p","model":"claude-opus-5-5"}'
run pass "full sonnet id"                 '{"description":"a","prompt":"p","model":"claude-sonnet-4-5-20250929"}'
run pass "fable + marker line"            '{"description":"a","prompt":"Diego asked for Fable.\nFABLE-REQUESTED\nDo x","model":"fable"}'
run pass "fable + indented marker line"   '{"description":"a","prompt":"  FABLE-REQUESTED  \nDo x","model":"fable"}'
run pass "claude-fable id + marker line"  '{"description":"a","prompt":"FABLE-REQUESTED","model":"claude-fable-1"}'
run pass "fork without model"             '{"description":"a","prompt":"p","subagent_type":"fork"}'
run pass "fork with haiku (model ignored)" '{"description":"a","prompt":"p","subagent_type":"fork","model":"haiku"}'
run pass "Task tool, sonnet"              '{"description":"a","prompt":"p","model":"sonnet"}' Task
run pass "other tool is ignored"          '{"command":"ls"}' Bash
run pass "prompt mentions haiku"          '{"description":"a","prompt":"write a haiku","model":"sonnet"}'

# --- input edge cases: never deny, never fail ---
for bad in '' 'garbage' '{}' '[]' '{"tool_name":"Read"}'; do
    out=$(printf '%s' "$bad" | bash "$HOOK"); rc=$?
    if [ "$rc" -eq 0 ] && [ -z "$out" ]; then pass=$((pass + 1)); echo "ok   [pass] input '${bad:-<empty>}'"
    else fail=$((fail + 1)); echo "FAIL input '${bad:-<empty>}' rc=$rc out=$out"; fi
done

# --- the deny reason names the fix ---
out=$(jq -n '{tool_name:"Agent",tool_input:{prompt:"p"}}' | bash "$HOOK" | jq -r '.hookSpecificOutput.permissionDecisionReason')
case "$out" in *"pass model explicitly"*) pass=$((pass + 1)); echo "ok   reason says 'pass model explicitly'" ;;
    *) fail=$((fail + 1)); echo "FAIL reason: $out" ;; esac

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
