#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="MacMessageHelper.app"
BUNDLE_ID="com.brianlan.mac-message-mcp.helper"
APP_INSTALL_DIR="${HOME}/Applications"
APP_PATH="${APP_INSTALL_DIR}/${APP_NAME}"
CLI_INSTALL_DIR="${HOME}/.local/bin"
CLI_PATH="${CLI_INSTALL_DIR}/mac-message-mcp"
POLICY_DIR="${HOME}/.config/mac-message-mcp"
POLICY_PATH="${POLICY_DIR}/policy.json"
STATE_DIR="${HOME}/.local/state/mac-message-mcp"
SOCKET_PATH="${STATE_DIR}/helper.sock"
LOG_DIR="${HOME}/Library/Logs/MacMessageMCP"
LAUNCH_AGENTS_DIR="${HOME}/Library/LaunchAgents"
PLIST_PATH="${LAUNCH_AGENTS_DIR}/${BUNDLE_ID}.plist"
UID_NUM="$(id -u)"

echo "==> [1/6] Building release binaries with SwiftPM..."
cd "${REPO_ROOT}"
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
HELPER_BIN="${BIN_DIR}/MacMessageHelper"
MCP_BIN="${BIN_DIR}/mac-message-mcp"

if [[ ! -x "${HELPER_BIN}" || ! -x "${MCP_BIN}" ]]; then
  echo "ERROR: Expected binaries not found in ${BIN_DIR}" >&2
  exit 1
fi

echo "==> [2/6] Stopping existing helper and packaging ${APP_PATH}..."
launchctl bootout "gui/${UID_NUM}" "${PLIST_PATH}" >/dev/null 2>&1 || true
# Also stop any stray manually/Finder-launched MacMessageHelper instance
pkill -x MacMessageHelper >/dev/null 2>&1 || true
sleep 0.3

mkdir -p "${APP_INSTALL_DIR}" "${CLI_INSTALL_DIR}" "${POLICY_DIR}" "${STATE_DIR}" "${LOG_DIR}" "${LAUNCH_AGENTS_DIR}"
chmod 700 "${STATE_DIR}"

rm -rf "${APP_PATH}"
mkdir -p "${APP_PATH}/Contents/MacOS" "${APP_PATH}/Contents/Resources"
cp "${HELPER_BIN}" "${APP_PATH}/Contents/MacOS/MacMessageHelper"
chmod 755 "${APP_PATH}/Contents/MacOS/MacMessageHelper"

if [[ -f "${REPO_ROOT}/assets/AppIcon.icns" ]]; then
  cp "${REPO_ROOT}/assets/AppIcon.icns" "${APP_PATH}/Contents/Resources/AppIcon.icns"
fi

cat > "${APP_PATH}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>MacMessageHelper</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>MacMessageHelper</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
EOF

echo "==> [3/6] Code-signing ${APP_NAME}..."
SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "${SIGN_IDENTITY}" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:|Developer ID Application:/ {print $2; exit}' || true)"
fi

if [[ -n "${SIGN_IDENTITY}" ]]; then
  echo "    Using signing identity: ${SIGN_IDENTITY}"
  if [[ "${SIGN_IDENTITY}" == Developer\ ID\ Application:* ]]; then
    codesign --force --deep --options runtime --sign "${SIGN_IDENTITY}" --identifier "${BUNDLE_ID}" "${APP_PATH}"
  else
    # Local Apple Development cert: omit online timestamp/notarization runtime flags to avoid offline stalls
    codesign --force --deep --timestamp=none --sign "${SIGN_IDENTITY}" --identifier "${BUNDLE_ID}" "${APP_PATH}"
  fi
else
  echo "    WARNING: No Apple Development certificate found; falling back to ad-hoc signing (-)." >&2
  echo "    Note: With ad-hoc signing, macOS TCC may require re-granting Full Disk Access after rebuilds." >&2
  codesign --force --deep --sign - --identifier "${BUNDLE_ID}" "${APP_PATH}"
fi
codesign --verify --deep --strict "${APP_PATH}"
# Refresh LaunchServices / Finder icon cache so the updated app icon appears immediately
touch "${APP_PATH}"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "${APP_PATH}" >/dev/null 2>&1 || true

echo "==> [4/6] Installing unprivileged MCP stdio binary to ${CLI_PATH}..."
# Atomic replace via temp file + mv ensures a fresh inode on Apple Silicon so
# kernel code-signature page caches from a prior binary never trigger SIGKILL (137).
CLI_TMP="${CLI_PATH}.tmp.$$"
cp "${MCP_BIN}" "${CLI_TMP}"
chmod 755 "${CLI_TMP}"
if [[ -n "${SIGN_IDENTITY}" ]]; then
  codesign --force --timestamp=none --sign "${SIGN_IDENTITY}" --identifier "com.brianlan.mac-message-mcp.cli" "${CLI_TMP}"
else
  codesign --force --sign - --identifier "com.brianlan.mac-message-mcp.cli" "${CLI_TMP}"
fi
mv -f "${CLI_TMP}" "${CLI_PATH}"

echo "==> [5/6] Ensuring default policy file at ${POLICY_PATH}..."
if [[ ! -f "${POLICY_PATH}" ]]; then
  cp "${REPO_ROOT}/config/policy.example.json" "${POLICY_PATH}"
  chmod 600 "${POLICY_PATH}"
  echo "    Created default policy: ${POLICY_PATH} (7-day window, OTP filtering ON, short-code filtering OFF, allowlist OFF)"
else
  echo "    Keeping existing policy: ${POLICY_PATH}"
fi

echo "==> [6/6] Installing and loading LaunchAgent (${PLIST_PATH})..."
cat > "${PLIST_PATH}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${BUNDLE_ID}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${APP_PATH}/Contents/MacOS/MacMessageHelper</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>StandardOutPath</key>
    <string>${LOG_DIR}/helper.stdout.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/helper.stderr.log</string>
</dict>
</plist>
EOF

launchctl bootstrap "gui/${UID_NUM}" "${PLIST_PATH}"

# Wait briefly for the Helper to bind its Unix socket (newly re-signed binaries may take ~2-4s on first launch)
for _ in $(seq 1 30); do
  if [[ -S "${SOCKET_PATH}" ]]; then
    break
  fi
  sleep 0.2
done

echo ""
echo "Installation complete!"
echo "  Helper App   : ${APP_PATH}"
echo "  MCP Binary   : ${CLI_PATH}"
echo "  Policy File  : ${POLICY_PATH}"
echo "  LaunchAgent  : ${PLIST_PATH}"
echo "  Helper Logs  : ${LOG_DIR}/helper.stderr.log"
echo ""
echo "Next steps:"
echo "  1. Open System Settings -> Privacy & Security -> Full Disk Access"
echo "     Click '+' and add: ${APP_PATH}"
echo "  2. Restart the Helper after granting FDA:"
echo "     launchctl kickstart -k gui/${UID_NUM}/${BUNDLE_ID}"
echo "  3. Verify connectivity:"
echo "     ${CLI_PATH} --ping"
echo "  4. Register with agy / codex:"
echo "     ${REPO_ROOT}/scripts/configure-clients.sh"
echo "  5. (To complete Layer 1 isolation) Revoke Full Disk Access from Terminal / zellij."
