import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]


class BundledModelStoreTests(unittest.TestCase):
    def test_build_uses_its_own_store_after_project_generation(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            for name in ("generation", "build"):
                store = directory / name
                (store / "voice-store").mkdir(parents=True)
                (store / "dictation").write_text(name)
                (store / "voice-store" / "voice").write_text(name)

            spec = directory / "resolved.json"
            subprocess.run(["xcodegen", "dump", "--type", "json", "--file", str(spec)], cwd=ROOT,
                           env={**os.environ, "BUNDLED_MODEL_STORE": str(directory / "generation")}, check=True)
            targets = json.loads(spec.read_text())["targets"]
            for target, phase, expected, excluded in [
                ("LowTalker", "Carry what a first run would fetch", "dictation", "voice-store"),
                ("LowTalkerMobileSpeech", "Carry the offline voices", "voice-store/voice", "dictation"),
            ]:
                with self.subTest(target=target):
                    script = next(p["script"] for p in targets[target]["postBuildScripts"] if p["name"] == phase)
                    product = directory / target
                    env = {**os.environ, "BUNDLED_MODEL_STORE": str(directory / "build"),
                           "TARGET_BUILD_DIR": str(product), "UNLOCALIZED_RESOURCES_FOLDER_PATH": "Resources",
                           "MODEL_STORE_RESOURCE": "model-store"}
                    subprocess.run(["/bin/bash", "-c", script], env=env, check=True)
                    bundled = product / "Resources" / "model-store"
                    self.assertEqual((bundled / expected).read_text(), "build")
                    self.assertFalse((bundled / excluded).exists())
