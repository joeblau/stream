#!/usr/bin/env python3
"""Audit bundle declarations; --require-signed also audits the shipped signatures."""
import argparse
import io
import json
import pathlib
import plistlib
import re
import stat
import subprocess
import tempfile
import zipfile

from desktop_profile_policy import APP_ID, ProfilePolicyError, validate_decoded_profile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("app", type=pathlib.Path)
parser.add_argument("--require-signed", action="store_true", help="Require Developer ID, timestamp, hardened runtime, actual entitlements and matching profile metadata where required")
args = parser.parse_args()
app = args.app
source = pathlib.Path(__file__).resolve().parents[1]
with (source / "StreamMac/StreamMac.entitlements").open("rb") as file:
    entitlements = plistlib.load(file)
required = ["app-sandbox", "device.camera", "device.microphone", "device.audio-input", "network.client", "network.server",
            "files.user-selected.read-write", "files.bookmarks.app-scope"]
for suffix in required:
    assert entitlements.get("com.apple.security." + suffix) is True, suffix
assert not entitlements.get("com.apple.security.get-task-allow"), "Debug entitlement in distribution declaration"
with (app / "Contents/Info.plist").open("rb") as file:
    info = plistlib.load(file)
assert info["CFBundleIdentifier"] == "com.joeblau.StreamMac"
for key in ["NSCameraUsageDescription", "NSMicrophoneUsageDescription"]:
    assert info.get(key), key
executable = app / "Contents/MacOS" / info["CFBundleExecutable"]
assert executable.is_file(), executable
# Xcode's Debug executable can be a trampoline into a neighboring debug dylib.
# Inspect both forms so transport fault injection cannot pass a bundle audit.
for binary in {executable, *(app / "Contents/MacOS").glob("*.dylib")}:
    symbols = subprocess.check_output(["nm", "-gj", str(binary)], text=True, stderr=subprocess.PIPE)
    assert "SGReceiverValidation" not in symbols, "Guest transport fault injection in distribution payload"
metadata = app / "Contents/Resources/Metadata.appintents/extract.actionsdata"
with metadata.open("rb") as file:
    intents = json.load(file)
required_actions = {
    "OpenStreamStudioIntent", "GetStreamStudioStateIntent", "SelectStreamStudioSceneIntent",
    "ApplyStreamStudioStagedSceneIntent", "SetStreamStudioLocalOutputIntent", "SetStreamStudioLayerVisibilityIntent",
}
# The intents act on the one open studio, so there is no profile entity to pick.
required_entities = {"StudioAutomationSceneEntity", "StudioAutomationLayerEntity"}
assert isinstance(intents.get("actions"), dict) and required_actions <= intents["actions"].keys(), "Missing studio App Intents metadata"
assert isinstance(intents.get("entities"), dict) and required_entities <= intents["entities"].keys(), "Missing stable studio automation entity metadata"
stream_deck_plugin_dir = "com.joeblau.stream-studio.sdPlugin"
stream_deck_plugin = app / "Contents/Resources/com.joeblau.stream-studio.streamDeckPlugin"
assert stream_deck_plugin.is_file() and not stream_deck_plugin.is_symlink(), "Missing or non-regular embedded Stream Deck plugin archive"
try:
    plugin_zip = zipfile.ZipFile(stream_deck_plugin)
except zipfile.BadZipFile as error:
    raise AssertionError(f"Invalid embedded Stream Deck plugin ZIP: {error}") from error
with plugin_zip:
    assert plugin_zip.testzip() is None, "Corrupt embedded Stream Deck plugin ZIP"
    plugin_entries = plugin_zip.infolist()
    plugin_names = [entry.filename for entry in plugin_entries]
    assert len(plugin_names) == len(set(plugin_names)), "Duplicate entries in embedded Stream Deck plugin ZIP"
    for entry in plugin_entries:
        name = entry.filename
        assert "\\" not in name, f"Backslash path in embedded Stream Deck plugin ZIP: {name}"
        assert name.startswith(stream_deck_plugin_dir + "/") and ".." not in pathlib.PurePosixPath(name).parts, f"Unsafe path in embedded Stream Deck plugin ZIP: {name}"
        assert not entry.is_dir(), f"Directory entry in regular-file-only Stream Deck plugin ZIP: {name}"
        entry_type = stat.S_IFMT(entry.external_attr >> 16)
        assert entry_type in (0, stat.S_IFREG), f"Non-regular entry in embedded Stream Deck plugin ZIP: {name}"
    manifest_entry = stream_deck_plugin_dir + "/manifest.json"
    assert manifest_entry in plugin_names, "Missing manifest.json in embedded Stream Deck plugin ZIP"
    try:
        plugin_manifest = json.loads(plugin_zip.read(manifest_entry))
    except json.JSONDecodeError as error:
        raise AssertionError(f"Invalid manifest.json in embedded Stream Deck plugin ZIP: {error}") from error
    assert isinstance(plugin_manifest, dict), "Invalid manifest.json object in embedded Stream Deck plugin ZIP"
    assert plugin_manifest.get("UUID") == "com.joeblau.stream-studio", "Unexpected UUID in embedded Stream Deck plugin manifest"
    plugin_profiles = plugin_manifest.get("Profiles")
    assert isinstance(plugin_profiles, list) and len(plugin_profiles) > 0, "Missing Profiles in embedded Stream Deck plugin manifest"
    for profile_entry in plugin_profiles:
        assert isinstance(profile_entry, dict) and isinstance(profile_entry.get("Name"), str) and profile_entry["Name"], "Invalid profile entry in embedded Stream Deck plugin manifest"
        profile_name = profile_entry["Name"]
        assert "\\" not in profile_name and not profile_name.startswith("/") and ".." not in pathlib.PurePosixPath(profile_name).parts, f"Unsafe profile path in embedded Stream Deck plugin manifest: {profile_name}"
        bundled_profile = f"{stream_deck_plugin_dir}/{profile_name}.streamDeckProfile"
        assert bundled_profile in plugin_names, f"Missing referenced Stream Deck profile in plugin ZIP: {bundled_profile}"
        try:
            with zipfile.ZipFile(io.BytesIO(plugin_zip.read(bundled_profile))) as profile_zip:
                assert profile_zip.testzip() is None, f"Corrupt bundled Stream Deck profile ZIP: {bundled_profile}"
        except zipfile.BadZipFile as error:
            raise AssertionError(f"Invalid bundled Stream Deck profile ZIP {bundled_profile}: {error}") from error
assert entitlements.get("com.apple.developer.system-extension.install") is True
camera = app / "Contents/Library/SystemExtensions/com.joeblau.StreamMac.CameraExtension.systemextension"
with (camera / "Contents/Info.plist").open("rb") as file:
    camera_info = plistlib.load(file)
assert camera_info["CFBundleIdentifier"] == "com.joeblau.StreamMac.CameraExtension"
team = info.get("StreamVirtualOutputTeam", "")
assert re.fullmatch(r"[A-Z0-9]{10}", team), "Unexpanded or invalid virtual-output team"
group = team + ".com.joeblau.Stream.VirtualOutputs"
assert info.get("StreamVirtualOutputAppGroup") == group
assert camera_info.get("StreamVirtualOutputTeam") == team
assert camera_info.get("StreamVirtualOutputAppGroup") == group
assert camera_info.get("CMIOExtension", {}).get("CMIOExtensionMachServiceName") == group + ".CameraExtension"
assert (camera / "Contents/MacOS" / camera_info["CFBundleExecutable"]).is_file()
with (source / "StreamCameraExtension/StreamCameraExtension.entitlements").open("rb") as file:
    camera_entitlements = plistlib.load(file)
assert camera_entitlements.get("com.apple.security.app-sandbox") is True
assert camera_entitlements.get("com.apple.security.application-groups") == ["$(DEVELOPMENT_TEAM).com.joeblau.Stream.VirtualOutputs"]
assert "$(DEVELOPMENT_TEAM).com.joeblau.Stream.VirtualOutputs" in entitlements.get("com.apple.security.application-groups", [])
assert not camera_entitlements.get("com.apple.security.get-task-allow")
helper = app / "Contents/Helpers/StreamBrowserAudioHelper.app"
with (helper / "Contents/Info.plist").open("rb") as file:
    helper_info = plistlib.load(file)
assert helper_info["CFBundleIdentifier"] == "com.joeblau.StreamBrowserAudioHelper"
assert (helper / "Contents/MacOS" / helper_info["CFBundleExecutable"]).is_file()
with (source / "BrowserAudioHelper/BrowserAudioHelper.entitlements").open("rb") as file:
    helper_entitlements = plistlib.load(file)
for suffix in ["app-sandbox", "network.client", "network.server"]:
    assert helper_entitlements.get("com.apple.security." + suffix) is True
assert helper_entitlements.get("com.apple.security.application-groups") == ["group.com.joeblau.Stream"]
assert not helper_entitlements.get("com.apple.security.get-task-allow")
if args.require_signed:
    # Checking the source plist alone cannot establish what was signed into an
    # exported archive. Inspect every executable bundle independently as well as
    # verifying the complete nested-code seal.
    subprocess.run(["codesign", "--verify", "--deep", "--strict", "--verbose=2", str(app)], check=True)

    def expanded(value, app_prefix):
        if isinstance(value, str):
            return value.replace("$(DEVELOPMENT_TEAM)", team).replace("$(AppIdentifierPrefix)", app_prefix)
        if isinstance(value, list):
            return [expanded(item, app_prefix) for item in value]
        return value

    for bundle, declared in [(app, entitlements), (camera, camera_entitlements), (helper, helper_entitlements)]:
        actual = plistlib.loads(subprocess.check_output(
            ["codesign", "--display", "--entitlements", ":-", str(bundle)], stderr=subprocess.PIPE))
        with (bundle / "Contents/Info.plist").open("rb") as file:
            bundle_identifier = plistlib.load(file)["CFBundleIdentifier"]
        # Historical App ID prefixes can differ from the signing Team ID.
        # Validate the emitted identifier against the profile below rather than
        # incorrectly forcing TeamIdentifier into $(AppIdentifierPrefix).
        app_prefix = ""
        if "$(AppIdentifierPrefix)" in repr(declared):
            signed_id = actual.get(APP_ID)
            suffix = "." + bundle_identifier
            assert isinstance(signed_id, str) and signed_id.endswith(suffix), f"Signed application identifier mismatch in {bundle}"
            prefix = signed_id[:-len(suffix)]
            assert re.fullmatch(r"[A-Z0-9]{10}", prefix), f"Invalid signed App ID prefix in {bundle}"
            app_prefix = prefix + "."
        assert not actual.get("com.apple.security.get-task-allow"), f"Debug entitlement in {bundle}"
        for key, value in declared.items():
            assert actual.get(key) == expanded(value, app_prefix), f"Signed entitlement mismatch in {bundle}: {key}"
        signature = subprocess.run(["codesign", "--display", "--verbose=4", str(bundle)],
                                   check=True, capture_output=True, text=True).stderr
        assert f"TeamIdentifier={team}" in signature, f"Signing team mismatch in {bundle}"
        assert re.search(r"^Authority=Developer ID Application:", signature, re.MULTILINE), f"Developer ID missing in {bundle}"
        assert re.search(r"^CodeDirectory .*flags=.*\bruntime\b", signature, re.MULTILINE), f"Hardened runtime missing in {bundle}"
        assert re.search(r"^Timestamp=.+", signature, re.MULTILINE), f"Secure timestamp missing in {bundle}"
        profile_path = bundle / "Contents/embedded.provisionprofile"
        profile = None
        leaf_certificate = None
        if profile_path.exists() or profile_path.is_symlink():
            assert profile_path.is_file() and not profile_path.is_symlink(), f"Embedded profile is not a regular file in {bundle}"
            assert profile_path.stat().st_size <= 8 * 1024 * 1024, f"Embedded profile exceeds audit limit in {bundle}"
            decoded = subprocess.check_output(["security", "cms", "-D", "-i", str(profile_path)], stderr=subprocess.PIPE)
            assert len(decoded) <= 16 * 1024 * 1024, f"Decoded profile exceeds audit limit in {bundle}"
            profile = plistlib.loads(decoded)
            # Extract only the public leaf from this bundle's signature. This
            # neither reads signing keys nor exports any Keychain identity.
            with tempfile.TemporaryDirectory(prefix="stream-profile-certificate-") as directory:
                certificate_prefix = str(pathlib.Path(directory) / "certificate")
                subprocess.run(["codesign", "--display", "--extract-certificates", certificate_prefix, str(bundle)],
                               check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                leaf_certificate = pathlib.Path(certificate_prefix + "0").read_bytes()
        try:
            validate_decoded_profile(profile, bundle_identifier=bundle_identifier,
                                     team=team, actual=actual, leaf_certificate=leaf_certificate)
        except ProfilePolicyError as error:
            raise SystemExit(f"Provisioning profile metadata audit failed in {bundle}: {error}") from error
architectures = subprocess.check_output(["lipo", "-archs", str(executable)], text=True).strip()
assert architectures.split() == ["arm64"], f"Expected Apple Silicon arm64-only executable, got: {architectures}"
for nested_label, nested_binary in [
    ("camera extension", camera / "Contents/MacOS" / camera_info["CFBundleExecutable"]),
    ("browser helper", helper / "Contents/MacOS" / helper_info["CFBundleExecutable"]),
]:
    nested_archs = subprocess.check_output(["lipo", "-archs", str(nested_binary)], text=True).strip()
    assert nested_archs.split() == ["arm64"], f"Expected Apple Silicon arm64-only {nested_label}, got: {nested_archs}"
print("Desktop bundle and sandbox declarations validated:", architectures)
print("Guest transport validation hooks are absent from the executable payload.")
print("All six studio App Intents and both stable-target entities are present in extracted bundle metadata.")
print("Embedded Stream Deck plugin archive, manifest and bundled starter profiles validated.")
print("Embedded CMIO camera, matching team/App Group namespace and sandbox declarations validated.")
print("Embedded browser helper and sandbox declarations validated; production audio route remains gated.")
if args.require_signed:
    print("Developer ID, secure timestamps, hardened runtime, and embedded signed entitlements validated.")
    print("Embedded provisioning-profile metadata matches actual signing certificates, identifiers and documented claims where required.")
    print("Decoded metadata checks do not establish Apple CMS/DER profile trust or runtime entitlement acceptance.")
    print("Notarization and Gatekeeper acceptance require the release workflow's subsequent checks.")
else:
    print("Developer ID signature, hardened runtime and notarization require the release workflow.")
