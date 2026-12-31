#!/usr/bin/env python3
"""Check that the archive key baked into the base images is not about to expire.

Every image inherits src/base/deb.myguard.nl.gpg. When that copy expires, apt
rejects our repositories in all child builds, even if the published key was
extended (2026-12-26: 41 of 96 daily targets failed).
"""

import re
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

KEY = Path(__file__).resolve().parents[1] / "src/base/deb.myguard.nl.gpg"
KEY_ID = "67F9C3D8456D7F62"
MIN_DAYS = 30
UPDATE = re.compile(r"\bapt-get\b[^;]*\bupdate\b")


def primary_keys(path):
    """Return {key id: expiry epoch, or None when it never expires}."""
    with tempfile.TemporaryDirectory() as home:
        out = subprocess.run(
            [
                "gpg",
                "--homedir",
                home,
                "--batch",
                "--with-colons",
                "--show-keys",
                str(path),
            ],
            check=True,
            capture_output=True,
            text=True,
        ).stdout
    rows = [line.split(":") for line in out.splitlines() if line.startswith("pub:")]
    return {row[4]: int(row[6]) if row[6] else None for row in rows}


def valid_for(expiry, days, now):
    return expiry is None or expiry - now >= days * 86400


def unchecked_updates(text):
    """Return apt-get update lines that only warn on a fetch or signature error."""
    updates = [line.strip() for line in text.splitlines() if UPDATE.search(line)]
    if not updates:
        return ["no apt-get update found"]
    return [line for line in updates if "--error-on=any" not in line]


class BaseArchiveKey(unittest.TestCase):
    def test_key_outlives_margin(self):
        keys = primary_keys(KEY)
        self.assertIn(KEY_ID, keys)
        self.assertTrue(
            valid_for(keys[KEY_ID], MIN_DAYS, time.time()),
            f"{KEY.name} expires within {MIN_DAYS} days; copy the extended key "
            "from https://deb.myguard.nl/deb.myguard.nl.gpg",
        )

    def test_base_build_rejects_unverified_repositories(self):
        files = sorted(KEY.parent.glob("Dockerfile*"))
        self.assertEqual(len(files), 3)
        for path in files:
            with self.subTest(file=path.name):
                self.assertEqual(unchecked_updates(path.read_text()), [])

    def test_unchecked_update_is_detected(self):
        self.assertTrue(unchecked_updates("    apt-get -y update ;\\\n"))
        self.assertTrue(unchecked_updates("    apt-get update ;\\\n"))
        self.assertTrue(unchecked_updates("RUN true\n"))

    def test_margin_logic(self):
        expiry = 1798301596  # the copy that broke the daily build
        self.assertFalse(valid_for(expiry, 0, expiry + 1))
        self.assertFalse(valid_for(expiry, 30, expiry - 30 * 86400 + 1))
        self.assertTrue(valid_for(expiry, 30, expiry - 30 * 86400))
        self.assertTrue(valid_for(None, 30, expiry))


if __name__ == "__main__":
    unittest.main()
