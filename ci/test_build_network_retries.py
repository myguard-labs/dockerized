#!/usr/bin/env python3
"""Check that nginx/Angie image builds survive transient network failures.

Every build reaches the internet through the docker CLI proxy. On 2026-11-30
and 2026-12-01 the daily run lost 2 and 5 targets to one-off blips:
`apt-get update` only warned on "Connection failed" from the proxy, so the
install then died with "Package 'curl' has no installation candidate"; and
the s6-overlay download from GitHub got an HTTP 618, which plain `curl -f`
(and even `--retry`, which skips non-standard codes) treats as fatal.
"""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
COMPONENTS = ("nginx", "angie")
BARE_UPDATE = re.compile(r"apt-get update(?! --error-on=any)")
DOWNLOAD = re.compile(r"curl [^\n]*https://github\.com/just-containers/s6-overlay/")


def dockerfiles():
    for component in COMPONENTS:
        yield from sorted((ROOT / "src" / component).glob("Dockerfile*"))


def update_problems(text):
    text = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
    problems = []
    if BARE_UPDATE.search(text):
        problems.append("apt-get update without --error-on=any")
    if "apt-get update --error-on=any" not in text:
        problems.append("no apt-get update --error-on=any")
    if 'Acquire::Retries "5";' not in text:
        problems.append("no Acquire::Retries for the build")
    if re.search(r"for _ in 1 2 3; do \\\n\s+if apt-get update", text) is None:
        problems.append("apt-get update is not retried")
    return problems


def download_problems(text):
    downloads = DOWNLOAD.findall(text)
    if not downloads:
        return ["no s6-overlay download found"]
    return [f"download without --retry-all-errors: {line.strip()}"
            for line in downloads if "--retry-all-errors" not in line]


class NetworkRetries(unittest.TestCase):
    def test_every_server_dockerfile_retries_network_fetches(self):
        files = list(dockerfiles())
        self.assertGreaterEqual(len(files), 2 * 19, "nginx/angie Dockerfiles missing")
        for path in files:
            text = path.read_text()
            with self.subTest(file=str(path.relative_to(ROOT))):
                self.assertEqual(update_problems(text) + download_problems(text), [])

    def test_detects_old_unguarded_build_step(self):
        old = ('    apt-get update ;\\\n'
               '    curl -fsSL -o /tmp/s6-noarch.tar.xz '
               '"https://github.com/just-containers/s6-overlay/releases/x" ;\\\n')
        self.assertIn("apt-get update without --error-on=any", update_problems(old))
        self.assertIn("apt-get update is not retried", update_problems(old))
        self.assertTrue(download_problems(old))

    def test_detects_missing_download(self):
        self.assertEqual(download_problems("RUN true\n"), ["no s6-overlay download found"])


if __name__ == "__main__":
    unittest.main()
