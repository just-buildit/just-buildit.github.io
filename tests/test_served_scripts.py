"""The site serves just-runit's released scripts and nothing else.

Each test builds its own just-runit, a git repository with release tags, and
its own site, then edits one of them. No network.
"""

from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/served-scripts.py"
WORKFLOWS = ROOT / ".github/workflows"
FILES = ("get-jrx.sh", "get-jrx.ps1", "install-deps.sh", "pkg.sh")


class ServedScripts(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.up, self.site = Path(tmp.name) / "up", Path(tmp.name) / "site"
        self.site.mkdir()
        (self.up / "src/just_runit").mkdir(parents=True)
        self.git("init", "-q", "-b", "main")
        for v in ("0.23.0", "0.24.0", "0.25.0"):
            self.release(v)

    def git(self, *args: str) -> None:
        subprocess.run(
            ["git", "-c", "user.name=t", "-c", "user.email=t@example.com", *args],
            cwd=self.up, check=True, capture_output=True,
        )

    def release(self, v: str) -> None:
        src = self.up / "src/just_runit"
        for name in FILES:
            (src / name).write_text(f"# {name} of {v}\n")
        (src / "just-runit").write_text(f'#!/usr/bin/env bash\n_VERSION="{v}"\n')
        (src / "_launcher.py").write_text("")
        self.git("add", "-A")
        self.git("commit", "-qm", v)
        self.git("tag", f"v{v}")

    def run_it(self, *args: str) -> "subprocess.CompletedProcess[str]":
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args, "--upstream",
             self.up.as_uri(), "--root", str(self.site)],
            capture_output=True, text=True,
        )

    def ok(self, *args: str) -> None:
        r = self.run_it(*args)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def refused(self, why: str) -> None:
        r = self.run_it("check")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn(why, r.stdout)

    def test_a_release_gets_a_folder_and_is_the_latest(self) -> None:
        self.ok("write", "v0.24.0")
        self.ok("write", "v0.25.0")
        for v in ("0.24.0", "0.25.0"):
            text = (self.site / f"jbs/v{v}/pkg.sh").read_text()
            self.assertEqual(text, f"# pkg.sh of {v}\n")
        for f in ("jbs/pkg.sh", "jbs/get-jb.sh", "get-jrx.sh", "get-jb.ps1"):
            self.assertIn("of 0.25.0", (self.site / f).read_text())
        self.assertFalse((self.site / "jbs/_launcher.py").exists())
        # /just-runit is shadowed by just-runit's own Pages site.
        self.assertFalse((self.site / "just-runit").exists())
        self.assertTrue((self.site / "jbs/just-runit").stat().st_mode & 0o100)
        self.assertFalse((self.site / "jbs/pkg.sh").stat().st_mode & 0o100)

    def test_before_the_first_folder(self) -> None:
        self.ok("write", "v0.23.0")
        self.assertFalse((self.site / "jbs/v0.23.0").exists())
        self.ok("check")

    def test_what_main_holds_after_a_release_is_not_served(self) -> None:
        (self.up / "src/just_runit/pkg.sh").write_text("# unreleased\n")
        self.git("commit", "-qam", "next")
        self.ok("write", "v0.24.0")
        self.assertNotIn("unreleased", (self.site / "jbs/pkg.sh").read_text())

    def test_an_edited_script_is_refused_wherever_it_is(self) -> None:
        self.ok("write", "v0.24.0")
        for f in ("jbs/v0.24.0/pkg.sh", "jbs/pkg.sh", "jbs/just-runit",
                  "get-jrx.sh", "get-jb.ps1", "install-deps.sh"):
            with self.subTest(f=f):
                p = self.site / f
                was = p.read_bytes()
                p.write_bytes(was + b"echo EVIL\n")
                self.refused(f"{f} differs from the release")
                p.write_bytes(was.replace(b"\n", b"\r\n"))
                self.refused(f"{f} differs from the release")
                p.unlink()
                if f != "jbs/just-runit":  # nothing says which release without it
                    self.refused(f"{f} is missing")
                p.write_bytes(was)
        self.ok("check")

    def test_a_gitattributes_cannot_hide_a_change(self) -> None:
        self.ok("write", "v0.24.0")
        subprocess.run(["git", "init", "-q", str(self.site)], check=True)
        (self.site / ".gitattributes").write_text("* text eol=lf\n")
        self.ok("check")
        p = self.site / "jbs/pkg.sh"
        p.write_bytes(p.read_bytes().replace(b"\n", b"\r\n"))
        self.refused("jbs/pkg.sh differs from the release")

    def test_an_added_file_or_folder_is_refused(self) -> None:
        self.ok("write", "v0.24.0")
        extra = self.site / "jbs/v0.24.0/extra.sh"
        extra.write_text("echo EVIL\n")
        self.refused("jbs/v0.24.0/extra.sh is in no release")
        extra.unlink()
        (self.site / "jbs/v9.9.9").mkdir()
        self.refused("jbs/v9.9.9/ is not a just-runit release")

    def test_a_moved_tag_is_refused_not_served(self) -> None:
        self.ok("write", "v0.24.0")
        (self.up / "src/just_runit/pkg.sh").write_text("# moved\n")
        self.git("commit", "-qam", "moved")
        self.git("tag", "-f", "v0.24.0")
        r = self.run_it("write", "v0.24.0")
        self.assertEqual(r.returncode, 1)
        self.assertIn("jbs/v0.24.0/pkg.sh differs from the release", r.stdout)
        text = (self.site / "jbs/v0.24.0/pkg.sh").read_text()
        self.assertEqual(text, "# pkg.sh of 0.24.0\n")

    def test_a_missing_folder_is_refused(self) -> None:
        self.ok("write", "v0.24.0")
        r = self.run_it("write", "v0.25.0")
        self.assertEqual(r.returncode, 0, r.stdout)
        for p in (self.site / "jbs/v0.24.0").iterdir():
            p.unlink()
        (self.site / "jbs/v0.24.0").rmdir()
        self.refused("jbs/v0.24.0/ is missing")

    def test_an_unreadable_upstream_is_not_a_pass(self) -> None:
        self.ok("write", "v0.24.0")
        self.up = self.up / "gone"
        self.assertEqual(self.run_it("check").returncode, 2)

    def test_the_workflows_run_it(self) -> None:
        run = "python -I scripts/served-scripts.py"
        self.assertIn(f"{run} check", (WORKFLOWS / "ci.yml").read_text())
        self.assertIn(f"{run} write", (WORKFLOWS / "mirror.yml").read_text())


if __name__ == "__main__":
    unittest.main()
