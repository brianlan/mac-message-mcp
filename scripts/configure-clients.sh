#!/usr/bin/env bash
set -euo pipefail

CLI_PATH="${HOME}/.local/bin/mac-message-mcp"
SERVER_NAME="imessage"

if [[ ! -x "${CLI_PATH}" ]]; then
  echo "ERROR: ${CLI_PATH} not found. Run ./scripts/install.sh first." >&2
  exit 1
fi

APPLY=false
if [[ "${1:-}" == "--apply" ]]; then
  APPLY=true
fi

echo "MCP Server Binary: ${CLI_PATH}"
echo ""

if [[ "${APPLY}" == "true" ]]; then
  if command -v agy >/dev/null 2>&1; then
    echo "==> Registering '${SERVER_NAME}' in agy..."
    agy mcp add "${SERVER_NAME}" "${CLI_PATH}"
  else
    echo "Skipping agy (command not found)."
  fi

  if command -v codex >/dev/null 2>&1; then
    echo "==> Registering '${SERVER_NAME}' in codex..."
    codex mcp add "${SERVER_NAME}" -- "${CLI_PATH}"
  else
    echo "Skipping codex (command not found)."
  fi

  echo ""
  echo "Done! Verify with 'agy mcp list' and 'codex mcp list'."
else
  echo "Dry-run mode. Pass --apply to execute, or run manually:"
  echo ""
  echo "  # Antigravity CLI (agy)"
  echo "  agy mcp add ${SERVER_NAME} ${CLI_PATH}"
  echo ""
  echo "  # Codex CLI (codex)"
  echo "  codex mcp add ${SERVER_NAME} -- ${CLI_PATH}"
  echo ""
  echo "Optional stricter Codex TOML (~/.codex/config.toml):"
  cat <<EOF

  [mcp_servers.${SERVER_NAME}]
  command = "${CLI_PATH}"
  enabled_tools = ["get_policy", "list_chats", "get_messages", "search_messages"]
  default_tools_approval_mode = "prompt"
EOF
fi
