#!/bin/bash
set -euo pipefail
cd "$SRCROOT"
Scripts/build-go.sh service
daemon="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/homoproxyd"
plists="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Library/LaunchDaemons"
/bin/mkdir -p "$plists" "$(dirname "$daemon")"
/usr/bin/install -m 755 .build/homoproxyd "$daemon"
/usr/bin/install -m 644 Configs/dev.shisheng.homoproxy.gateway.plist "$plists/"
if [[ "${CODE_SIGNING_ALLOWED:-YES}" == YES && -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]]; then
  args=()
  if [[ "$CONFIGURATION" == Release ]]; then args+=(--timestamp); else args+=(--timestamp=none); fi
  /usr/bin/codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --identifier dev.shisheng.homoproxy.gateway --options runtime "${args[@]}" "$daemon"
fi
