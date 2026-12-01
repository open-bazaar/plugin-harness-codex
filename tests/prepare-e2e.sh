#!/usr/bin/env bash
# Prepare an isolated CODEX_HOME for the shared harness acceptance suite
# (open-bazaar/test-bazaar-plugin), mirroring the 0.3 contrib-codex provider.
set -euo pipefail

home="${BCN_E2E_HOME:?}"
mkdir -p "$home/rules"

# mcp-once proves the api_key option overrides an inherited OPENAI_API_KEY.
env_key="AI_API_KEY"
if [[ "${BCN_E2E_SCENARIO:-}" == "mcp-once" ]]; then
  env_key="OPENAI_API_KEY"
fi

cat > "$home/config.toml" <<TOML
model = "${BCN_E2E_MODEL:?}"
model_context_window = 131072
model_auto_compact_token_limit = 98304
model_provider = "gateway"

[model_providers.gateway]
name = "Local test gateway"
base_url = "${AI_GATEWAY_BASE_URL%/}/v1"
env_key = "${env_key}"
wire_api = "responses"

[mcp_servers.test]
command = "${BCN_E2E_MCP_BIN:?}"
default_tools_approval_mode = "auto"
required = true

[mcp_servers.test.env]
BCN_MCP_LOG = "${BCN_E2E_MCP_LOG:?}"
TOML

printf 'prefix_rule(pattern=["bcc"], decision="prompt")\n' > "$home/rules/bcc.rules"

printf 'CODEX_HOME=%s\n' "$home" >> "${BCN_E2E_ENV_FILE:?}"
