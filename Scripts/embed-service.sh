#!/bin/bash
set -euo pipefail
cd "$SRCROOT"
Scripts/build-go.sh service
daemon="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/homoproxyd"
plists="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Library/LaunchDaemons"
/bin/mkdir -p "$plists" "$(dirname "$daemon")"
/usr/bin/install -m 755 .build/homoproxyd "$daemon"
# launchd does not expand Xcode build settings. The packet service name must
# be a child of the tunnel's App Group, including the current signing team.
team="${TeamIdentifierPrefix:-}"
team="${team%.}"
if [[ "${CODE_SIGNING_ALLOWED:-YES}" == NO || "${EXPANDED_CODE_SIGN_IDENTITY:-}" == "-" || -z "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]]; then
  team="${team:-UNSIGNED00}"
else
  team="${team:-${DEVELOPMENT_TEAM:-}}"
  if [[ "$team" != "${DEVELOPMENT_TEAM:-}" ]]; then
    echo "error: HomoProxy signing team and App Group prefix do not match." >&2
    exit 1
  fi
fi
if ! [[ "$team" =~ ^[A-Z0-9]{10}$ ]]; then
  echo "error: Set DEVELOPMENT_TEAM to the Apple team signing HomoProxy." >&2
  exit 1
fi
plist=dev.shisheng.homoproxy.gateway.plist
/usr/bin/sed 's/$(TeamIdentifierPrefix)/'"$team"'./g' "Configs/$plist" > "$plists/$plist"
/bin/chmod 644 "$plists/$plist"
/usr/bin/plutil -lint "$plists/$plist" >/dev/null
if [[ "${CODE_SIGNING_ALLOWED:-YES}" == YES && -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]]; then
  args=()
  if [[ "$CONFIGURATION" == Release ]]; then args+=(--timestamp); else args+=(--timestamp=none); fi
  /usr/bin/codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --identifier dev.shisheng.homoproxy.gateway --options runtime "${args[@]}" "$daemon"
fi
