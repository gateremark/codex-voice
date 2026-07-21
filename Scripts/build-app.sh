#!/bin/zsh

set -euo pipefail

SCRIPT_DIRECTORY="${0:A:h}"
PROJECT_DIRECTORY="${SCRIPT_DIRECTORY:h}"
CONFIGURATION="${1:-debug}"
APP_DIRECTORY="${PROJECT_DIRECTORY}/build/CodexVoice.app"
CONTENTS_DIRECTORY="${APP_DIRECTORY}/Contents"

if [[ "${CONFIGURATION}" != "debug" && "${CONFIGURATION}" != "release" ]]; then
    echo "Configuration must be debug or release" >&2
    exit 2
fi

swift build \
    --package-path "${PROJECT_DIRECTORY}" \
    --configuration "${CONFIGURATION}" \
    --product CodexVoice

BIN_DIRECTORY="$(swift build \
    --package-path "${PROJECT_DIRECTORY}" \
    --configuration "${CONFIGURATION}" \
    --show-bin-path)"

if [[ ! -x "${BIN_DIRECTORY}/CodexVoice" ]]; then
    echo "CodexVoice executable was not produced" >&2
    exit 3
fi

if [[ "${APP_DIRECTORY}" != "${PROJECT_DIRECTORY}/build/CodexVoice.app" ]]; then
    echo "Refusing to replace an unexpected app path" >&2
    exit 4
fi

rm -rf "${APP_DIRECTORY}"
mkdir -p "${CONTENTS_DIRECTORY}/MacOS" "${CONTENTS_DIRECTORY}/Resources"
ditto "${BIN_DIRECTORY}/CodexVoice" "${CONTENTS_DIRECTORY}/MacOS/CodexVoice"
ditto "${PROJECT_DIRECTORY}/Resources/Info.plist" "${CONTENTS_DIRECTORY}/Info.plist"
plutil -lint "${CONTENTS_DIRECTORY}/Info.plist"

codesign \
    --force \
    --sign - \
    --options runtime \
    --entitlements "${PROJECT_DIRECTORY}/Resources/CodexVoice.entitlements" \
    "${APP_DIRECTORY}"

codesign --verify --deep --strict --verbose=2 "${APP_DIRECTORY}"
echo "Built ${APP_DIRECTORY}"

