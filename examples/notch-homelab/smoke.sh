#!/bin/bash
# Builds a tiny host from the app's real extension runtime sources, loads the
# Homelab bundle with Debug development signing allowed, points it at a fake
# Prometheus on 127.0.0.1, and checks it queries only what is on screen, backs
# off to the reachability check when the server goes away, and sends nothing
# when turned off. Renders images to $TMPDIR/notch-homelab-renders (or the
# second argument). Takes about 50 seconds: it waits out real intervals.

set -euo pipefail
cd "$(dirname "$0")"

root="$(cd ../.. && pwd)"
bundle="${1:-dist/dev.kunalvirwal.notch-homelab.bnplugin}"
renders="${2:-${TMPDIR:-/tmp}/notch-homelab-renders}"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/notch-homelab-smoke.XXXXXX")"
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
  HomelabModel.swift smoke.swift -o "$scratch/notch-homelab-smoke"
BN_ALLOW_DEVELOPMENT_EXTENSIONS=1 "$scratch/notch-homelab-smoke" "$bundle" "$renders"
