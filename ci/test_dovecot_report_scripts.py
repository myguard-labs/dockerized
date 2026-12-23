"""Check that the Dovecot image has the report scripts of rspamd-dcc-razor-pyzor.

That repository tests them over IMAP. The image has its own copies, so a fix there
does not reach the image by itself.
"""

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
IMAGE = ROOT / "src/dovecot-ubuntu/sieve"
TESTED = ROOT / "src/rspamd-dcc-razor-pyzor/dovecot"


def code(path):
    """Return the lines of a script without comments and blank lines."""
    lines = path.read_text(encoding="utf-8").splitlines()
    return [line for line in lines if line.strip() and not line.startswith("#")]


class ReportScriptsTest(unittest.TestCase):
    def test_copies_match(self):
        for name, tested in (
            ("report-ham.sieve", "sieve/report-ham.sieve"),
            ("report-spam.sieve", "sieve/report-spam.sieve"),
            ("drp-report", "drp-report"),
        ):
            with self.subTest(name):
                self.assertEqual(code(IMAGE / name), code(TESTED / tested))


if __name__ == "__main__":
    unittest.main()
