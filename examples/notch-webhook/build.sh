#!/bin/bash
# Builds the Notch Webhook extension into dist/: a .bnplugin bundle and a ZIP
# to install from Boring Notch's Settings → Extensions.
#
# Signing: set BN_SIGN_IDENTITY to a code-signing identity (name or SHA-1),
# for example your "Apple Development" certificate, for a host built with
# BN_TRUSTED_EXTENSION_TEAM_IDS. Without it the bundle is ad-hoc signed, which
# Debug hosts (BN_ALLOW_DEVELOPMENT_EXTENSIONS=1) and BN_LOCAL_ADHOC_EXTENSIONS
# Release hosts accept.

set -euo pipefail
cd "$(dirname "$0")"

output="${1:-dist}"
mkdir -p "$output"
output="$(cd "$output" && pwd)"
staging="$(mktemp -d "$output/.webhook-build.XXXXXX")"
trap 'rm -rf "$staging"' EXIT

identifier="dev.kunalvirwal.notch-webhook"
version="1.0.0"
bundle_name="$identifier.bnplugin"
bundle="$staging/$bundle_name"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
sdk="$(xcrun --sdk macosx --show-sdk-path)"

# Build both architectures so the bundle loads on Apple silicon and Intel hosts.
for arch in arm64 x86_64; do
  xcrun swiftc -swift-version 5 -strict-concurrency=complete -O -emit-library \
    -module-name NotchWebhook -sdk "$sdk" -target "$arch-apple-macos14.0" \
    NotchWebhook.swift ../shared/LocalHTTPServer.swift ../shared/StatusBadge.swift -o "$staging/NotchWebhook-$arch"
done
lipo -create "$staging/NotchWebhook-arm64" "$staging/NotchWebhook-x86_64" \
  -output "$bundle/Contents/MacOS/NotchWebhook"

python3 - "$bundle" "$identifier" "$version" <<'PY'
import json, plistlib, sys
from pathlib import Path
bundle, identifier, version = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
(bundle / 'Contents/Info.plist').write_bytes(plistlib.dumps({
    'CFBundleIdentifier': identifier, 'CFBundleName': 'Notch Webhook',
    'CFBundleExecutable': 'NotchWebhook', 'CFBundlePackageType': 'BNDL',
    'CFBundleShortVersionString': version, 'CFBundleVersion': '1',
    'LSMinimumSystemVersion': '14.0'
}))
(bundle / 'Contents/Resources/manifest.json').write_text(json.dumps({
    'id': identifier, 'name': 'Notch Webhook', 'version': version,
    'apiVersion': 1, 'activation': 'always', 'capabilities': ['liveActivities', 'tabs']
}, indent=2) + '\n')
PY

identity="${BN_SIGN_IDENTITY:--}"
if [[ "$identity" == "-" ]]; then
  codesign --force --sign - "$bundle"
else
  codesign --force --options runtime --sign "$identity" "$bundle"
fi
codesign --verify --strict --all-architectures "$bundle"

ditto -c -k --keepParent "$bundle" "$staging/NotchWebhook.zip"
rm -rf "$output/$bundle_name"
mv "$bundle" "$output/$bundle_name"
mv -f "$staging/NotchWebhook.zip" "$output/NotchWebhook.zip"
printf 'Built %s (%s)\n' "$output/$bundle_name" "$([[ "$identity" == "-" ]] && echo ad-hoc || echo "$identity")"
printf 'ZIP: %s\n' "$output/NotchWebhook.zip"
