# Local extensions in a personal Release build

## Goal and status

Run self-written Boring Notch extensions in an optimized Release host without a paid Apple Developer Program membership. This is a personal-build workflow, not a change to the official Release distribution policy.

**Verified manually:** the Homelab extension loaded in the custom Release host after a targeted quarantine removal from its installed bundle. Installation is not yet seamless: reinstalling or rebuilding can require renewed approval and may reintroduce quarantine.

## Host changes

Compile the host with the default-off Swift condition `BN_LOCAL_ADHOC_EXTENSIONS`. Do not define `DEBUG` or rely on `BN_ALLOW_DEVELOPMENT_EXTENSIONS` for this workflow.

The flagged host:

1. Tries normal notarized Developer ID verification first.
2. Falls back only to an intact, strictly validated, all-architectures **ad-hoc signature**, with a nonempty code-directory hash.
3. Identifies that fallback as a local build with no verified publisher or notarization.
4. Requires explicit approval pinned to **manifest ID + code hash**, stored separately from publisher/Team-ID approval. Changed signed code requires renewed approval; uninstall removes approval.
5. Rechecks signing and approval before loading through the existing runtime gate.
6. Rejects local identities for catalog-expected installs.

Default Release builds retain their existing policy. The Debug development path remains separate and unchanged.

Implementation:

- `boringNotch/components/LiveActivities/Extensions/ExtensionPackage.swift`: signing policy, local identity, and trust storage.
- `boringNotch/components/LiveActivities/Extensions/ExtensionInstallation.swift`: catalog exclusion.
- `boringNotch/components/LiveActivities/Extensions/ExtensionManager.swift`: local-build approval warning.
- `boringNotchTests/ExtensionPackageTests.swift`: regression coverage.

## Build the personal Release host

Example from the repository root, using full Xcode and your own available local signing configuration:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild -project boringNotch.xcodeproj -scheme boringNotch \
  -configuration Release \
  -derivedDataPath /tmp/boring-notch-local-release-verification \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) BN_LOCAL_ADHOC_EXTENSIONS' \
  build
```

The single quotes preserve `$(inherited)` for Xcode rather than shell expansion. Signing/team configuration is machine-specific; do not copy another developer's credentials or team settings.

Output:

```text
/tmp/boring-notch-local-release-verification/Build/Products/Release/Boring Notch.app
```

Quit other Boring Notch copies before opening this host. Sandbox and hardened runtime were retained. The tested host's embedded entitlements included `com.apple.security.cs.disable-library-validation = true`; verify the finished app rather than assuming project settings describe its effective signature.

## Build and install an extension

Use the example build script or equivalent to produce an ad-hoc-signed `.bnplugin` bundle/ZIP. For example:

```sh
./examples/homelab-extension/build.sh
```

Requirements include:

- A valid lowercase dotted manifest ID, matching `CFBundleIdentifier`.
- A compatible API, executable architecture, and exported extension interface.
- An intact ad-hoc signature; unsigned or modified-after-signing bundles are rejected.

Install through **Settings → Extensions** in the custom host and approve the local build. An ad-hoc signature proves integrity, not publisher identity. Extensions execute inside Boring Notch and share its access; install only code you trust.

## Observed macOS Gatekeeper issue

The host's approval is separate from macOS execution approval. In the Homelab test:

- The installed binary matched the local source binary's SHA-256 exactly.
- Strict signature verification passed.
- The source bundle had no quarantine attribute.
- The installed bundle and executable had `com.apple.quarantine` flags `0086`, attributed to Boring Notch.
- macOS repeatedly displayed its malware/notarization warning; **Open Anyway did not resolve it**.
- Removing quarantine only from the installed Homelab bundle, then restarting the host without reinstalling, allowed loading.

This establishes the observed workaround, not a general promise that every macOS rejection is caused by quarantine. No global Gatekeeper, sandbox, or hardened-runtime setting was disabled.

### Diagnose before changing attributes

Leave the warning open and inspect the exact installed bundle. For the tested host, the installation directory was:

```text
~/Library/Containers/theboringteam.boringnotch/Data/Library/Application Support/boringNotch/Extensions/
```

Paths can differ with host identity/configuration. Set `PLUGIN` to the exact installed `.bnplugin`, not the parent Extensions directory:

```sh
PLUGIN="$HOME/Library/Containers/theboringteam.boringnotch/Data/Library/Application Support/boringNotch/Extensions/org.example.boringnotch.homelab.bnplugin"

xattr -lr "$PLUGIN"
codesign --verify --strict --all-architectures --verbose=2 "$PLUGIN"
codesign -dvvv "$PLUGIN"
```

Compare the installed executable against the trusted locally built executable with `shasum -a 256`. Also confirm you are running the custom host and inspect its embedded entitlements with `codesign -d --entitlements - "/path/to/Boring Notch.app"`.

### Targeted, explicitly authorized workaround

**Only for your own trusted, verified local build**, and only after confirming the installed target and quarantine issue:

```sh
xattr -dr com.apple.quarantine "$PLUGIN"
codesign --verify --strict --all-architectures --verbose=2 "$PLUGIN"
```

This removes an OS safety marker from that bundle, allowing macOS to attempt loading the code. It is not notarization and must not be applied indiscriminately to downloaded code.

Dismiss the warning with Done/Cancel—not Move to Trash—then fully quit and reopen the custom host. Enable the extension if needed. **Do not reinstall as the next step:** installation may recreate quarantine. Do not remove quarantine recursively from the whole container, extension directory, or unrelated software.

## Verification and remaining work

Completed during implementation:

- Default and flagged Release builds succeeded.
- Both Release policy configurations passed 52 focused extension tests with full Xcode selected.
- Built-host signature verification passed.
- Manual Homelab loading succeeded after the scoped quarantine workaround.

Still needed for a polished workflow:

- An explicit, narrowly scoped design for local installation that handles the observed quarantine issue without silently trusting arbitrary code.
- GUI regression coverage for install, review, restart, rebuild/reapproval, and macOS execution assessment.

Do not treat the current manual workaround as an implemented automatic installer feature. Keep official Release and catalog guarantees unchanged.
