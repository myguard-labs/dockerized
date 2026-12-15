"""Exercise the boot-time /etc/modsecurity refresh against stale volumes."""

import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
START = "# Refresh /etc/modsecurity from the image copy."
END = "cp -r /etc/modsecurity.orig/* /etc/modsecurity/\n"
SCRIPTS = (
    "src/nginx/bootstrap.sh",
    "src/angie/bootstrap.sh",
    "src/nginx/s6-scripts/init-bootstrap.sh",
    "src/angie/s6-scripts/init-bootstrap.sh",
)


def extract(relative):
    source = (ROOT / relative).read_text()
    if source.count(START) != 1 or source.count(END) != 1:
        raise ValueError(f"{relative}: expected exactly one refresh block")
    start = source.index(START)
    return source[start : source.index(END, start) + len(END)]


class ModsecurityRefreshTest(unittest.TestCase):
    def setUp(self):
        self.base = Path(
            self.enterContext(tempfile.TemporaryDirectory(prefix="dockerized-modsec-"))
        )
        self.orig = self.base / "modsecurity.orig"
        self.live = self.base / "modsecurity"
        plugins = self.orig / "crs/plugins-available/empty/plugins"
        plugins.mkdir(parents=True)
        (plugins / "empty-config.conf").write_text("")
        (self.orig / "crs/plugins-enabled").mkdir()
        (self.orig / "crs/plugins-enabled/empty").symlink_to(
            "../plugins-available/empty"
        )
        (self.orig / "crs/rules").mkdir()
        (self.orig / "crs/rules/r.conf").write_text("image\n")
        (self.orig / "modsecurity.conf").write_text("image\n")
        self.live.mkdir()

    def run_block(self, block):
        script = block.replace("/etc/modsecurity.orig", str(self.orig)).replace(
            "/etc/modsecurity", str(self.live)
        )
        return subprocess.run(
            ["sh", "-eu", "-c", script], capture_output=True, text=True, check=False
        )

    def assert_refreshed(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)
        empty = self.live / "crs/plugins-enabled/empty"
        self.assertTrue(empty.is_symlink())
        self.assertEqual(str(empty.readlink()), "../plugins-available/empty")
        self.assertTrue((empty / "plugins/empty-config.conf").is_file())
        self.assertEqual((self.live / "modsecurity.conf").read_text(), "image\n")

    def test_old_copy_fails_on_stale_directory(self):
        """Negative control: the fixture reproduces the reported boot failure."""
        stale = self.live / "crs/plugins-enabled/empty/plugins"
        stale.mkdir(parents=True)
        result = self.run_block(END)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("cannot overwrite directory", result.stderr)

    def test_scripts_share_one_block(self):
        blocks = {extract(relative) for relative in SCRIPTS}
        self.assertEqual(len(blocks), 1)

    def test_stale_directory_replaced_by_symlink(self):
        for relative in SCRIPTS:
            with self.subTest(script=relative):
                empty = self.live / "crs/plugins-enabled/empty"
                if empty.is_symlink():
                    empty.unlink()
                (empty / "plugins").mkdir(parents=True)
                (empty / "plugins/empty-config.conf").write_text("old\n")
                result = self.run_block(extract(relative))
                self.assert_refreshed(result)
                self.assertIn("Replacing stale", result.stdout)

    def test_stale_file_replaced_by_directory(self):
        (self.live / "crs").mkdir()
        (self.live / "crs/rules").write_text("stale\n")
        result = self.run_block(extract(SCRIPTS[3]))
        self.assert_refreshed(result)
        self.assertEqual((self.live / "crs/rules/r.conf").read_text(), "image\n")

    def test_stale_directory_replaced_by_file(self):
        (self.live / "modsecurity.conf").mkdir()
        (self.live / "modsecurity.conf/x").write_text("stale\n")
        self.assert_refreshed(self.run_block(extract(SCRIPTS[3])))

    def test_symlinked_directory_replaced_by_directory(self):
        elsewhere = self.base / "elsewhere"
        elsewhere.mkdir()
        (elsewhere / "keep").write_text("outside\n")
        (self.live / "crs").mkdir()
        (self.live / "crs/rules").symlink_to(elsewhere)
        self.assert_refreshed(self.run_block(extract(SCRIPTS[3])))
        self.assertFalse((self.live / "crs/rules").is_symlink())
        self.assertEqual((elsewhere / "keep").read_text(), "outside\n")

    def test_matching_types_keep_extra_files(self):
        (self.live / "crs/rules").mkdir(parents=True)
        (self.live / "crs/rules/local.conf").write_text("user\n")
        (self.live / "modsecurity.conf").write_text("old\n")
        result = self.run_block(extract(SCRIPTS[3]))
        self.assert_refreshed(result)
        self.assertNotIn("Replacing stale", result.stdout)
        self.assertEqual((self.live / "crs/rules/local.conf").read_text(), "user\n")

    def test_fresh_volume(self):
        result = self.run_block(extract(SCRIPTS[3]))
        self.assert_refreshed(result)
        self.assertEqual(result.stdout, "")


if __name__ == "__main__":
    unittest.main()
