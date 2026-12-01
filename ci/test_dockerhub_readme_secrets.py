#!/usr/bin/env python3
"""Check push-dockerhub-readmes.sh reads its PAT from the build env safely.

The daily README sync failed every run (2026-11/12) because it read a
gitignored PAT file that no longer existed; the PAT lives as DOCKERHUB_PAT
in /etc/myguard-build-env. The old script also put the PAT (login body) and
the session token (Authorization header) in curl's argv, readable by any
local user through /proc. A stub curl records argv, stdin and @-header files.
"""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "push-dockerhub-readmes.sh"
PAT = "pat-s3cr3t-value"
SESSION = "session-t0ken-value"

CURL_STUB = f"""#!/usr/bin/env bash
log="$STUB_LOG"
printf 'ARGV %s\\n' "$*" >> "$log"
prev=""
for a in "$@"; do
  if [ "$prev" = "-H" ] && [ "${{a#@}}" != "$a" ]; then
    printf 'HDRFILE %s\\n' "$(cat "${{a#@}}")" >> "$log"
  fi
  prev="$a"
done
printf 'STDIN %s\\n' "$(cat)" >> "$log"
case "$*" in
  *users/login*) [ -n "$STUB_NO_TOKEN" ] && echo '{{}}' || echo '{{"token":"{SESSION}"}}' ;;
  *) printf 200 ;;
esac
"""


def run(script_text, env_extra, helper_rc=0):
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "bin").mkdir()
        curl = tmp / "bin" / "curl"
        curl.write_text(CURL_STUB)
        helper = tmp / "helper"
        helper.write_text(f"#!/bin/sh\n[ \"$1\" = DOCKERHUB_PAT ] || exit 2\n"
                          f"[ {helper_rc} = 0 ] || exit {helper_rc}\necho '{PAT}'\n")
        script = tmp / "push.sh"
        script.write_text(script_text)
        for f in (curl, helper, script):
            f.chmod(0o755)
        (tmp / "src" / "nginx").mkdir(parents=True)
        (tmp / "src" / "nginx" / "README.md").write_text("# nginx\n")
        log = tmp / "log"
        log.touch()
        env = {"PATH": f"{tmp / 'bin'}:{os.environ['PATH']}", "STUB_LOG": str(log),
               "BUILD_ENV_HELPER": str(helper), "SRC_DIR": str(tmp / "src"),
               "HOME": str(tmp), **env_extra}
        proc = subprocess.run(["bash", str(script)], env=env, capture_output=True, check=False,
                              text=True, timeout=60)
        return proc, log.read_text()


def argv_lines(log):
    return [line for line in log.splitlines() if line.startswith("ARGV ")]


class ReadmeSyncSecrets(unittest.TestCase):
    def setUp(self):
        self.script = SCRIPT.read_text()

    def assert_clean_sync(self, proc, log):
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("nginx -> 200", proc.stdout)
        argv = "\n".join(argv_lines(log))
        self.assertNotIn(PAT, argv)
        self.assertNotIn(SESSION, argv)
        self.assertIn(f'"password":"{PAT}"', log.replace(" ", ""))
        self.assertIn(f"HDRFILE Authorization: JWT {SESSION}", log)
        self.assertIn("repositories/eilandert/nginx/", argv)

    def test_pat_from_build_env_helper(self):
        self.assert_clean_sync(*run(self.script, {}))

    def test_exported_pat_wins_and_whitespace_is_trimmed(self):
        proc, log = run(self.script, {"DOCKERHUB_PAT": f" {PAT}\n"}, helper_rc=1)
        self.assert_clean_sync(proc, log)

    def test_missing_pat_fails_before_any_request(self):
        proc, log = run(self.script, {}, helper_rc=1)
        self.assertEqual(proc.returncode, 1)
        self.assertIn("DOCKERHUB_PAT not available", proc.stderr)
        self.assertEqual(argv_lines(log), [])

    def test_login_without_token_fails(self):
        proc, log = run(self.script, {"STUB_NO_TOKEN": "1"})
        self.assertEqual(proc.returncode, 1)
        self.assertIn("login failed", proc.stderr)
        self.assertNotIn("repositories/", log)


if __name__ == "__main__":
    unittest.main()
