# The NAS 3090 llama-server router as an OpenCode provider, for any profile that drives it (none in this
# copy): openCodeExtraProviders = [ (import ../lib/opencode-nas-provider.nix) ]. Generated from
# lib/nas-ai-presets.nix — the same list the NAS serves and the Waybar widget shows (GET /status), so a
# preset added/removed there appears/disappears here (AINF-659; the hand-kept list had drifted).
# Model ids = preset names; chat presets only (decision models answer /v1/systemone only), minus
# opencode = false (raw-completion models); contextLimit = ctx per slot (-c is the TOTAL across slots); vision = the preset
# loads an --mmproj (image input), else OpenCode is told text-only.
let
  presets = import ./nas-ai-presets.nix;
  chat = builtins.filter (n: (presets.${n}.kind or "chat") == "chat" && (presets.${n}.opencode or true))
    (builtins.attrNames presets);
in
{ id = "nas"; name = "NAS 3090 — llama.cpp router (Tailscale)"; baseURL = "http://100.64.0.1:8090/v1"; timeout = 1800000;
  models = map (n: { id = n; label = presets.${n}.label;
                     contextLimit = builtins.div presets.${n}.ctx (presets.${n}.slots or 1); outputLimit = 32768;
                     vision = builtins.elem "--mmproj" (presets.${n}.extra or [ ]); }) chat; }
