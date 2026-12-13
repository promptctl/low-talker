"""Exercise the installer's platform checks with the runner's lipo and real Mach-O slices."""
import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path

requirements = Path(__file__).resolve().parents[1] / "installer-requirements"


class InstallerRequirementsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        fixtures = tempfile.TemporaryDirectory()
        cls.addClassCleanup(fixtures.cleanup)
        root = Path(fixtures.name)
        cls.arm, cls.intel, cls.both = (root / name for name in ("arm64", "x86_64", "both"))
        for path in (cls.arm, cls.intel):
            subprocess.run(["clang", "-arch", path.name, "-x", "c", "-c", "-o", path, "-"],
                           input=b"int fixture;", check=True)
        subprocess.run(["lipo", "-create", cls.arm, cls.intel, "-output", cls.both], check=True)

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.app = Path(directory.name) / "LowTalker.app"
        self.method = Path(directory.name) / "LowTalker Input Method.app"
        self.speech = self.app / "Contents/PlugIns/LowTalkerSpeech.appex"
        for bundle in (self.app, self.method, self.speech):
            self.install(bundle, self.arm)

    def install(self, bundle, binary, minimum="15.0"):
        contents = bundle / "Contents"
        (contents / "MacOS").mkdir(parents=True, exist_ok=True)
        (contents / "MacOS" / bundle.stem).write_bytes(binary.read_bytes())
        (contents / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleExecutable": bundle.stem, "LSMinimumSystemVersion": minimum,
        }))

    def read(self):
        return subprocess.run([requirements, self.app, self.method], capture_output=True)

    def test_only_the_apps_architectures_are_advertised(self):
        self.install(self.method, self.both)
        result = self.read()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(plistlib.loads(result.stdout), {"os": ["15.0"], "arch": ["arm64"]})

    def test_a_universal_app_with_both_helpers_can_install_on_both_architectures(self):
        for bundle in (self.app, self.method, self.speech):
            self.install(bundle, self.both)
        result = self.read()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertCountEqual(plistlib.loads(result.stdout)["arch"], ["arm64", "x86_64"])

    def test_both_helpers_must_support_every_app_architecture(self):
        self.install(self.app, self.both)
        for missing, complete in [(self.method, self.speech), (self.speech, self.method)]:
            with self.subTest(bundle=missing.name):
                self.install(complete, self.both)
                self.install(missing, self.arm)
                self.assertRefused(missing, "x86_64")

    def test_provider_must_support_the_apps_minimum_macos(self):
        self.install(self.speech, self.arm, minimum="16.0")
        self.assertRefused(self.speech, "16.0")

    def assertRefused(self, bundle, reason):
        result = self.read()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"")
        self.assertIn(bundle.name.encode(), result.stderr)
        self.assertIn(reason.encode(), result.stderr)
