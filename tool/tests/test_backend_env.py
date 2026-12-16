"""Exercise locked sync against a disposable project without downloading packages."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


@unittest.skipUnless(shutil.which("uv"), "offline integration test requires uv on PATH")
class BackendEnvironmentTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        backend = root / "backend"
        backend.mkdir()
        self.script = root / "tool/backend_env.py"
        self.script.parent.mkdir()
        shutil.copyfile(Path(__file__).parents[1] / "backend_env.py", self.script)
        self.project = backend / "pyproject.toml"
        self.project.write_text(
            '[project]\nname="fixture"\nversion="1.0"\nrequires-python=">=3.11"\n'
            '[project.optional-dependencies]\ndev=[]\n', encoding="utf-8")
        self.lock = backend / "uv.lock"
        self.other_env = root / "unrelated"
        self.env = {**os.environ, "UV_OFFLINE": "1", "UV_PROJECT_ENVIRONMENT": str(self.other_env)}
        subprocess.run(["uv", "lock", "--python", sys.executable], check=True, cwd=backend, env=self.env)
        self.python = backend / ".venv" / ("Scripts/python.exe" if os.name == "nt" else "bin/python")

    def test_stale_lock_is_rejected_without_rewriting_it(self):
        original = self.lock.read_bytes()
        self.project.write_text(self.project.read_text().replace('version="1.0"', 'version="2.0"'))
        result = subprocess.run([sys.executable, self.script], env=self.env, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.lock.read_bytes(), original)

    def test_check_detects_drift_without_changing_the_environment(self):
        manifest = self.project.parent / "versions.txt"
        subprocess.run([sys.executable, self.script, "--manifest", manifest], env=self.env, check=True)
        self.assertFalse(self.other_env.exists())
        self.assertEqual(manifest.read_text(), "")
        check = [self.python, self.script, "--check"]
        subprocess.run(check, env=self.env, check=True)
        site = subprocess.check_output(
            [self.python, "-c", "import sysconfig; print(sysconfig.get_path('purelib'))"], text=True)
        extra = Path(site.strip()) / "extra-1.0.dist-info"
        extra.mkdir()
        (extra / "METADATA").write_text("Metadata-Version: 2.1\nName: extra\nVersion: 1.0\n")
        result = subprocess.run(check, env=self.env, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(extra.exists())
