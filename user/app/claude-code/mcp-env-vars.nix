# MCP credentials for Claude Code (AINF-504). Pure function of systemSettings, used by
# system/app/claude-mcp-env.nix (/etc/secrets/claude-mcp.env through homelab.secretFiles, never in
# the store). claude-code.nix spells the same list out by hand for the legacy store file (flag off).
systemSettings:
let
  s = n: systemSettings.${n} or "";
  on = n: s n != "";
in
(if on "jellyseerrApiKey" then {
  JELLYSEERR_URL = systemSettings.jellyseerrUrl or "http://100.64.0.1:5055";
  JELLYSEERR_API_KEY = s "jellyseerrApiKey";
} else { })
// (if on "planeApiToken" then {
  PLANE_API_KEY = s "planeApiToken";
  PLANE_BASE_URL = s "planeApiUrl";
  PLANE_WORKSPACE_SLUG = s "planeWorkspaceSlug";
} else { })
// (if on "grafanaMcpToken" then {
  GRAFANA_URL = s "grafanaMcpUrl";
  GRAFANA_API_KEY = s "grafanaMcpToken";
} else { })
// (if on "n8nMcpApiKey" then {
  N8N_MCP_API_KEY = s "n8nMcpApiKey";
  N8N_MCP_BASE_URL = s "n8nMcpUrl";
} else { })
// (if on "babybuddyMcpToken" then {
  BABYBUDDY_URL = s "babybuddyMcpUrl";
  BABYBUDDY_TOKEN = s "babybuddyMcpToken";
} else { })
// (if on "jlOnboardAccessToken" then {
  JL_ENGINE_TOKEN = s "jlOnboardAccessToken";
} else { })
