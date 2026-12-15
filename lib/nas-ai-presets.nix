# NAS 3090 presets (system/app/ai-presets.nix schema): the ONE list read by NAS_PROD (router INI, `ai preset`,
# GET /status -> DESK Waybar custom/nas-llm + rofi) and by lib/opencode-nas-provider.nix (OpenCode's `nas`
# provider: every preset with kind "chat" and opencode != false), so the widget and OpenCode cannot drift.
# Extra fields: kind ("chat" | "decision"), opencode (false = hidden from OpenCode: raw /v1/completions only).
# Preset names are an API: local-backend (claudeCodeLocalBackendModel), rea llm-mcp (llm4decompile).
# Re-adding one = its hf-download.sh line + a preset here.
{
  # REA M4 (AINF-408): LLM4Decompile-Ref 9B v2 (MIT) — Ghidra pseudo-code -> readable C,
  # an annotation for the RE agent, never ground truth. Same model as DESK's Ollama
  # `llm4decompile-9b` (Q6_K there, 16 GB card); rea-llm-mcp uses whichever is up.
  # Raw /v1/completions with the paper's prompt: no chat template, greedy decoding.
  llm4decompile = {
    label = "LLM4Decompile-Ref 9B v2 Q8_0 · pseudo-code → C (REA)";
    short = "🔧 l4d"; vramEst = "10.6 GB"; ctx = 16384; slots = 1; kv = "";   # MEASURED 2026-10-14: 10640 MB, 1.5 s/function
    model = "llm4decompile-9b-v2.Q8_0.gguf";   # mradermacher; sha256 04d6d7297c220bbfae03a0cade4f1394696f797739df848b43e1c524d188760d (= HF LFS oid, checked 2026-10-15)
    alias = "llm4decompile-9b";
    template = null;
    opencode = false;
    extra = [ "--temp" "0" "-fa" "on" ];
  };
  # Decision model (System One API, POST /v1/systemone: state + typed questions -> probabilities;
  # chat completions return 501).
  # Single forward passes: KV size is irrelevant (f16), no chat template, no chat sampling.
  # The whole prompt must fit ONE ubatch (default 512 rejects longer inputs), hence -ub/-b 4096.
  # MEASURED 2026-10-14 (b11580): 17.5 GB, load 13.4 s, 0.40 s text / 0.48 s image per request.
  decider = {
    kind = "decision"; ctx = 16384; slots = 1; kv = ""; template = null;
    label = "Decider pplx-decider v1.1 27B (Artemis GGUF) · vision · decisions";
    short = "⚖ decider"; vramEst = "17.5 GB"; alias = "decider";
    model = "pplx-decider-27B-Artemis-15.3GB.gguf";
    extra = [ "-ub" "4096" "-b" "4096" "-fa" "on" "--mmproj" "/var/lib/llama-server/models/mmproj-pplx-decider-27B-Q8_0.gguf" ];
  };
}
