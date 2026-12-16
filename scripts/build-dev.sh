#!/bin/bash
# Builds "Boring Notch Dev" (dev.kunalvirwal.boringnotch), our fork, as an
# optimized Release app signed with your Apple Development certificate. It
# trusts extensions signed by the same team and accepts ad-hoc local builds.
#
#   BN_TEAM_ID=XXXXXXXXXX scripts/build-dev.sh            # build only
#   BN_TEAM_ID=XXXXXXXXXX scripts/build-dev.sh --install  # and copy to ~/Applications
#
# Output: build/dev/Build/Products/Release/Boring Notch.app
# --install quits a running Dev copy and installs ~/Applications/Boring Notch Dev.app.
# The official Boring Notch (theboringteam.boringnotch) is not touched.

set -euo pipefail
cd "$(dirname "$0")/.."

team="${BN_TEAM_ID:?Set BN_TEAM_ID to your Apple Team ID (security find-identity -v -p codesigning)}"
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || { echo "BN_TEAM_ID must be 10 uppercase letters or digits" >&2; exit 2; }

install=false
if [[ "${1:-}" == "--install" ]]; then install=true; shift; fi

xcodebuild -project boringNotch.xcodeproj -scheme boringNotch -configuration Release \
  -derivedDataPath build/dev -allowProvisioningUpdates \
  DEVELOPMENT_TEAM="$team" CODE_SIGN_STYLE=Automatic \
  CODE_SIGN_IDENTITY="Apple Development" \
  BN_TRUSTED_EXTENSION_TEAM_IDS="$team" \
  SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) BN_LOCAL_ADHOC_EXTENSIONS' \
  build "$@"

app="build/dev/Build/Products/Release/Boring Notch.app"
codesign --verify --strict --deep "$app"
echo "Built: $PWD/$app"
codesign -dv "$app" 2>&1 | grep -E "^Identifier|^TeamIdentifier"

if $install; then
  destination="$HOME/Applications/Boring Notch Dev.app"
  osascript -e 'quit app id "dev.kunalvirwal.boringnotch"' >/dev/null 2>&1 || true
  sleep 1
  mkdir -p "$HOME/Applications"
  rm -rf "$destination"
  ditto "$app" "$destination"
  echo "Installed: $destination"
fi
