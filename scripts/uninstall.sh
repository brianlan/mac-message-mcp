#!/usr/bin/env bash
set -euo pipefail

BUNDLE_ID="com.brianlan.mac-message-mcp.helper"
APP_PATH="${HOME}/Applications/MacMessageHelper.app"
CLI_PATH="${HOME}/.local/bin/mac-message-mcp"
PLIST_PATH="${HOME}/Library/LaunchAgents/${BUNDLE_ID}.plist"
SOCKET_PATH="${HOME}/.local/state/mac-message-mcp/helper.sock"
POLICY_PATH="${HOME}/.config/mac-message-mcp/policy.json"

UID_NUM="$(id -u)"

echo "==> Stopping and unloading LaunchAgent..."
launchctl bootout "gui/${UID_NUM}" "${PLIST_PATH}" >/dev/null 2>&1 || true
rm -f "${PLIST_PATH}" "${SOCKET_PATH}"

echo "==> Removing installed app and CLI..."
rm -rf "${APP_PATH}"
rm -f "${CLI_PATH}"

if [[ "${1:-}" == "--purge" ]]; then
  echo "==> Purging policy and logs..."
  rm -f "${POLICY_PATH}"
  rm -rf "${HOME}/Library/Logs/MacMessageMCP"
else
  echo "Kept policy file at ${POLICY_PATH} (pass --purge to remove)."
fi

echo "Uninstall complete. Remember to remove mac-message-mcp from agy/codex MCP config if registered."
