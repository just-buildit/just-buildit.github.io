"""An alias runs the file its project has at the pinned commit.

Each test builds its own project, a git repository, and its own site with one
alias, then edits one of them. No network.
"""

from __future__ import annotations

import hashlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/served-tools.py"
SITE = "https://just-buildit.github.io/"


class ServedTools(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.hub, self.site = Path(tmp.name) / "hub", Path(tmp.name) / "site"
        self.up = self.hub / "o/r"
        (self.up / "scripts").mkdir(parents=True)
        self.git("init", "-q", "-b", "main")
        # As GitHub does: partial clones, and any commit by its id.
        self.git("config", "uploadpack.allowFilter", "true")
        self.git("config", "uploadpack.allowAnySHA1InWant", "true")
        self.one, self.two = self.commit("one"), self.commit("two")
        (self.site / "jbs").mkdir(parents=True)
        (self.site / "jbs/own.sh").write_text("# own\n")
        self.alias(f"{SITE}tools/o/r/{'0' * 40}/scripts/get.sh#sha256=0")
        self.ok("repin", "get", self.one)

    def git(self, *args: str) -> str:
        return subprocess.run(
            ["git", "-c", "user.name=t", "-c", "user.email=t@example.com", *args],
            cwd=self.up, check=True, capture_output=True, text=True,
        ).stdout.strip()

    def commit(self, what: str) -> str:
        (self.up / "scripts/get.sh").write_text(f"#!/bin/sh\necho {what}\n")
        self.git("add", "-A")
        self.git("commit", "-qm", what)
        return self.git("rev-parse", "HEAD")

    def alias(self, url: str) -> None:
        (self.site / "aliases.toml").write_text(
            f'# head\n[aliases]\nown = "{SITE}jbs/own.sh"\nget = "{url}"\n'
        )

    def copy(self, commit: str) -> Path:
        return self.site / f"tools/o/r/{commit}/scripts/get.sh"

    def run_it(self, *args: str) -> "subprocess.CompletedProcess[str]":
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args, "--github",
             self.hub.as_uri(), "--root", str(self.site)],
            capture_output=True, text=True,
        )

    def ok(self, *args: str) -> None:
        r = self.run_it(*args)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def refused(self, why: str, *args: str) -> None:
        r = self.run_it(*(args or ("check",)))
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn(why, r.stdout)

    def test_a_repin_copies_the_file_and_names_its_hash(self) -> None:
        self.ok("repin", "get", self.two)
        data = self.copy(self.two).read_bytes()
        self.assertEqual(data, b"#!/bin/sh\necho two\n")
        self.assertTrue(self.copy(self.two).stat().st_mode & 0o100)
        table = (self.site / "aliases.toml").read_text()
        digest = hashlib.sha256(data).hexdigest()
        self.assertIn(
            f'get = "{SITE}tools/o/r/{self.two}/scripts/get.sh#sha256={digest}"',
            table,
        )
        self.assertTrue(table.startswith("# head\n[aliases]\nown = "))
        # Whoever still holds the old table finds the old copy.
        self.assertTrue(self.copy(self.one).is_file())
        self.ok("check")

    def test_an_edited_copy_is_refused_even_with_its_own_hash(self) -> None:
        self.copy(self.one).write_text("echo EVIL\n")
        self.refused("#sha256 is not the hash of")
        digest = hashlib.sha256(b"echo EVIL\n").hexdigest()
        self.alias(
            f"{SITE}tools/o/r/{self.one}/scripts/get.sh#sha256={digest}"
        )
        self.refused("differs from o/r's")

    def test_an_alias_without_a_hash_is_refused(self) -> None:
        self.alias(f"{SITE}tools/o/r/{self.one}/scripts/get.sh")
        self.refused("get: #sha256 is not the hash of")

    def test_an_alias_to_another_host_is_refused(self) -> None:
        self.alias("https://raw.githubusercontent.com/o/r/x/get.sh")
        self.refused("get is not served from")

    def test_an_alias_to_a_missing_file_is_refused(self) -> None:
        self.copy(self.one).unlink()
        self.refused("scripts/get.sh is missing")

    def test_a_commit_off_the_default_branch_is_refused(self) -> None:
        self.git("checkout", "-q", "-b", "fork")
        fork = self.commit("fork")
        self.git("checkout", "-q", "main")
        why = "is not on o/r's default branch"
        self.refused(why, "repin", "get", fork)
        self.assertFalse(self.copy(fork).exists())
        self.copy(fork).parent.mkdir(parents=True)
        self.copy(fork).write_text("#!/bin/sh\necho fork\n")
        self.refused(why)

    def test_a_file_that_names_no_source_is_refused(self) -> None:
        (self.site / "tools/extra.sh").write_text("echo EVIL\n")
        self.refused("tools/extra.sh names no repository")

    def test_a_file_the_project_does_not_have_is_refused(self) -> None:
        self.copy(self.one).with_name("extra.sh").write_text("echo EVIL\n")
        self.refused("o/r has no scripts/extra.sh")

    def test_an_unreadable_project_is_not_a_pass(self) -> None:
        self.hub = self.hub / "gone"
        self.assertEqual(self.run_it("check").returncode, 2)

    def test_ci_runs_it(self) -> None:
        self.assertIn(
            "python -I scripts/served-tools.py check",
            (ROOT / ".github/workflows/ci.yml").read_text(),
        )


if __name__ == "__main__":
    unittest.main()
