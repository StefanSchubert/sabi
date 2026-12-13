#!/bin/zsh
#
# Sabi iOS client — local dev launcher (DEVELOPERS_MANUAL.md, option 1.3/1.4).
#
# Builds the DEBUG app and launches it on the simulator, pointed at the local
# Docker stack (backend http://localhost:8080/sabi). The simulator shares the
# Mac's network, so "localhost" reaches Docker. On a physical device you would
# use the Mac's LAN IP instead — see AppConfig.swift (DEBUG-only override).
#
# Usage:
#   ./ios_local_dev.sh                 # normal start (keeps the local store)
#   RESET=1 ./ios_local_dev.sh         # wipe local SQLite store + Keychain first
#   SIM_UDID=<uuid> ./ios_local_dev.sh # different simulator
#   SABI_BACKEND_URL=http://host:8080/sabi ./ios_local_dev.sh
#
# Find available simulators:  xcrun simctl list devices available
#
set -euo pipefail

SIM_UDID="${SIM_UDID:-13C65B5E-8394-4CD6-AFC6-43267BC966A7}"   # iPhone 17
BACKEND="${SABI_BACKEND_URL:-http://localhost:8080/sabi}"
BUNDLE="de.bluewhale.sabi.app"
DERIVED="$HOME/.sabi-ios-derived-data"

cd "$(dirname "$0")"

echo "→ Building SabiApp (DEBUG) for ${SIM_UDID} …"
xcodebuild build -project SabiApp.xcodeproj -scheme SabiApp \
  -destination "id=${SIM_UDID}" \
  -derivedDataPath "${DERIVED}" \
  -quiet

APP="${DERIVED}/Build/Products/Debug-iphonesimulator/SabiApp.app"
[ -d "${APP}" ] || { echo "✗ ${APP} not found — build failed?"; exit 1; }

xcrun simctl terminate "${SIM_UDID}" "${BUNDLE}" 2>/dev/null || true
xcrun simctl install "${SIM_UDID}" "${APP}"

ARGS=("-sabi.backendBaseURL" "${BACKEND}")
if [ "${RESET:-0}" = "1" ]; then
  ARGS=("-ResetLocalStore" "${ARGS[@]}")
fi

echo "→ Launching ${BUNDLE} on ${SIM_UDID} with: ${ARGS[*]}"
xcrun simctl launch "${SIM_UDID}" "${BUNDLE}" "${ARGS[@]}"
