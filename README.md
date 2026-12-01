# plugin-harness-codex

OpenAI Codex CLI harness plugin for [Bazaar Compute Node](https://github.com/yuchanns/bazaar-compute-node) 0.4.

Translated from `bazaar-contrib-codex` 0.3.0rc9 into a native bcn 0.4 SpaceNet Lua harness plugin.

## Files

- `plugin.toml` — plugin manifest (`kind = "harness"`, `exec = ["codex"]`, `env = ["api_key"]`)
- `main.lua` — harness contract entrypoints (`start`, `start_session`, `reconcile_session`, `start_turn`, `close_turn`, `steer_turn`, `has_background_job`, `stop_session`, `read_quota`, `inspect`)
- `runtime.lua` — `CodexHarness`, `Connection`, and `TurnStream` event translation + `fs/watch` / `skills/changed` expiry
- `transport.lua` — `AppServer` JSON-lines JSON-RPC process manager over `bcn.process`
- `approval.lua` — command, file-change, permissions, and MCP tool approval translation
- `inspection.lua` — CLI version, model, skill, and MCP server inspection
- `source.lua` — `harness.source.*` wire-traffic audit publisher
- `errors.lua`, `values.lua` — structured failure classification and JSON null-safe helpers
