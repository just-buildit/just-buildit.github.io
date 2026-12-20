"""``standard-check`` fails on an edit, never on being behind.

It used to fail on any difference from the published copy, so a merge to
canonical turned every adopter's lint red at once, with no change of theirs.
#328 did that to doppler between its release bump and its tag.

Now a copy that differs is looked up in canonical's history, and the run
passes, with a note, only when the WHOLE vendored set is what canonical held
at one commit. Everything else is still red: an edit, a mix of two versions,
a file canonical never held, a history that cannot be read.

Each case is a real adopter and a real canonical repository under a temporary
directory: the published copy is a ``file://`` URL and the history is that
repository. Stdlib only; needs GNU make, git and curl.
"""

from __future__ import annotations

import os
import pathlib
import re
import shutil
import signal
import stat
import subprocess
import tempfile
import time
import unittest
from collections.abc import Callable

ROOT = pathlib.Path(__file__).resolve().parent.parent
STD = ROOT / "standard.mk"
DOTTED = ".github/workflows/x.yml"


def _force_remove(func, path, _exc) -> None:  # type: ignore[no-untyped-def]
    """Delete a read-only file: git's objects are, and Windows refuses them."""
    os.chmod(path, stat.S_IWRITE)
    func(path)


@unittest.skipUnless(
    shutil.which("make") and shutil.which("git") and shutil.which("curl"),
    "needs make, git and curl",
)
class Behind(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, onerror=_force_remove)
        self.canon = self.tmp / "canon"
        self.app = self.tmp / "app"
        for d in (self.canon, self.app):
            d.mkdir()
            self.git(d, "init", "-q")
        # standard.mk itself never changes here, so what an adopter runs is
        # always the recipe under test; tool.sh and x.yml carry the versions.
        shutil.copy(STD, self.canon / "standard.mk")
        self.publish("1")
        self.publish("2")
        self.vendor()
        self.configure(str(self.canon))

    def git(self, where: pathlib.Path, *args: str) -> str:
        return subprocess.run(
            ["git", "-C", str(where), "-c", "user.name=t",
             "-c", "user.email=t@example.invalid",
             "-c", "core.autocrlf=false", *args],
            check=True, capture_output=True, text=True, timeout=60,
        ).stdout.strip()

    def write(self, path: pathlib.Path, text: str) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(text.encode())

    def publish(self, version: str) -> None:
        """A new canonical commit: both files move to ``version``."""
        self.write(self.canon / "tool.sh", f"#!/bin/sh\necho {version}\n")
        self.write(self.canon / "github/workflows/x.yml", f"v: {version}\n")
        self.git(self.canon, "add", "-A")
        self.git(self.canon, "commit", "-qm", f"v{version}")

    def vendor(self) -> None:
        """The adopter takes what canonical holds now."""
        shutil.copy(self.canon / "standard.mk", self.app / "standard.mk")
        shutil.copy(self.canon / "tool.sh", self.app / "tool.sh")
        (self.app / DOTTED).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(self.canon / "github/workflows/x.yml", self.app / DOTTED)
        self.git(self.app, "add", "-A")
        self.git(self.app, "update-index", "--chmod=+x", "tool.sh")

    def configure(self, repo: "str | None") -> None:
        line = "" if repo is None else f"STANDARD_REPO = {repo}\n"
        self.write(
            self.app / "Makefile",
            "TEST_CMD = @echo test\nTEST_FAST_CMD = @echo fast\n"
            "CLEAN_PATHS = dist/\n"
            f"STANDARD_URL = {self.canon.as_uri()}/standard.mk\n"
            f"{line}"
            f"override VENDORED_FILES = tool.sh {DOTTED}\n"
            "include standard.mk\n"
            "print-repo:\n\t@echo '[$(STANDARD_REPO)]'\n",
        )

    def check(self, *args: str, **env: str) -> "tuple[int, str]":
        base = {k: v for k, v in os.environ.items()
                if k != "MAKEFLAGS" and not k.startswith("GIT_")}
        tmpdir = self.tmp / "t"
        tmpdir.mkdir(exist_ok=True)
        r = subprocess.run(
            ["make", "-s", "--no-print-directory", "-C", str(self.app),
             *(args or ("standard-check",))],
            env={**base, "TMPDIR": str(tmpdir), **env},
            capture_output=True, encoding="utf-8", errors="replace",
            timeout=120,
        )
        self.assertEqual(list(tmpdir.iterdir()), [], "left files in TMPDIR")
        return r.returncode, r.stdout + r.stderr

    def assertBehind(self, got: "tuple[int, str]", commit: str) -> None:
        code, out = got
        self.assertEqual(code, 0, out)
        self.assertIn("BEHIND the published copy", out)
        self.assertIn(commit, out)
        self.assertNotIn("ERROR", out)

    def assertRed(self, got: "tuple[int, str]", *names: str) -> None:
        code, out = got
        self.assertNotEqual(code, 0, out)
        for name in names:
            self.assertIn(f"ERROR: {name} differs from", out)
        self.assertNotIn("BEHIND", out)

    def test_current_passes_without_the_history(self) -> None:
        # The control, and the common case stays one fetch per file: the
        # history named here does not exist and is never asked for.
        self.configure(str(self.tmp / "absent"))
        code, out = self.check()
        self.assertEqual(code, 0, out)
        self.assertIn("3 vendored file(s) match canonical (content)", out)
        self.assertNotIn("BEHIND", out)

    def test_behind_passes_and_names_the_commit(self) -> None:
        at = self.git(self.canon, "rev-parse", "--short", "HEAD")
        self.publish("3")
        self.publish("4")
        self.assertBehind(self.check(), at)

    def test_an_edit_is_red(self) -> None:
        self.write(self.app / "tool.sh", "#!/bin/sh\necho mine\n")
        self.assertRed(self.check(), "tool.sh")

    def test_an_edit_while_behind_is_red(self) -> None:
        self.publish("3")
        self.write(self.app / DOTTED, "v: mine\n")
        self.assertRed(self.check(), "tool.sh", DOTTED)

    def test_a_mix_of_two_versions_is_red(self) -> None:
        # Each file is a version canonical held; the set never was.
        self.write(self.app / "tool.sh", "#!/bin/sh\necho 1\n")
        self.assertRed(self.check(), "tool.sh")

    def test_an_unreadable_history_is_red(self) -> None:
        self.publish("3")
        self.configure(str(self.tmp / "absent"))
        self.assertRed(self.check(), "tool.sh", DOTTED)

    def test_no_history_is_the_strict_comparison(self) -> None:
        self.publish("3")
        self.configure(None)
        self.assertRed(self.check(), "tool.sh", DOTTED)

    def test_a_wrong_mode_while_behind_is_red(self) -> None:
        self.publish("3")
        self.git(self.app, "update-index", "--chmod=-x", "tool.sh")
        code, out = self.check()
        self.assertNotEqual(code, 0, out)
        self.assertIn("tool.sh starts with #! but is not executable", out)

    def test_a_missing_file_while_behind_is_red(self) -> None:
        self.publish("3")
        (self.app / DOTTED).unlink()
        code, out = self.check()
        self.assertNotEqual(code, 0, out)
        self.assertIn("is vendored but missing from this repo", out)

    def test_a_file_canonical_removed_is_behind(self) -> None:
        # It can no longer be fetched; the history still holds it.
        at = self.git(self.canon, "rev-parse", "--short", "HEAD")
        self.git(self.canon, "rm", "-q", "tool.sh")
        self.git(self.canon, "commit", "-qm", "drop tool.sh")
        self.assertBehind(self.check(), at)

    def test_an_edit_to_a_removed_file_is_red(self) -> None:
        self.git(self.canon, "rm", "-q", "tool.sh")
        self.git(self.canon, "commit", "-qm", "drop tool.sh")
        self.write(self.app / "tool.sh", "#!/bin/sh\necho mine\n")
        code, out = self.check()
        self.assertNotEqual(code, 0, out)
        self.assertIn("ERROR: cannot fetch", out)
        self.assertNotIn("BEHIND", out)

    def test_every_case_pattern_is_opened(self) -> None:
        # bash 3.2 cannot parse `x)` inside $(...). The macOS job runs this
        # file for real; this names the line on any machine.
        text = STD.read_text(encoding="utf-8")
        macro = text.split("_std_vendor_src = case", 1)[1].split("esac")[0]
        patterns = [ln for ln in macro.splitlines() if ";;" in ln]
        self.assertEqual(len(patterns), 3)
        for line in patterns:
            self.assertTrue(line.lstrip().startswith("("), line)

    @unittest.skipIf(os.name == "nt", "POSIX signals")
    def test_a_signal_during_the_lookup_leaves_nothing(self) -> None:
        # A git that stops in `clone`, with the temp directory made; then the
        # signal goes to the whole process group, as a terminal sends it.
        self.publish("3")
        real = shutil.which("git")
        shim = self.tmp / "shim"
        shim.mkdir()
        mark = self.tmp / "cloning"
        fake = shim / "git"
        fake.write_text(
            "#!/bin/sh\n"
            f"[ \"$1\" = clone ] || exec '{real}' \"$@\"\n"
            'for d; do :; done; mkdir -p "$d"\n'
            f"echo \"$GIT_TERMINAL_PROMPT\" > '{mark}'\nexec sleep 60\n"
        )
        fake.chmod(0o755)
        env = {k: v for k, v in os.environ.items()
               if k != "MAKEFLAGS" and not k.startswith("GIT_")}
        env["PATH"] = f"{shim}{os.pathsep}{env['PATH']}"
        for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
            with self.subTest(sig=sig.name):
                mark.unlink(missing_ok=True)
                tmpdir = self.tmp / sig.name
                tmpdir.mkdir()
                p = subprocess.Popen(
                    ["make", "-s", "-C", str(self.app), "standard-check"],
                    env={**env, "TMPDIR": str(tmpdir)},
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                    start_new_session=True,
                )
                self.wait(lambda: mark.exists() and mark.read_text())
                self.assertEqual(mark.read_text(), "0\n")
                os.killpg(p.pid, sig)
                self.assertNotEqual(p.wait(timeout=30), 0)
                self.wait(lambda: not list(tmpdir.iterdir()))

    def wait(self, done: "Callable[[], object]") -> None:
        end = time.monotonic() + 30
        while not done():
            self.assertLess(time.monotonic(), end, "timed out")
            time.sleep(0.05)

    def test_from_a_git_hook(self) -> None:
        # git runs a hook with these set; the lookup must not follow them
        # into the adopter's own repository.
        at = self.git(self.canon, "rev-parse", "--short", "HEAD")
        self.publish("3")
        git_dir = self.app / ".git"
        got = self.check(
            "standard-check",
            GIT_DIR=str(git_dir),
            GIT_INDEX_FILE=str(git_dir / "index"),
            GIT_WORK_TREE=str(self.app),
        )
        self.assertBehind(got, at)

    def test_the_default_history_goes_with_the_default_url(self) -> None:
        self.configure(None)
        self.assertEqual(self.check("print-repo"), (0, "[]\n"))
        url = "https://just-buildit.github.io/standard.mk"
        self.assertEqual(
            self.check("print-repo", f"STANDARD_URL={url}"),
            (0, "[https://github.com/just-buildit/"
                "just-buildit.github.io.git]\n"),
        )

    def test_the_recipe_fits_a_windows_command_line(self) -> None:
        # cmd's limit, as for standard-update (tests/test_std_modes.py).
        code, out = self.check("-n", "standard-check")
        self.assertEqual(code, 0, out)
        self.assertLess(len(re.sub(r"\\\n", "", out)), 8191)


if __name__ == "__main__":
    unittest.main()
