"""The no-argument config check reads the ClickHouse ConfigMap.

A padded value in that file fails here. The same command with no arguments is what the local check and CI run.
"""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "check-embedded-config.py"


class DefaultFilesTest(unittest.TestCase):
    def run_default(self, configmap):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "values.yaml").write_text("clickhouse: {}\n")
            dest = root / "templates" / "clickhouse"
            dest.mkdir(parents=True)
            (dest / "configmap.yaml").write_text(configmap)
            return subprocess.run(
                [sys.executable, str(SCRIPT)], cwd=root, capture_output=True, text=True, check=False)

    def test_padded_configmap_fails(self):
        result = self.run_default("<clickhouse>\n  <a>\n    2\n  </a>\n</clickhouse>\n")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("configmap.yaml", result.stdout)
        self.assertIn("surrounding whitespace", result.stdout)

    def test_one_line_configmap_passes(self):
        result = self.run_default("<clickhouse><a>2</a></clickhouse>\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
