#!/bin/bash
# agent-model-guard.sh — PreToolUse hook (matcher "Agent|Task"; Task = the tool's pre-rename name; 2.1.337 transcripts
# show only "Agent"). Enforces the model policy (memory feedback_model_routing_decisions.md /
# feedback_no_haiku_use_sonnet.md): every subagent names its model; never Haiku; Fable only when Diego asked for it.
#   - subagent_type exactly "fork": allowed with or without model (forks run on the parent's model, model is ignored)
#   - otherwise tool_input.model, trimmed + lowercased, must match ^(opus|sonnet|fable)$ or
#     ^claude-(opus|sonnet|fable)-[0-9a-z-]+$ (allow-list: haiku, homoglyphs, garbage, non-strings, missing -> deny).
#     Missing is denied for EVERY subagent type (web-fetch, Explore, claude-code-guide too): policy, not an oversight.
#     Agents launched by the harness or a skill (e.g. /code-review) get the deny reason and retry with a model.
#   - a second key that is "model" in another case (Model, MODEL) -> deny (ambiguous, fail closed)
#   - fable: allowed only when the prompt has a line that is exactly FABLE-REQUESTED (surrounding blanks ignored);
#     write that line in the brief only when Diego asked for Fable in this session
# Bad JSON / another tool: exit 0, no output (same as the other hooks). Test: scripts/tests/agent-model-guard-test.sh

INPUT=$(cat)
TOOL_NAME=$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)
case "$TOOL_NAME" in Agent|Task) ;; *) exit 0 ;; esac

deny() {
  jq -n --arg reason "$1" '{
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "deny",
      permissionDecisionReason: $reason
    }
  }'
  exit 0
}

# One jq call -> one decision word: fork | ok | missing | ambiguous | fable-nomark | bad
DECISION=$(printf '%s' "$INPUT" | jq -r '
  (.tool_input // {}) as $t
  | if ($t | type) != "object" then "missing"
    elif $t.subagent_type == "fork" then "fork"
    elif ([$t | keys[] | select(ascii_downcase == "model" and . != "model")] | length) > 0 then "ambiguous"
    elif ($t.model | type) != "string" then "missing"
    else ($t.model | gsub("^\\s+|\\s+$"; "") | ascii_downcase) as $m
      | if $m == "" then "missing"
        elif ($m | test("^(opus|sonnet|fable)$|^claude-(opus|sonnet|fable)-[0-9a-z-]+$")) | not then "bad"
        elif ($m | test("fable")) and
             ((($t.prompt // "") | if type == "string" then split("\n") | map(gsub("^\\s+|\\s+$"; "")) | index("FABLE-REQUESTED") != null else false end) | not)
          then "fable-nomark"
        else "ok" end
    end' 2>/dev/null)

case "$DECISION" in
  fork|ok) exit 0 ;;
  missing)
    deny "BLOCKED: pass model explicitly: opus or sonnet (no haiku). Policy: Sonnet floor, Opus for delegable work; Fable only when Diego asked (then a line FABLE-REQUESTED in the prompt). A fork (subagent_type \"fork\") needs no model." ;;
  ambiguous)
    deny "BLOCKED: tool_input has a model key in another case (e.g. Model); pass only \"model\": opus or sonnet." ;;
  fable-nomark)
    deny "BLOCKED: model fable only when Diego asked for Fable. If he did, add a line that is exactly FABLE-REQUESTED to the prompt; otherwise use opus or sonnet." ;;
  bad)
    deny "BLOCKED: model must be opus, sonnet or fable (or a claude-opus-*/claude-sonnet-*/claude-fable-* id). Haiku is not used (blind A/B 2026-12-14, n=3: 2 of 3 Haiku results needed a redo vs 1 of 3 Sonnet)." ;;
  *)
    # jq failed on JSON that still named the Agent tool: fail closed
    deny "BLOCKED: agent-model-guard could not read tool_input; pass model explicitly: opus or sonnet." ;;
esac
