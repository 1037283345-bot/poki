import hashlib
import plistlib
import tempfile
import unittest
from pathlib import Path
from zipfile import ZipFile

from altstore import source


class SourceTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.ipa = Path(directory.name) / "Poki-external-1.2.3-42.ipa"
        self.release = dict(tag_name="app-1.2.3-beta.2", draft=False, prerelease=True,
                            published_at="2026-01-01T00:00:00Z")
        self.package()

    def package(self, widget="nz.zheha.poki.widgets", tunnel=False, version="1.2.3", build="42", widget_build="42"):
        app = dict(CFBundleIdentifier="nz.zheha.poki", CFBundleShortVersionString=version,
                   CFBundleVersion=build, MinimumOSVersion="18.0", NSCameraUsageDescription="Scan")
        with ZipFile(self.ipa, "w") as z:
            z.writestr("Payload/Poki.app/Info.plist", plistlib.dumps(app))
            app.update(CFBundleIdentifier=widget, CFBundleVersion=widget_build, NSMicrophoneUsageDescription="Record")
            z.writestr("Payload/Poki.app/PlugIns/PokiWidgets.appex/Info.plist", plistlib.dumps(app))
            if tunnel:
                z.writestr("Payload/Poki.app/PlugIns/Tunnel.appex/Info.plist", plistlib.dumps(app))
        self.release["assets"] = [dict(name=self.ipa.name, size=self.ipa.stat().st_size,
                                       digest="sha256:" + hashlib.sha256(self.ipa.read_bytes()).hexdigest())]

    def test_classic_metadata(self):
        app = source(self.release, self.ipa)["apps"][0]
        self.assertNotIn("marketplaceID", app)
        version = app["versions"][0]
        self.assertEqual((version["version"], version["buildVersion"]), ("1.2.3", "42"))
        self.assertTrue(version["downloadURL"].endswith("/app-1.2.3-beta.2/" + self.ipa.name))
        self.assertEqual(app["appPermissions"]["privacy"],
                         {"NSCameraUsageDescription": "Scan", "NSMicrophoneUsageDescription": "Record"})

    def test_reject_unpublished_or_wrong_release(self):
        for change in [dict(draft=True), dict(tag_name="app-1.2.3"), dict(tag_name="app-1.3.0-beta.1"),
                       dict(assets=self.release["assets"] * 2)]:
            with self.assertRaises(ValueError):
                source(self.release | change, self.ipa)

    def test_reject_changed_download(self):
        self.release["assets"][0]["digest"] = "sha256:" + "0" * 64
        with self.assertRaisesRegex(ValueError, "checksum"):
            source(self.release, self.ipa)

    def test_reject_internal_mismatch_even_with_correct_size_and_digest(self):
        for change in [dict(version="1.2.4"), dict(build="43"), dict(widget_build="41")]:
            with self.subTest(change=change):
                self.package(**change)
                with self.assertRaisesRegex(ValueError, "Release does not match"):
                    source(self.release, self.ipa)

    def test_review_extension_changes(self):
        for change in [dict(widget="other.widgets"), dict(tunnel=True)]:
            self.package(**change)
            with self.assertRaises(ValueError):
                source(self.release, self.ipa)


if __name__ == "__main__":
    unittest.main()
