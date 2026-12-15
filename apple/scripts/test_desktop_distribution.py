#!/usr/bin/env python3
"""Deterministic bundle/signature fixtures for the distribution audit, not signing qualification."""
import io
import json
import os
import pathlib
import plistlib
import stat
import subprocess
import sys
import tempfile
import unittest
import zipfile
from datetime import datetime, timedelta, timezone

SOURCE = pathlib.Path(__file__).resolve().parents[1]
TEAM = "K78G42H4U2"
GROUP = TEAM + ".com.joeblau.Stream.VirtualOutputs"
LEAF = b"synthetic-public-leaf-certificate"


class DistributionAuditTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="stream-distribution-")
        self.addCleanup(self.temporary.cleanup)
        self.root = pathlib.Path(self.temporary.name)
        self.app = self.root / "Stream.app"
        self.bundle(self.app, "com.joeblau.StreamMac", "Stream", {
            "NSCameraUsageDescription": "Camera", "NSMicrophoneUsageDescription": "Audio",
            "StreamVirtualOutputTeam": TEAM, "StreamVirtualOutputAppGroup": GROUP})
        self.bundle(self.app / "Contents/Library/SystemExtensions/com.joeblau.StreamMac.CameraExtension.systemextension",
                    "com.joeblau.StreamMac.CameraExtension", "CameraExtension", {
                        "StreamVirtualOutputTeam": TEAM, "StreamVirtualOutputAppGroup": GROUP,
                        "CMIOExtension": {"CMIOExtensionMachServiceName": GROUP + ".CameraExtension"}})
        self.bundle(self.app / "Contents/Helpers/StreamBrowserAudioHelper.app",
                    "com.joeblau.StreamBrowserAudioHelper", "BrowserHelper", {})
        self.helper = self.app / "Contents/Helpers/StreamBrowserAudioHelper.app"
        self.camera = self.app / "Contents/Library/SystemExtensions/com.joeblau.StreamMac.CameraExtension.systemextension"
        # Synthetic decoded metadata only: no Apple signature or CMS evidence.
        # The TEAM-only camera deliberately has no embedded profile.
        self.profile(self.app, "com.joeblau.StreamMac")
        self.profile(self.helper, "com.joeblau.StreamBrowserAudioHelper")
        metadata = self.app / "Contents/Resources/Metadata.appintents/extract.actionsdata"
        metadata.parent.mkdir(parents=True)
        metadata.write_text(json.dumps({
            "actions": dict.fromkeys([
                "OpenStreamStudioIntent", "GetStreamStudioStateIntent", "SelectStreamStudioSceneIntent",
                "ApplyStreamStudioStagedSceneIntent", "SetStreamStudioLocalOutputIntent",
                "SetStreamStudioLayerVisibilityIntent"], {}),
            "entities": dict.fromkeys([
                "StudioAutomationSceneEntity", "StudioAutomationLayerEntity"], {})}))
        self.write_stream_deck_plugin()
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        lipo = bin_dir / "lipo"
        lipo.write_text("#!/bin/sh\ncase \"$STREAM_FIXTURE_FAULT\" in\n"
                        "  x86_64) printf 'x86_64\\n' ;;\n"
                        "  universal) printf 'arm64 x86_64\\n' ;;\n"
                        "  *) printf 'arm64\\n' ;;\nesac\n")
        lipo.chmod(0o755)
        # Signature fixtures use empty payloads; model only their symbol output.
        # The actual built bundle is independently checked with the real nm.
        nm = bin_dir / "nm"
        nm.write_text("#!/bin/sh\ncase \"$STREAM_FIXTURE_FAULT:$2\" in\n"
                      "  injection:*|dylib:*.dylib) printf '_SGReceiverValidationFixture\\n' ;;\nesac\n")
        nm.chmod(0o755)
        codesign = bin_dir / "codesign"
        codesign.write_text("#!" + sys.executable + "\n" + '''
import os, pathlib, plistlib, sys
args = sys.argv[1:]
if "--verify" in args:
    raise SystemExit(0)
bundle = pathlib.Path(args[-1])
role = "camera" if bundle.suffix == ".systemextension" else "helper" if bundle.name == "StreamBrowserAudioHelper.app" else "host"
paths = {"host": "StreamMac/StreamMac.entitlements", "camera": "StreamCameraExtension/StreamCameraExtension.entitlements", "helper": "BrowserAudioHelper/BrowserAudioHelper.entitlements"}
fault = os.environ.get("STREAM_FIXTURE_FAULT", "")
if "--entitlements" in args:
    content = (pathlib.Path(os.environ["STREAM_FIXTURE_SOURCE"]) / paths[role]).read_bytes()
    prefix = os.environ.get("STREAM_FIXTURE_PREFIX", "K78G42H4U2")
    content = content.replace(b"$(DEVELOPMENT_TEAM)", b"K78G42H4U2").replace(b"$(AppIdentifierPrefix)", (prefix + ".").encode())
    values = plistlib.loads(content)
    identifier = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())["CFBundleIdentifier"]
    values["com.apple.application-identifier"] = prefix + "." + identifier
    values["com.apple.developer.team-identifier"] = "K78G42H4U2"
    if fault == "entitlement" and role == "host": values["com.apple.security.network.server"] = False
    if fault == "debug" and role == "helper": values["com.apple.security.get-task-allow"] = True
    sys.stdout.buffer.write(plistlib.dumps(values))
elif "--extract-certificates" in args:
    prefix = args[args.index("--extract-certificates") + 1]
    pathlib.Path(prefix + "0").write_bytes(b"synthetic-public-leaf-certificate")
else:
    team = "AAAAAAAAAA" if fault == "team" and role == "helper" else "K78G42H4U2"
    authority = "Apple Development: Fixture" if fault == "authority" else "Developer ID Application: Fixture"
    runtime = "0x0(none)" if fault == "runtime" and role == "camera" else "0x10000(runtime)"
    print(f"CodeDirectory v=20500 size=100 flags={runtime} hashes=1+7 location=embedded", file=sys.stderr)
    print(f"Authority={authority}\\nTeamIdentifier={team}", file=sys.stderr)
    if fault != "timestamp": print("Timestamp=Oct 21, 2026 at 12:00:00", file=sys.stderr)
''')
        codesign.chmod(0o755)
        security = bin_dir / "security"
        security.write_text("#!" + sys.executable + "\n" + '''
# Test-only stand-in for decoding owned synthetic metadata, not CMS validation.
import pathlib, sys
assert sys.argv[1:4] == ["cms", "-D", "-i"] and len(sys.argv) == 5
sys.stdout.buffer.write(pathlib.Path(sys.argv[4]).read_bytes())
''')
        security.chmod(0o755)
        self.env = dict(os.environ, PATH=str(bin_dir) + os.pathsep + os.environ["PATH"], STREAM_FIXTURE_SOURCE=str(SOURCE))

    def bundle(self, path, identifier, executable, extra):
        (path / "Contents/MacOS").mkdir(parents=True)
        (path / "Contents/MacOS" / executable).touch()
        (path / "Contents/Info.plist").write_bytes(plistlib.dumps(dict(
            CFBundleIdentifier=identifier, CFBundleExecutable=executable, **extra)))

    def valid_profile_bytes(self):
        buffer = io.BytesIO()
        with zipfile.ZipFile(buffer, "w", compression=zipfile.ZIP_STORED) as archive:
            archive.writestr("00000000-0000-0000-0000-000000000001.sdProfile/manifest.json", "{}")
        return buffer.getvalue()

    def write_stream_deck_plugin(self, manifest=None, profiles=None, extra_entries=None, raw_bytes=None):
        path = self.app / "Contents/Resources/com.joeblau.stream-studio.streamDeckPlugin"
        path.parent.mkdir(parents=True, exist_ok=True)
        if path.exists() or path.is_symlink():
            path.unlink()
        if raw_bytes is not None:
            path.write_bytes(raw_bytes)
            return path
        plugin_dir = "com.joeblau.stream-studio.sdPlugin"
        if manifest is None:
            manifest = {
                "UUID": "com.joeblau.stream-studio",
                "Profiles": [
                    {"Name": "profiles/stream-15-key", "DeviceType": 0},
                    {"Name": "profiles/record-15-key", "DeviceType": 0},
                    {"Name": "profiles/interview-15-key", "DeviceType": 0},
                ],
            }
        if profiles is None:
            profile_payload = self.valid_profile_bytes()
            profiles = {
                "profiles/stream-15-key.streamDeckProfile": profile_payload,
                "profiles/record-15-key.streamDeckProfile": profile_payload,
                "profiles/interview-15-key.streamDeckProfile": profile_payload,
            }
        with zipfile.ZipFile(path, "w") as archive:
            if manifest is not False:
                manifest_bytes = manifest if isinstance(manifest, bytes) else json.dumps(manifest).encode("utf-8")
                info = zipfile.ZipInfo(f"{plugin_dir}/manifest.json")
                info.create_system = 3
                info.external_attr = (stat.S_IFREG | 0o644) << 16
                archive.writestr(info, manifest_bytes)
            for rel, data in profiles.items():
                info = zipfile.ZipInfo(f"{plugin_dir}/{rel}")
                info.create_system = 3
                info.external_attr = (stat.S_IFREG | 0o644) << 16
                archive.writestr(info, data)
            for name, kind, data in (extra_entries or []):
                info = zipfile.ZipInfo(name)
                info.create_system = 3
                info.external_attr = (kind | 0o644) << 16
                archive.writestr(info, data)
        return path

    def profile(self, bundle, identifier, prefix=TEAM):
        now = datetime.now(timezone.utc).replace(tzinfo=None)
        values = {"Platform": ["OSX"], "TeamIdentifier": [TEAM], "ApplicationIdentifierPrefix": [prefix],
                  "DeveloperCertificates": [LEAF], "CreationDate": now - timedelta(days=1),
                  "ExpirationDate": now + timedelta(days=1), "Entitlements": {
                      "com.apple.application-identifier": prefix + "." + identifier,
                      "com.apple.developer.team-identifier": TEAM,
                      "com.apple.developer.system-extension.install": True,
                      "com.apple.security.application-groups": ["group.com.joeblau.Stream", TEAM + ".*"],
                      "keychain-access-groups": [prefix + ".*"]}}
        (bundle / "Contents/embedded.provisionprofile").write_bytes(plistlib.dumps(values))

    def audit(self, fault="", signed=True):
        command = [sys.executable, str(SOURCE / "scripts/validate_desktop_distribution.py"), str(self.app)]
        if signed:
            command.append("--require-signed")
        return subprocess.run(command, env=dict(self.env, STREAM_FIXTURE_FAULT=fault), capture_output=True, text=True)

    def test_signed_bundle_contract(self):
        result = self.audit()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("embedded signed entitlements validated", result.stdout)
        self.assertIn("provisioning-profile metadata matches", result.stdout)
        self.assertIn("Embedded Stream Deck plugin archive, manifest and bundled starter profiles validated.", result.stdout)
        self.assertFalse((self.camera / "Contents/embedded.provisionprofile").exists())

    def test_historical_non_team_app_prefix(self):
        self.env["STREAM_FIXTURE_PREFIX"] = "OLDPREFIX1"
        self.profile(self.app, "com.joeblau.StreamMac", prefix="OLDPREFIX1")
        self.profile(self.helper, "com.joeblau.StreamBrowserAudioHelper", prefix="OLDPREFIX1")
        result = self.audit()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_actual_restricted_and_registered_claims_require_matching_profiles(self):
        for bundle in [self.app, self.helper]:
            with self.subTest(bundle=bundle):
                path = bundle / "Contents/embedded.provisionprofile"
                original = path.read_bytes()
                path.unlink()
                result = self.audit()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Missing embedded provisioning profile", result.stderr)
                path.write_bytes(original)

    def test_embedded_profile_certificate_and_claim_mismatches(self):
        path = self.app / "Contents/embedded.provisionprofile"
        original = path.read_bytes()
        for key, value, message in [
            ("DeveloperCertificates", [b"different-public-leaf-same-team"], "leaf certificate"),
            ("Platform", ["iOS"], "not for macOS"),
            ("TeamIdentifier", ["AAAAAAAAAA"], "team mismatch"),
            ("ApplicationIdentifierPrefix", ["OLDPREFIX1"], "prefix mismatch"),
        ]:
            with self.subTest(key=key):
                profile = plistlib.loads(original)
                profile[key] = value
                path.write_bytes(plistlib.dumps(profile))
                result = self.audit()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
        path.write_bytes(original)
        profile = plistlib.loads(original)
        profile["Entitlements"]["com.apple.developer.system-extension.install"] = False
        path.write_bytes(plistlib.dumps(profile))
        result = self.audit()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not authorize system-extension installation", result.stderr)

    def test_optional_camera_profile_must_match_actual_identity(self):
        self.profile(self.camera, "com.other.CameraExtension")
        result = self.audit()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("application identifier mismatch", result.stderr)

    def test_rejects_each_signature_gate(self):
        for fault, message in [("entitlement", "Signed entitlement mismatch"), ("debug", "Debug entitlement"),
                               ("team", "Signing team mismatch"), ("authority", "Developer ID missing"),
                               ("runtime", "Hardened runtime missing"), ("timestamp", "Secure timestamp missing")]:
            with self.subTest(fault=fault):
                result = self.audit(fault)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)

    def test_unsigned_ci_audit_remains_available(self):
        (self.app / "Contents/embedded.provisionprofile").unlink()
        (self.helper / "Contents/embedded.provisionprofile").unlink()
        result = self.audit("authority", signed=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("require the release workflow", result.stdout)

    def test_rejects_x86_64_and_universal_slices(self):
        for fault in ["x86_64", "universal"]:
            with self.subTest(fault=fault):
                result = self.audit(fault, signed=False)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Expected Apple Silicon arm64-only executable", result.stderr)

    def test_rejects_transport_hooks_in_executable_and_debug_dylib(self):
        (self.app / "Contents/MacOS/Stream.debug.dylib").touch()
        for fault in ["injection", "dylib"]:
            with self.subTest(fault=fault):
                result = self.audit(fault, signed=False)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Guest transport fault injection", result.stderr)

    def test_rejects_missing_automation_action(self):
        metadata = self.app / "Contents/Resources/Metadata.appintents/extract.actionsdata"
        values = json.loads(metadata.read_text())
        del values["actions"]["SelectStreamStudioSceneIntent"]
        metadata.write_text(json.dumps(values))
        result = self.audit(signed=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Missing studio App Intents metadata", result.stderr)

    def test_rejects_missing_symlink_or_corrupt_stream_deck_plugin(self):
        plugin = self.app / "Contents/Resources/com.joeblau.stream-studio.streamDeckPlugin"
        plugin.unlink()
        result = self.audit(signed=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Missing or non-regular embedded Stream Deck plugin archive", result.stderr)

        target = self.root / "external.streamDeckPlugin"
        target.write_bytes(b"not a zip")
        plugin.symlink_to(target)
        result = self.audit(signed=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Missing or non-regular embedded Stream Deck plugin archive", result.stderr)

        self.write_stream_deck_plugin(raw_bytes=b"not a valid zip")
        result = self.audit(signed=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Invalid embedded Stream Deck plugin ZIP", result.stderr)

    def test_rejects_unsafe_entries_in_stream_deck_plugin_zip(self):
        cases = [
            ("symlink", ("com.joeblau.stream-studio.sdPlugin/link", stat.S_IFLNK, b"manifest.json"), "Non-regular entry"),
            ("fifo", ("com.joeblau.stream-studio.sdPlugin/pipe", stat.S_IFIFO, b""), "Non-regular entry"),
            ("directory", ("com.joeblau.stream-studio.sdPlugin/imgs/", stat.S_IFDIR, b""), "Directory entry"),
            ("traversal", ("com.joeblau.stream-studio.sdPlugin/../escape.txt", stat.S_IFREG, b"x"), "Unsafe path"),
            ("backslash", ("com.joeblau.stream-studio.sdPlugin/imgs\\icon.svg", stat.S_IFREG, b"x"), "Backslash path"),
            ("outside_root", ("other.sdPlugin/manifest.json", stat.S_IFREG, b"{}"), "Unsafe path"),
        ]
        for label, extra, message in cases:
            with self.subTest(case=label):
                self.write_stream_deck_plugin(extra_entries=[extra])
                result = self.audit(signed=False)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)

    def test_rejects_invalid_stream_deck_manifest_and_missing_profiles(self):
        self.write_stream_deck_plugin(manifest=False)
        result = self.audit(signed=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Missing manifest.json in embedded Stream Deck plugin ZIP", result.stderr)

        self.write_stream_deck_plugin(manifest=b"{invalid json")
        result = self.audit(signed=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Invalid manifest.json in embedded Stream Deck plugin ZIP", result.stderr)

        self.write_stream_deck_plugin(manifest={"UUID": "com.joeblau.stream-studio", "Profiles": []})
        result = self.audit(signed=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Missing Profiles in embedded Stream Deck plugin manifest", result.stderr)

        self.write_stream_deck_plugin(profiles={"profiles/stream-15-key.streamDeckProfile": self.valid_profile_bytes()})
        result = self.audit(signed=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Missing referenced Stream Deck profile in plugin ZIP", result.stderr)

        self.write_stream_deck_plugin(profiles={
            "profiles/stream-15-key.streamDeckProfile": b"not a zip",
            "profiles/record-15-key.streamDeckProfile": self.valid_profile_bytes(),
            "profiles/interview-15-key.streamDeckProfile": self.valid_profile_bytes(),
        })
        result = self.audit(signed=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Invalid bundled Stream Deck profile ZIP", result.stderr)


if __name__ == "__main__":
    unittest.main()
