#!/bin/zsh

set -euo pipefail

if [[ "$(uname -m)" != "arm64" ]]; then
    print -u2 "Stream Studio requires Apple Silicon (arm64); Intel (x86_64) is not supported (detected $(uname -m))."
    exit 1
fi

# Resolve app paths relative to this script, including when called from the repo root.
cd "${0:A:h:h}"

# Keep the embedded Elgato Stream Deck plugin package up to date whenever its
# workspace dependencies are installed locally.
if [[ -d "../integrations/stream-deck/node_modules" ]] && command -v npm >/dev/null 2>&1; then
    print "Packaging Stream Deck plugin..."
    npm --prefix "../integrations/stream-deck" run package
fi

xcodegen generate

readonly STREAM_CONFIGURATION="${STREAM_CONFIGURATION:-Release}"
readonly STREAM_DERIVED_DATA_PATH="build/mac"
readonly STREAM_APP_PATH="${STREAM_DERIVED_DATA_PATH}/Build/Products/${STREAM_CONFIGURATION}/Stream.app"
readonly STREAM_INSTALL_PATH="/Applications/Stream.app"

# The pinned transport archives need the owned SRT/WebRTC relay implementation
# before a desktop build; this is a no-op once this derived-data directory has it.
print "Resolving packages and verifying transport implementations..."
xcodebuild -resolvePackageDependencies \
    -project Stream.xcodeproj \
    -scheme Studio \
    -derivedDataPath "${STREAM_DERIVED_DATA_PATH}" \
    -skipPackagePluginValidation
python3 scripts/repair_desktop_transport_archives.py "${STREAM_DERIVED_DATA_PATH}" --require-relay-policy

typeset -a restream_build_settings=()
if [[ -n "${STREAM_RESTREAM_AUTH_ORIGIN:-}" ]]; then
    restream_build_settings+=("STREAM_RESTREAM_AUTH_ORIGIN=$STREAM_RESTREAM_AUTH_ORIGIN")
fi

print "Building Studio (${STREAM_CONFIGURATION})..."
xcodebuild \
    -project Stream.xcodeproj \
    -scheme Studio \
    -configuration "${STREAM_CONFIGURATION}" \
    -destination "platform=macOS,arch=arm64" \
    -derivedDataPath "${STREAM_DERIVED_DATA_PATH}" \
    -skipPackagePluginValidation \
    -allowProvisioningUpdates \
    ARCHS="arm64" \
    ONLY_ACTIVE_ARCH=YES \
    "${restream_build_settings[@]}" \
    CODE_SIGN_IDENTITY="Apple Development" \
    build

if [[ ! -d "${STREAM_APP_PATH}" ]]; then
    print -u2 "Build succeeded, but ${STREAM_APP_PATH} was not found."
    exit 1
fi

codesign --verify --deep --strict "${STREAM_APP_PATH}"

# Stage a complete bundle on the destination volume before replacing the app.
readonly STREAM_INSTALL_STAGE="$(mktemp -d /Applications/.stream-install.XXXXXX)"
trap 'rm -rf -- "${STREAM_INSTALL_STAGE}"' EXIT
print "Installing Studio at ${STREAM_INSTALL_PATH}..."
ditto "${STREAM_APP_PATH}" "${STREAM_INSTALL_STAGE}/Stream.app"

# Let Studio finish recordings and flush its workspace before relaunching.
running_stream_pids="$(osascript -l JavaScript <<'JS'
ObjC.import('AppKit')
const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier('com.joeblau.StreamMac')
const pids = []
for (let index = 0; index < apps.count; index++) {
    const app = apps.objectAtIndex(index)
    pids.push(app.processIdentifier)
    app.terminate
}
pids.join('\n')
JS
)"
for stream_pid in ${(f)running_stream_pids}; do
    deadline=$((SECONDS + 30))
    while kill -0 "${stream_pid}" 2>/dev/null; do
        if (( SECONDS >= deadline )); then
            print -u2 "Studio is still running. Quit it before installing the new build."
            exit 1
        fi
        sleep 0.2
    done
done

python3 - "${STREAM_INSTALL_STAGE}/Stream.app" "${STREAM_INSTALL_PATH}" <<'PYTHON'
import ctypes
import os
import plistlib
import sys
from pathlib import Path

staged, installed = map(Path, sys.argv[1:])
if installed.is_symlink():
    sys.exit(f"Cannot replace a symbolic link at {installed}")
if installed.exists():
    with (installed / "Contents/Info.plist").open("rb") as info:
        if plistlib.load(info).get("CFBundleIdentifier") != "com.joeblau.StreamMac":
            sys.exit(f"A different application is installed at {installed}")
    # Darwin's RENAME_SWAP exchanges both directories atomically. The exit
    # trap removes the previous bundle only after a successful exchange.
    swap = ctypes.CDLL(None, use_errno=True).renamex_np
    if swap(os.fsencode(staged), os.fsencode(installed), 0x00000002) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(installed))
else:
    staged.rename(installed)
PYTHON

print "Launching ${STREAM_INSTALL_PATH}..."
open "${STREAM_INSTALL_PATH}"
