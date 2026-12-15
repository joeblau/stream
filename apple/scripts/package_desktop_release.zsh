#!/bin/zsh
set -euo pipefail
if [[ "$(uname -m)" != "arm64" ]]; then
  print -u2 "Stream Studio release packaging requires Apple Silicon (arm64); Intel (x86_64) is not supported (detected $(uname -m))."
  exit 1
fi
cd "${0:A:h:h}"
: "${STREAM_SIGNING_IDENTITY:?Set STREAM_SIGNING_IDENTITY to a Developer ID Application identity}"
readonly RELEASE_NOTARIZE="${STREAM_NOTARIZE:-1}"
[[ "$RELEASE_NOTARIZE" == 0 || "$RELEASE_NOTARIZE" == 1 ]] || { print -u2 "STREAM_NOTARIZE must be 0 or 1"; exit 1; }
if [[ "$RELEASE_NOTARIZE" == 1 ]]; then
  : "${STREAM_NOTARY_PROFILE:?Set STREAM_NOTARY_PROFILE to an existing notarytool keychain profile}"
fi
readonly RELEASE_DIR="${STREAM_RELEASE_DIR:-$PWD/build/release}"
mkdir -p "$RELEASE_DIR"
# Keep the embedded Elgato Stream Deck plugin package up to date whenever its
# workspace dependencies are installed locally.
if [[ -d "../integrations/stream-deck/node_modules" ]] && command -v npm >/dev/null 2>&1; then
  print "Packaging Stream Deck plugin..."
  npm --prefix "../integrations/stream-deck" run package
fi
xcodegen generate
readonly RELEASE_ARCH="arm64"
xcodebuild -resolvePackageDependencies -project Stream.xcodeproj -scheme Studio \
  -derivedDataPath "$RELEASE_DIR/derived"
python3 scripts/repair_desktop_transport_archives.py "$RELEASE_DIR/derived" --require-relay-policy
xcodebuild archive -project Stream.xcodeproj -scheme Studio \
  -destination 'generic/platform=macOS' -archivePath "$RELEASE_DIR/Studio.xcarchive" \
  -derivedDataPath "$RELEASE_DIR/derived" ARCHS="$RELEASE_ARCH" ONLY_ACTIVE_ARCH=YES \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$STREAM_SIGNING_IDENTITY" \
  STREAM_MAC_PROVISIONING_PROFILE="${STREAM_PROVISIONING_PROFILE:-}" \
  STREAM_CAMERA_PROVISIONING_PROFILE="${STREAM_CAMERA_PROVISIONING_PROFILE:-}" \
  STREAM_BROWSER_HELPER_PROVISIONING_PROFILE="${STREAM_BROWSER_HELPER_PROVISIONING_PROFILE:-}" \
  ENABLE_HARDENED_RUNTIME=YES OTHER_CODE_SIGN_FLAGS=--timestamp
python3 - "$RELEASE_DIR/ExportOptions.plist" "${STREAM_PROVISIONING_PROFILE:-}" "${STREAM_CAMERA_PROVISIONING_PROFILE:-}" "${STREAM_BROWSER_HELPER_PROVISIONING_PROFILE:-}" <<'PY'
import plistlib, sys
with open(sys.argv[1], 'wb') as file:
    options = {'method': 'developer-id', 'signingStyle': 'manual'}
    profiles = {}
    if sys.argv[2]: profiles['com.joeblau.StreamMac'] = sys.argv[2]
    if sys.argv[3]: profiles['com.joeblau.StreamMac.CameraExtension'] = sys.argv[3]
    if sys.argv[4]: profiles['com.joeblau.StreamBrowserAudioHelper'] = sys.argv[4]
    if profiles: options['provisioningProfiles'] = profiles
    plistlib.dump(options, file)
PY
xcodebuild -exportArchive -archivePath "$RELEASE_DIR/Studio.xcarchive" \
  -exportOptionsPlist "$RELEASE_DIR/ExportOptions.plist" -exportPath "$RELEASE_DIR/export"
readonly RELEASE_APP="$RELEASE_DIR/export/Stream.app"
python3 scripts/validate_desktop_distribution.py "$RELEASE_APP" --require-signed
codesign --verify --deep --strict --verbose=2 "$RELEASE_APP"
ditto -c -k --keepParent "$RELEASE_APP" "$RELEASE_DIR/Stream.zip"
if [[ "$RELEASE_NOTARIZE" == 0 ]]; then
  print "Developer ID signed artifact (not notarized): $RELEASE_DIR/Stream.zip"
  exit 0
fi
xcrun notarytool submit "$RELEASE_DIR/Stream.zip" --keychain-profile "$STREAM_NOTARY_PROFILE" --wait
xcrun stapler staple "$RELEASE_APP"
spctl --assess --type execute --verbose=2 "$RELEASE_APP"
ditto -c -k --keepParent "$RELEASE_APP" "$RELEASE_DIR/Stream.zip"
print "Notarized artifact: $RELEASE_DIR/Stream.zip"
