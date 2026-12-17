import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace
from unittest.mock import patch

import package_standalone_mac as dmg


@unittest.skipUnless(sys.platform == "darwin", "Uses macOS disk image tools")
class StandalonePackagingTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.app = self.root / "Private Export" / "AtelierFrancais-Direct.app"
        self.output = self.root / "Private Output"
        self.args = SimpleNamespace(app=self.app, output=self.output, team_id="TEST123456",
                                    bundle_id="org.example.atelier", container="iCloud.org.example.atelier",
                                    version="1.2.3", build="7")
        self.info = {
            "CFBundlePackageType": "APPL", "CFBundleSupportedPlatforms": ["MacOSX"],
            "CFBundleIdentifier": self.args.bundle_id, "CFBundleShortVersionString": self.args.version,
            "CFBundleVersion": self.args.build, "CFBundleExecutable": "AtelierFrancais-Direct",
            "AtelierCloudEnabled": "YES", "AtelierCloudContainer": self.args.container,
        }
        self.entitlements = {
            dmg.APP_ID: f"{self.args.team_id}.{self.args.bundle_id}", dmg.TEAM_ID: self.args.team_id,
            dmg.CLOUD_IDS: [self.args.container], dmg.CLOUD_ENV: "Production", dmg.CLOUD_SERVICES: ["CloudKit"],
            **dict.fromkeys(dmg.SANDBOX_GRANTS, True),
        }
        self.profile = {
            "ProvisionsAllDevices": True, "TeamIdentifier": [self.args.team_id],
            "ExpirationDate": datetime.now(timezone.utc) + timedelta(days=2),
            "Entitlements": {**self.entitlements, dmg.CLOUD_ENV: ["Development", "Production"]},
        }
        self.architectures = "arm64 x86_64"
        self.slice_entitlement_overrides = {}
        self.platform = "MACOS"
        self.signature = "CodeDirectory flags=0x10000(runtime)\nTimestamp=Jan 1, 2026 at 12:00:00 PM\n"
        self.asserted_requirements = []
        self.detached = False
        self.requirement_rejected = False
        (self.app / "Contents/MacOS").mkdir(parents=True)
        executable = self.app / "Contents/MacOS/AtelierFrancais-Direct"
        executable.write_bytes(b"Not an executable, only test data")
        executable.chmod(0o755)
        (self.app / "Contents/embedded.provisionprofile").write_bytes(b"Not a profile, only test data")
        self.write_info()
        for name in dmg.RESOURCES:
            path = self.app / "Contents/Resources" / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("synthetic resource", encoding="utf-8")
        self.real_run = dmg.run

    def write_info(self):
        (self.app / "Contents/Info.plist").write_bytes(plistlib.dumps(self.info))

    def tools(self, *argv):
        tool = Path(argv[0]).name
        stdout, stderr = b"", b""
        if tool == "xcrun":
            stdout = (self.architectures if argv[1] == "lipo" else f" platform {self.platform}\n").encode()
        elif tool == "security":
            stdout = plistlib.dumps(self.profile)
        elif tool == "codesign":
            if "-R" in argv:
                self.asserted_requirements.append(argv[argv.index("-R") + 1])
                if self.requirement_rejected:
                    raise dmg.PackagingError("Developer ID requirement rejected by fixture.")
            if "--entitlements" in argv:
                arch = argv[argv.index("--architecture") + 1]
                stdout = plistlib.dumps({**self.entitlements, **self.slice_entitlement_overrides.get(arch, {})})
            elif "--display" in argv:
                stderr = self.signature.encode()
        else:
            result = self.real_run(*argv)
            if tool == "hdiutil" and argv[1] == "detach":
                self.detached = True
            return result
        return subprocess.CompletedProcess(argv, 0, stdout, stderr)

    def test_real_image_round_trip_preserves_export_and_requires_fresh_output(self):
        before = dmg.manifest(self.app)
        self.entitlements[dmg.KEYCHAIN_GROUPS] = [self.entitlements[dmg.APP_ID]]
        original_mask = os.umask(0o077)
        try:
            with patch.object(dmg, "run", side_effect=self.tools):
                image = dmg.package(self.args)
                with self.assertRaisesRegex(dmg.PackagingError, "already exists"):
                    dmg.package(self.args)
        finally:
            os.umask(original_mask)
        self.assertEqual(dmg.manifest(self.app), before)
        self.assertTrue(self.detached)
        self.assertEqual(image.name, "AtelierFrancais-Direct-1.2.3-7-UNNOTARIZED.dmg")
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o700)
        self.assertEqual({p.name for p in self.output.iterdir()}, {image.name, "packaging-receipt.json"})
        receipt = json.loads((self.output / "packaging-receipt.json").read_text())
        self.assertEqual(receipt["imageSHA256"], dmg.sha256(image))
        self.assertEqual(receipt["installedAppName"], "AtelierFrancais-Direct.app")
        self.assertEqual(len(self.asserted_requirements), 1)
        self.assertIn("1.2.840.113635.100.6.1.13", self.asserted_requirements[0])
        self.assertIn('subject.OU] = "TEST123456"', self.asserted_requirements[0])

    def test_wrong_export_is_rejected_before_creating_an_output(self):
        original = (self.info.copy(), self.profile.copy(), self.entitlements.copy(),
                    self.signature, self.architectures, self.platform)
        cases = [
            ("CFBundleIdentifier", "org.example.other", "bundle ID"),
            ("CFBundleVersion", "8", "version/build"),
            ("CFBundleExecutable", "AtelierFrancais", "direct-distribution executable"),
            ("AtelierCloudEnabled", "NO", "guest-only fallback"),
            ("CFBundleSupportedPlatforms", ["iPhoneOS"], "native macOS"),
            ("profile", {"ProvisionsAllDevices": False}, "all-device"),
            ("profile", {"ExpirationDate": datetime.now(timezone.utc) - timedelta(days=1)}, "unexpired"),
            ("profile", {"Entitlements": {**self.entitlements, dmg.CLOUD_IDS: "iCloud.org.example.atelier.other"}},
             "explicit App ID and Production CloudKit"),
            ("grants", {dmg.CLOUD_ENV: "Development"}, "standalone entitlements"),
            ("grants", {dmg.KEYCHAIN_GROUPS: ["TEST123456.org.example.other"]}, "other than its own App ID"),
            ("grants", {dmg.KEYCHAIN_GROUPS: [self.entitlements[dmg.APP_ID], "TEST123456.org.example.other"]},
             "other than its own App ID"),
            ("grants", {dmg.DISABLED_GRANTS[0]: True}, "debugging"),
            ("signature", "CodeDirectory flags=0x10000(runtime)\n", "secure timestamp"),
            ("signature", "CodeDirectory flags=0x0(none)\nTimestamp=Jan 1, 2026\n", "hardened runtime"),
            ("architectures", "arm64", "universal"),
            ("platform", "MACCATALYST", "not native macOS"),
            ("requirement_rejected", True, "Developer ID requirement"),
        ]
        with patch.object(dmg, "run", side_effect=self.tools):
            for key, value, expected in cases:
                with self.subTest(key=key, value=value):
                    self.info, self.profile, self.entitlements = (p.copy() for p in original[:3])
                    self.signature, self.architectures, self.platform = original[3:]
                    if key == "profile":
                        self.profile.update(value)
                    elif key == "grants":
                        self.entitlements.update(value)
                    elif key in self.info:
                        self.info[key] = value
                    else:
                        setattr(self, key, value)
                    self.write_info()
                    with self.assertRaisesRegex(dmg.PackagingError, expected):
                        dmg.package(self.args)
                    self.assertFalse(self.output.exists())
            self.args.app = self.app.with_name("AtelierFrancais.app")
            self.app.rename(self.args.app)
            with self.assertRaisesRegex(dmg.PackagingError, "exported AtelierFrancais-Direct.app"):
                dmg.package(self.args)

    def test_profile_service_allowance_accepts_only_cloudkit_list_or_exact_scalar_wildcard(self):
        manifest = dmg.manifest(self.app)
        allowed = self.profile["Entitlements"]
        with patch.object(dmg, "run", side_effect=self.tools):
            for value in (["CloudKit"], ["CloudDocuments", "CloudKit"], "*"):
                with self.subTest(value=value):
                    allowed[dmg.CLOUD_SERVICES] = value
                    self.assertEqual(dmg.verify_bundle(self.app, manifest, self.args),
                                     self.app / "Contents/MacOS/AtelierFrancais-Direct")
            for value in ("CloudKit", " *", "* ", "Cloud*", "**", ["*"], ["CloudDocuments"], True):
                with self.subTest(invalid=value):
                    allowed[dmg.CLOUD_SERVICES] = value
                    with self.assertRaisesRegex(dmg.PackagingError, "explicit App ID and Production CloudKit"):
                        dmg.verify_bundle(self.app, manifest, self.args)

    def test_profile_wildcard_does_not_relax_either_signed_slice(self):
        self.profile["Entitlements"][dmg.CLOUD_SERVICES] = "*"
        manifest = dmg.manifest(self.app)
        for arch in ("arm64", "x86_64"):
            for grant, value in ((dmg.CLOUD_SERVICES, "*"), (dmg.CLOUD_SERVICES, ["*"]),
                                 (dmg.CLOUD_SERVICES, ["CloudKit", "CloudDocuments"]),
                                 (dmg.CLOUD_ENV, "Development"),
                                 (dmg.CLOUD_IDS, [self.args.container, "iCloud.org.example.other"]),
                                 (dmg.APP_ID, "TEST123456.org.example.other"),
                                 (dmg.TEAM_ID, "OTHER12345")):
                with self.subTest(arch=arch, grant=grant, value=value):
                    self.slice_entitlement_overrides = {arch: {grant: value}}
                    with patch.object(dmg, "run", side_effect=self.tools):
                        with self.assertRaisesRegex(dmg.PackagingError, f"The {arch} signature"):
                            dmg.verify_bundle(self.app, manifest, self.args)

    def test_unapproved_recording_and_private_modes_are_rejected(self):
        with patch.object(dmg, "run", side_effect=self.tools):
            recording = self.app / "Contents/Resources/not-approved.MP3"
            recording.write_bytes(b"synthetic recording bytes")
            with self.assertRaisesRegex(dmg.PackagingError, "Unapproved recording"):
                dmg.package(self.args)
            recording.unlink()
            unlisted = self.app / "Contents/Resources/unlisted.data"
            unlisted.write_bytes(b"synthetic unlisted bytes")
            with self.assertRaisesRegex(dmg.PackagingError, "approved app-only inventory"):
                dmg.package(self.args)
            unlisted.unlink()
            (self.app / "Contents/Resources/course.json").chmod(0o600)
            with self.assertRaisesRegex(dmg.PackagingError, "not readable"):
                dmg.package(self.args)
        self.assertFalse(self.output.exists())

    def test_wrong_applications_link_detaches_even_on_failure(self):
        payload = self.root / "wrong-layout"
        payload.mkdir()
        self.real_run("/usr/bin/ditto", self.app, payload / dmg.APP_NAME)
        (payload / "Applications").symlink_to("/Users")
        image = self.root / "bad.dmg"
        self.real_run("/usr/bin/hdiutil", "create", "-srcfolder", payload, "-format", "UDZO", "-nospotlight", image)
        mount = self.root / "mount"
        with patch.object(dmg, "run", side_effect=self.tools):
            with self.assertRaisesRegex(dmg.PackagingError, "link to /Applications"):
                dmg.verify_image(image, mount, dmg.manifest(self.app))
        self.assertTrue(self.detached)
        self.assertFalse(os.path.ismount(mount))

    def test_detach_failure_keeps_mountpoint_and_preserves_diagnostics(self):
        mount = self.output / ".staging" / "mount"

        def fail_to_detach(*argv):
            if argv[1] == "detach":
                raise dmg.PackagingError("Synthetic detach failure")
            return self.tools(*argv)

        def eject_fixture():
            if os.path.ismount(mount):
                self.real_run("/usr/bin/hdiutil", "detach", mount)

        self.addCleanup(eject_fixture)
        with patch.object(dmg, "run", side_effect=fail_to_detach):
            with self.assertRaisesRegex(dmg.PackagingError, "Synthetic detach failure"):
                dmg.package(self.args)
        self.assertTrue(os.path.ismount(mount))
        self.assertTrue((mount / "AtelierFrancais-Direct.app").is_dir())
        self.assertEqual({path.name for path in self.output.iterdir()}, {".staging"})


if __name__ == "__main__":
    unittest.main()
