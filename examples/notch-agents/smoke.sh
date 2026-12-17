#!/bin/bash
# Builds a tiny host from the app's real extension runtime sources, loads the
# bundle with Debug development signing allowed, and exercises the Agents extension with the real hook script.
# Renders images to $TMPDIR/notch-agents-renders (or the second argument).

set -euo pipefail
cd "$(dirname "$0")"

root="$(cd ../.. && pwd)"
bundle="${1:-dist/dev.kunalvirwal.notch-agents.bnplugin}"
renders="${2:-${TMPDIR:-/tmp}/notch-agents-renders}"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/notch-agents-smoke.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
source="$root/boringNotch/components/LiveActivities"

xcrun swiftc -swift-version 5 -D DEBUG -parse-as-library \
  "$source/Core/"*.swift \
  "$source/LiveActivityCenter.swift" \
  "$source/NotchActivityLayoutMetrics.swift" \
  "$source/NotchActivityHost.swift" \
  "$source/Extensions/ExtensionPackage.swift" \
  "$source/Extensions/ExtensionActivityDescriptor.swift" \
  "$source/Extensions/ExtensionActivity.swift" \
  "$source/Extensions/ExtensionRuntime.swift" \
  "$source/Extensions/ExtensionTabDescriptor.swift" \
  "$source/Extensions/ExtensionTabRegistry.swift" \
  "$source/Extensions/ExtensionTab.swift" \
  smoke.swift -o "$scratch/notch-agents-smoke"
BN_CONNECTION_DIR="$scratch/config" BN_ALLOW_DEVELOPMENT_EXTENSIONS=1 "$scratch/notch-agents-smoke" "$bundle" "$PWD/notch-agents-hook" "$renders"
