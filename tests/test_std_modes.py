"""The executable bit of a vendored file follows its content (#289).

``standard-update`` fetches each vendored file with an HTTP GET from Pages,
which carries bytes and no modes. So the mode cannot be copied from
canonical; it is derived from the one thing both ends hold, the content: a
file that starts with ``#!`` is executable, any other is not.

* ``standard-check`` fails when a vendored file's mode disagrees with its
  first two bytes, names the file, and names the fix.
* ``standard-update`` sets the mode, including for a file whose bytes already
  match, and records it in the git index (a Windows checkout may run with
  ``core.fileMode=false``, so the filesystem is not the record).
* Canonical holds itself to the same rule: every file tracked here starts
  with ``#!`` exactly when git holds it as 100755.

The mode is read from the index (``git ls-files -s``), never from the
filesystem, for the same reason. Stdlib only; needs GNU make and git.
"""

from __future__ import annotations

import os
import pathlib
import re
import runpy
import shutil
import stat
import subprocess
import tempfile
import unittest

HANG_SECONDS = 60
ROOT = pathlib.Path(__file__).resolve().parent.parent
STD = ROOT / "standard.mk"


def _force_remove(func, path, _exc) -> None:  # type: ignore[no-untyped-def]
    """Delete a read-only file: git's objects are, and Windows refuses them."""
    os.chmod(path, stat.S_IWRITE)
    func(path)


def index_modes(repo: pathlib.Path) -> dict[str, str]:
    """Map each tracked path to its git mode, read from the index."""
    out = subprocess.run(
        ["git", "-C", str(repo), "ls-files", "-s"],
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    modes = {}
    for line in out.splitlines():
        meta, path = line.split("\t", 1)
        modes[path] = meta.split()[0]
    return modes


class AdopterModes(unittest.TestCase):
    """Run the gates in a git repo against a hermetic ``file://`` canonical."""

    SCRIPT = "#!/bin/sh\necho hi\n"
    DATA = "just data\n"

    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, onerror=_force_remove)
        canon = self.canon = self.tmp / "canon"
        self.app = self.tmp / "app"
        canon.mkdir()
        self.app.mkdir()
        shutil.copy(STD, canon / "standard.mk")
        shutil.copy(STD, self.app / "standard.mk")
        (canon / "tool.sh").write_text(self.SCRIPT)
        (canon / "plain.txt").write_text(self.DATA)
        (self.app / "tool.sh").write_text(self.SCRIPT)
        (self.app / "plain.txt").write_text(self.DATA)
        (self.app / "Makefile").write_text(
            "TEST_CMD = @echo test\n"
            "TEST_FAST_CMD = @echo test-fast\n"
            "CLEAN_PATHS = dist/\n"
            f"STANDARD_URL = file://{canon}/standard.mk\n"
            "override VENDORED_FILES = tool.sh plain.txt\n"
            "include standard.mk\n"
        )
        self.git("init", "-q")
        self.git("add", "-A")
        # Start from the right modes; each test breaks one on purpose.
        self.git("update-index", "--chmod=+x", "tool.sh")
        self.assertEqual(self.modes()["tool.sh"], "100755")
        self.assertEqual(self.modes()["plain.txt"], "100644")

    def git(self, *args: str) -> None:
        subprocess.run(
            ["git", "-C", str(self.app), *args], check=True, timeout=60
        )

    def modes(self) -> dict[str, str]:
        return index_modes(self.app)

    def entry(self, path: str) -> tuple[str, str]:
        """The (mode, blob id) the index holds for ``path``."""
        out = subprocess.run(
            ["git", "-C", str(self.app), "ls-files", "-s", "--", path],
            capture_output=True,
            text=True,
            check=True,
        ).stdout
        meta = out.split("\t", 1)[0].split()
        return meta[0], meta[1]

    def make(
        self,
        target: str,
        shim: pathlib.Path | None = None,
        where: pathlib.Path | None = None,
        flags: tuple[str, ...] = (),
    ) -> subprocess.CompletedProcess[str]:
        env = {k: v for k, v in os.environ.items() if k != "MAKEFLAGS"}
        if shim is not None:
            env["PATH"] = str(shim) + os.pathsep + env["PATH"]
        try:
            return subprocess.run(
                ["make", "-s", "--no-print-directory", "-C",
                 str(where or self.app), target, *flags],
                env=env,
                capture_output=True,
                text=True,
                # make's messages carry an em dash; the Windows default codec
                # (cp1252) cannot decode it and the reader thread dies.
                encoding="utf-8",
                errors="replace",
                # A normal run takes a second or two. A hang (a recipe that
                # re-execs itself over a file it keeps rewriting) is a
                # failure with a name, not a stalled suite.
                timeout=HANG_SECONDS,
            )
        except subprocess.TimeoutExpired:
            self.fail(
                f"make {target} hung for {HANG_SECONDS}s: a recipe that "
                "never finishes, such as a re-exec loop, is a failure"
            )

    def test_right_modes_pass(self) -> None:
        # The control: a red run below is the mode and nothing else.
        r = self.make("standard-check")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_shebang_at_644_fails_the_check(self) -> None:
        self.git("update-index", "--chmod=-x", "tool.sh")
        r = self.make("standard-check")
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        out = r.stdout + r.stderr
        self.assertIn("tool.sh starts with #! but is not executable", out)
        self.assertIn("make standard-update", out)

    def test_no_shebang_at_755_fails_the_check(self) -> None:
        self.git("update-index", "--chmod=+x", "plain.txt")
        r = self.make("standard-check")
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        out = r.stdout + r.stderr
        self.assertIn("plain.txt has no #! but is executable", out)
        self.assertIn("make standard-update", out)

    def test_the_check_reads_the_index_not_the_filesystem(self) -> None:
        # core.fileMode=false is what a Windows checkout may run with: the
        # filesystem bit is then noise, and the index is the record.
        self.git("config", "core.fileMode", "false")
        self.git("update-index", "--chmod=-x", "tool.sh")
        (self.app / "tool.sh").chmod(0o755)
        r = self.make("standard-check")
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("tool.sh starts with #!", r.stdout + r.stderr)

    def test_update_fixes_both_with_the_bytes_already_matching(self) -> None:
        self.git("update-index", "--chmod=-x", "tool.sh")
        self.git("update-index", "--chmod=+x", "plain.txt")
        r = self.make("standard-update")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.modes()["tool.sh"], "100755")
        self.assertEqual(self.modes()["plain.txt"], "100644")
        r = self.make("standard-check")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_update_changes_only_the_index_mode(self) -> None:
        # #295: `git update-index --chmod` also stages the file's content, so
        # a fix of one file's mode left that file staged beside every other
        # updated file unstaged. The mode is set on the indexed blob instead.
        (self.canon / "tool.sh").write_text("#!/bin/sh\necho NEW\n")
        self.git("update-index", "--chmod=-x", "tool.sh")
        before = self.entry("tool.sh")
        r = self.make("standard-update")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        mode, blob = self.entry("tool.sh")
        self.assertEqual(mode, "100755")
        self.assertEqual(
            blob, before[1], "standard-update staged the new content"
        )
        self.assertIn(
            "NEW", (self.app / "tool.sh").read_text(),
            "the working tree has the fetched bytes",
        )

    def test_an_untracked_file_is_not_compared(self) -> None:
        # #296: an untracked file has no index entry, and on an
        # all-executable mount (WSL on /mnt/c) chmod cannot clear its bit, so
        # a comparison could never pass. The mode is skipped, and the check
        # says so. `chmod` here is a no-op shim: the filesystem that cannot
        # clear the bit.
        self.git("rm", "-q", "--cached", "plain.txt")
        (self.app / "plain.txt").chmod(0o755)
        shim = self.tmp / "shim"
        shim.mkdir()
        (shim / "chmod").write_text("#!/bin/sh\nexit 0\n")
        (shim / "chmod").chmod(0o755)
        for target in ("standard-check", "standard-update"):
            with self.subTest(target=target):
                r = self.make(target, shim)
                out = r.stdout + r.stderr
                self.assertEqual(r.returncode, 0, out)
                # #300: the count says what was compared, and the skipped
                # file is named rather than counted as a match.
                self.assertIn("mode compared on 2 of 3", out)
                self.assertRegex(out, r"NOT checked on\s+1 untracked.*plain\.txt")
                # Without the `have != ?` guard the update runs a doomed
                # `git update-index --cacheinfo` and then claims the mode
                # changed; the exit code above is the second witness.
                self.assertNotIn("cacheinfo", out)
                self.assertNotIn("mode    plain.txt", out)

    def test_intent_to_add_is_skipped_not_staged_empty(self) -> None:
        # #299: an intent-to-add entry holds the empty blob, so rewriting its
        # mode with --cacheinfo staged a 0-byte file (status ' A' -> 'AM').
        # It is treated as untracked: named, not touched. #307: also when the
        # entry carries assume-unchanged or skip-worktree, which
        # `git diff --diff-filter=A` does not report.
        for extra in (None, "--assume-unchanged", "--skip-worktree"):
            with self.subTest(extra=extra):
                self.git("update-index", "--no-assume-unchanged",
                         "--no-skip-worktree", "tool.sh")
                self.git("rm", "-q", "-f", "--cached", "tool.sh")
                self.git("add", "-N", "tool.sh")
                if extra:
                    self.git("update-index", extra, "tool.sh")
                self.assertTrue(self.ita_flag_set("tool.sh"))
                before = self.entry("tool.sh")
                for target in ("standard-check", "standard-update"):
                    r = self.make(target)
                    out = r.stdout + r.stderr
                    self.assertEqual(r.returncode, 0, out)
                    self.assertRegex(
                        out, r"NOT checked on\s+1 untracked.*tool\.sh"
                    )
                    self.assertEqual(self.entry("tool.sh"), before, out)
                    self.assertTrue(self.ita_flag_set("tool.sh"), out)

    def ita_flag_set(self, path: str) -> bool:
        """Whether the index entry still carries intent-to-add (0x20000000)."""
        out = subprocess.run(
            ["git", "-C", str(self.app), "ls-files", "--debug", "--", path],
            capture_output=True,
            text=True,
            check=True,
        ).stdout
        flags = out.split("flags: ")[1].split()[0]
        return bool(int(flags, 16) & 0x20000000)

    def test_update_keeps_skip_worktree(self) -> None:
        # #299: --cacheinfo rewrites the whole entry and dropped
        # skip-worktree, which the old --chmod kept.
        self.git("update-index", "--chmod=-x", "tool.sh")
        self.git("update-index", "--skip-worktree", "tool.sh")
        r = self.make("standard-update")
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 0, out)
        self.assertEqual(self.modes()["tool.sh"], "100755", out)
        tags = subprocess.run(
            ["git", "-C", str(self.app), "ls-files", "-t", "tool.sh"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout
        self.assertTrue(tags.startswith("S "), f"skip-worktree lost: {tags}")

    def test_update_keeps_assume_unchanged(self) -> None:
        # Measured on git 2.53: --cacheinfo drops assume-unchanged (ls-files
        # -v h -> H), and so does the old --chmod, so this is no regression;
        # the flag is put back anyway. Both flags together (s) too.
        for flags in (["--assume-unchanged"], ["--skip-worktree",
                                               "--assume-unchanged"]):
            with self.subTest(flags=flags):
                self.git("update-index", "--no-skip-worktree",
                         "--no-assume-unchanged", "tool.sh")
                self.git("update-index", "--chmod=-x", "tool.sh")
                # One flag per call: in a single call only the last counts.
                for flag in flags:
                    self.git("update-index", flag, "tool.sh")
                r = self.make("standard-update")
                out = r.stdout + r.stderr
                self.assertEqual(r.returncode, 0, out)
                self.assertEqual(self.modes()["tool.sh"], "100755", out)
                tag = subprocess.run(
                    ["git", "-C", str(self.app), "ls-files", "-v", "tool.sh"],
                    capture_output=True,
                    text=True,
                    check=True,
                ).stdout[0]
                self.assertEqual(tag, "h" if len(flags) == 1 else "s", out)

    def tree_state(self) -> tuple[dict[str, bytes], str, str]:
        """Every vendored file's bytes, ``git status`` and the index."""
        names = ("standard.mk", "tool.sh", "plain.txt")
        files = {n: (self.app / n).read_bytes() for n in names}
        status, index = (
            subprocess.run(
                ["git", "-C", str(self.app), *args],
                capture_output=True,
                text=True,
                check=True,
            ).stdout
            for args in (("status", "--porcelain"), ("ls-files", "-s"))
        )
        return files, status, index

    def drift_canonical(self) -> None:
        """Canonical now differs in every file, so each would be replaced."""
        for name in ("standard.mk", "tool.sh", "plain.txt"):
            with (self.canon / name).open("a") as fh:
                fh.write("# changed upstream\n")

    def test_a_failed_fetch_leaves_the_tree_untouched(self) -> None:
        # #305: the walk wrote each file in place, so a fetch that failed
        # after the first left files 1..N-1 replaced under a message saying
        # the tree was not half-updated. Here the LAST file is gone upstream.
        self.drift_canonical()
        (self.canon / "plain.txt").unlink()
        before = self.tree_state()
        r = self.make("standard-update")
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertIn("refusing to leave a", out)
        self.assertEqual(self.tree_state(), before, out)

    def test_a_broken_git_leaves_the_tree_untouched(self) -> None:
        # #305: _std_mode ran after the first file was replaced, so a git
        # failure (#302) left that file new and the rest old. The shim fails
        # the one call that asks whether a path is tracked, as a safe.directory
        # refusal would, and passes everything else through.
        self.drift_canonical()
        shim = self.tmp / "shim"
        shim.mkdir()
        real = shutil.which("git")
        assert real is not None
        (shim / "git").write_text(
            "#!/bin/sh\n"
            'case "$*" in *error-unmatch*) echo "fatal: shim" >&2; exit 128 ;;'
            " esac\n"
            f'exec "{pathlib.PurePath(real).as_posix()}" "$@"\n'
        )
        (shim / "git").chmod(0o755)
        before = self.tree_state()
        r = self.make("standard-update", shim)
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertIn("git ls-files failed", out)
        self.assertEqual(self.tree_state(), before, out)

    def test_a_broken_git_fails_instead_of_skipping(self) -> None:
        # #302: only exit 1 from `git ls-files --error-unmatch` means
        # untracked. Exit 128 (no repository here; a safe.directory refusal
        # or a corrupt index are the same class) used to read as untracked,
        # skipping every file, so the gate passed exactly when git was broken.
        shutil.rmtree(self.app / ".git", onerror=_force_remove)
        for target in ("standard-check", "standard-update"):
            with self.subTest(target=target):
                r = self.make(target)
                out = r.stdout + r.stderr
                self.assertNotEqual(r.returncode, 0, out)
                self.assertIn("git ls-files failed", out)

    def index_state(self) -> tuple[str, str]:
        """``ls-files -s`` (modes, blobs) and ``-v`` (flags) as one pair."""
        return tuple(  # type: ignore[return-value]
            subprocess.run(
                ["git", "-C", str(self.app), "ls-files", opt],
                capture_output=True,
                text=True,
                check=True,
            ).stdout
            for opt in ("-s", "-v")
        )

    def test_a_failed_index_write_leaves_the_index_untouched(self) -> None:
        # #305: the index is all-or-nothing. Two entries need their mode
        # changed; the shim lets the first update-index through and fails the
        # second. Edited in place, the first would stay changed.
        self.git("update-index", "--chmod=-x", "tool.sh")
        self.git("update-index", "--chmod=+x", "plain.txt")
        before = self.index_state()
        shim = self.tmp / "shim"
        shim.mkdir()
        real = pathlib.PurePath(shutil.which("git") or "git").as_posix()
        count = (self.tmp / "count").as_posix()
        (shim / "git").write_text(
            "#!/bin/sh\n"
            'if [ "$1" = update-index ]; then\n'
            f'  echo x >> "{count}"\n'
            f'  [ "$(wc -l < "{count}")" -lt 2 ] || '
            '{ echo "fatal: shim" >&2; exit 128; }\n'
            "fi\n"
            f'exec "{real}" "$@"\n'
        )
        (shim / "git").chmod(0o755)
        r = self.make("standard-update", shim)
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertEqual((self.tmp / "count").read_text(), "x\nx\n", out)
        self.assertEqual(self.index_state(), before, out)
        self.assertFalse(
            (self.app / ".git" / "index.lock").exists(),
            "the failed run left its index.lock behind",
        )


    def test_the_mode_follows_the_new_content_both_ways(self) -> None:
        # #305: phase 1 reads the content rule from the FETCHED copy; the
        # file on disk is still the old one. Canonical drops the #! of an
        # installed script and gives a data file one. Reading the old bytes
        # would keep both modes as they were.
        (self.canon / "tool.sh").write_text("no shebang any more\n")
        (self.canon / "plain.txt").write_text("#!/bin/sh\necho new\n")
        r = self.make("standard-update")
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 0, out)
        self.assertEqual(self.modes()["tool.sh"], "100644", out)
        self.assertEqual(self.modes()["plain.txt"], "100755", out)
        self.assertIn("mode    tool.sh (no #!, now not executable)", out)
        self.assertIn("mode    plain.txt (starts with #!, now executable)", out)
        if os.name == "posix":  # Windows has no executable bit to read
            self.assertFalse((self.app / "tool.sh").stat().st_mode & 0o111)
            self.assertTrue((self.app / "plain.txt").stat().st_mode & 0o111)

    def test_an_unmerged_entry_is_refused(self) -> None:
        # An unmerged path has three stage lines, not one mode; reading it
        # as one is a shell syntax error, and guessing is worse.
        mode, oid = self.entry("tool.sh")
        stages = "".join(
            f"{mode} {oid} {n}\ttool.sh\n" for n in (1, 2, 3)
        )
        subprocess.run(
            ["git", "-C", str(self.app), "update-index", "--index-info"],
            input=(f"0 {'0' * len(oid)}\ttool.sh\n" + stages).encode(),
            check=True,
            timeout=60,
        )
        for target in ("standard-check", "standard-update"):
            with self.subTest(target=target):
                r = self.make(target)
                out = r.stdout + r.stderr
                self.assertNotEqual(r.returncode, 0, out)
                self.assertIn("tool.sh is unmerged; resolve it first", out)
                self.assertNotIn("syntax error", out)

    def test_a_held_index_lock_refuses_before_touching_anything(self) -> None:
        # Git's own protocol: another git holds index.lock, so this one must
        # not rewrite the index, and must not have replaced a file first.
        self.drift_canonical()
        self.git("update-index", "--chmod=-x", "tool.sh")
        lock = self.app / ".git" / "index.lock"
        lock.write_text("")
        before = self.tree_state()
        r = self.make("standard-update")
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertIn("index.lock exists", out)
        self.assertEqual(self.tree_state(), before, out)
        self.assertTrue(lock.exists(), "the other git's lock was removed")


    # -- the standard-update hardening (#308) -----------------------------

    def shim_dir(self, name: str, body: str, passthrough: bool) -> pathlib.Path:
        """A directory holding one command ``name`` that runs ``body`` first.

        With ``passthrough`` the real command then runs with the same
        arguments; without it the body is the whole command.
        """
        shim = self.tmp / f"shim-{name}"
        shim.mkdir(exist_ok=True)
        real = pathlib.PurePath(shutil.which(name) or name).as_posix()
        tail = f'exec "{real}" "$@"\n' if passthrough else ""
        (shim / name).write_text(f"#!/bin/sh\n{body}\n{tail}")
        (shim / name).chmod(0o755)
        return shim

    def need_an_index_edit(self) -> None:
        """Canonical drifted and tool.sh's index mode is wrong."""
        self.drift_canonical()
        self.git("update-index", "--chmod=-x", "tool.sh")

    def test_a_makefile_in_a_subdirectory_sets_modes(self) -> None:
        # R2: `git rev-parse --git-path index` is relative to the cwd, and a
        # GIT_INDEX_FILE built from it is resolved against the worktree top.
        # From a subdirectory that named a file that is not there ("cannot
        # add to the index"), after the files were replaced.
        repo = self.tmp / "repo"
        sub = repo / "sub"
        sub.mkdir(parents=True)
        shutil.copy(STD, sub / "standard.mk")
        (sub / "tool.sh").write_text(self.SCRIPT)
        (sub / "Makefile").write_text(
            "TEST_CMD = @echo test\n"
            "TEST_FAST_CMD = @echo test-fast\n"
            "CLEAN_PATHS = dist/\n"
            f"STANDARD_URL = file://{self.canon}/standard.mk\n"
            "override VENDORED_FILES = tool.sh\n"
            "include standard.mk\n"
        )
        subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
        subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
        mode, _ = (
            subprocess.run(
                ["git", "-C", str(repo), "ls-files", "-s", "sub/tool.sh"],
                capture_output=True,
                text=True,
                check=True,
            ).stdout.split()[:2]
        )
        self.assertEqual(mode, "100644")
        r = self.make("standard-update", where=sub)
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 0, out)
        after = subprocess.run(
            ["git", "-C", str(repo), "ls-files", "-s", "sub/tool.sh"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout
        self.assertTrue(after.startswith("100755"), out + after)

    @unittest.skipUnless(os.name == "posix", "needs POSIX signals")
    def test_a_signal_leaves_no_lock_or_stage_behind(self) -> None:
        # R1: dash does not run an EXIT trap on a fatal signal, so a killed
        # run left index.lock (git add then fails) and the stage in TMPDIR.
        import signal
        import time

        self.need_an_index_edit()
        marker = self.tmp / "in-update-index"
        shim = self.shim_dir(
            "git",
            f'[ "$1" = update-index ] && {{ : > "{marker.as_posix()}"; '
            "exec sleep 30; }",
            True,
        )
        scratch = self.tmp / "tmpdir"
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP,
                    signal.SIGPIPE):
            with self.subTest(sig=sig.name):
                scratch.mkdir(exist_ok=True)
                marker.unlink(missing_ok=True)
                env = {k: v for k, v in os.environ.items()
                       if k != "MAKEFLAGS"}
                env["PATH"] = str(shim) + os.pathsep + env["PATH"]
                env["TMPDIR"] = str(scratch)
                proc = subprocess.Popen(
                    ["make", "-s", "--no-print-directory", "-C",
                     str(self.app), "standard-update"],
                    env=env,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    start_new_session=True,
                )
                deadline = time.monotonic() + HANG_SECONDS
                while not marker.exists() and time.monotonic() < deadline:
                    time.sleep(0.05)
                self.assertTrue(marker.exists(), "never reached update-index")
                os.killpg(proc.pid, sig)
                proc.wait(timeout=HANG_SECONDS)
                # make can exit before its recipe shell has finished its trap
                # (a broken pipe does not make it wait), so give the cleanup
                # a few seconds rather than racing it.
                lock = self.app / ".git" / "index.lock"
                end = time.monotonic() + 10
                while (lock.exists() or os.listdir(scratch)) \
                        and time.monotonic() < end:
                    time.sleep(0.05)
                self.assertFalse(
                    (self.app / ".git" / "index.lock").exists(),
                    f"{sig.name} left index.lock behind",
                )
                self.assertEqual(
                    os.listdir(scratch), [], f"{sig.name} left the stage"
                )

    def test_a_lock_that_cannot_be_created_is_not_called_held(self) -> None:
        # R3: a read-only .git has no lock to be held; saying "exists" sends
        # the reader to look for another git that is not there. The shim
        # points git's index at a directory that is not there.
        self.need_an_index_edit()
        shim = self.shim_dir(
            "git",
            '[ "$1 $2 $3" = "rev-parse --git-path index" ] && '
            '{ echo /no-such-dir/index; exit 0; }',
            True,
        )
        before = self.tree_state()
        r = self.make("standard-update", shim)
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertIn("cannot create", out)
        self.assertNotIn("exists", out)
        self.assertEqual(self.tree_state(), before, out)

    def assert_failing_step_fails_the_run(self, name: str, body: str) -> None:
        # R4: a failing chmod or mv used to be ignored, and the run went on
        # to report a mode change that never happened.
        self.need_an_index_edit()
        before_index = self.index_state()
        shim = self.shim_dir(name, body, True)
        r = self.make("standard-update", shim)
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertNotIn("mode    ", out)
        self.assertEqual(self.index_state(), before_index, out)
        self.assertFalse((self.app / ".git" / "index.lock").exists(), out)

    def test_a_failing_chmod_fails_the_run(self) -> None:
        self.assert_failing_step_fails_the_run("chmod", "exit 1")

    def test_a_failing_file_replace_fails_the_run(self) -> None:
        # Every mv but the rename of the lock.
        self.assert_failing_step_fails_the_run(
            "mv", "case \"$1\" in *.lock) ;; *) exit 1 ;; esac"
        )

    def test_a_failing_index_rename_fails_the_run(self) -> None:
        # Only the rename of the lock over the index; the files are already
        # replaced by then, and the mode lines must not have been printed.
        self.assert_failing_step_fails_the_run(
            "mv", "case \"$1\" in *.lock) exit 1 ;; esac"
        )

    def test_oid_and_flags_are_read_from_the_locked_copy(self) -> None:
        # R5: read before the lock, they could be stale by the time they are
        # written. The shim logs which index each ls-files reads.
        self.need_an_index_edit()
        log = self.tmp / "ls-files.log"
        shim = self.shim_dir(
            "git",
            f'[ "$1" = ls-files ] && echo "$GIT_INDEX_FILE|$*" >> '
            f'"{log.as_posix()}"',
            True,
        )
        r = self.make("standard-update", shim)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        lines = log.read_text().splitlines()
        locked = [ln for ln in lines if ln.split("|")[0].endswith("index.lock")]
        # The `have` read in phase 1 is of the live index, on purpose. The
        # oid, path and flags read for the edit must come from the copy.
        for what in ("ls-files -s", "ls-files --full-name", "ls-files -v"):
            self.assertTrue(
                any(what in ln and "tool.sh" in ln for ln in locked),
                f"no {what!r} of tool.sh was read from the locked copy",
            )
        self.assertFalse(
            [ln for ln in lines if "ls-files -v" in ln and ln not in locked],
            "flags were read from the live index",
        )


    # -- residual races (#310) ---------------------------------------------

    COMMANDS = (
        "BENCH_CMD BENCH_COMPARE_CMD BENCH_SAVE_CMD BUMP_VERSION_CMD "
        "COVERAGE_CMD COVERAGE_GATE_CMD DOXYGEN_CHECK_CMD PYEXT_CMD "
        "RELEASE_WATCH_CMD TEST_EXAMPLES_CMD TEST_CMD TEST_FAST_CMD"
    ).split()
    FEATURES = (
        "C PYTHON RUST DOCS DOXYGEN BENCH COVERAGE PR_WATCH RELEASE "
        "CHANGELOG EXAMPLES CI_IMAGE PACKAGER_IMAGE"
    ).split()

    def test_every_recipe_fits_a_windows_command_line(self) -> None:
        # A native Windows make passes the shell the whole recipe as one
        # command line, cut at 8191 characters: standard-update ran past it
        # and the shell saw a truncated script. Every target is measured, in
        # a repo with every feature on (so none is left out by an ifeq) and
        # 40 extra vendored paths. `-o` marks the prerequisites old, so
        # only the target's own recipe is printed, and MAKE=true keeps -n
        # from running a re-exec line.
        where = self.tmp / "all"
        where.mkdir()
        shutil.copy(STD, where / "standard.mk")
        (where / "Makefile").write_text(
            "".join(f"{c} = @true\n" for c in self.COMMANDS)
            + "CLEAN_PATHS = dist/\nCHANGELOG_CODE_PATHS = src/\n"
            "CI_IMAGE_REPO = o/r\nPACKAGER_IMAGE_REPO = o/p\n"
            "VERSION_PROBES = pyproject.toml\n"
            + "".join(f"HAS_{n} = 1\n" for n in self.FEATURES)
            # 40 more vendored paths: just-makeit holds 20 and a repo may
            # hold more. The list must not travel on the command line.
            + "".join(
                f"VENDORED_FILES += scripts/vendored-file-{i:02d}.py\n"
                f".github/workflows/vendored-workflow-{i:02d}.yml\n"
                for i in range(20)
            ).replace("\n.github", " .github")
            + "include standard.mk\n"
        )

        def run(*args: str) -> subprocess.CompletedProcess[str]:
            return subprocess.run(
                ["make", "-s", "--no-print-directory", "-C", str(where),
                 *args],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=HANG_SECONDS,
            )

        db = run("-pqn")
        self.assertEqual(db.returncode, 1, db.stderr)  # -q: nothing to do
        prereqs: dict[str, set[str]] = {}
        for hit in re.finditer(
            r"^([A-Za-z0-9][A-Za-z0-9_.-]*):(?!=)[ \t]*([^\n]*)$",
            db.stdout,
            re.M,
        ):
            prereqs.setdefault(hit.group(1), set()).update(
                hit.group(2).split("|")[0].split()
            )
        self.assertGreater(len(prereqs), 60, "the target list looks cut")
        sizes = {}
        for target, pre in prereqs.items():
            old = [x for p in sorted(pre) for x in ("-o", p)]
            sizes[target] = len(
                run("-n", target, "MAKE=true", *old).stdout
            )
        worst = sorted(sizes.items(), key=lambda kv: -kv[1])[:5]
        over = {t: n for t, n in sizes.items() if n >= 8000}
        self.assertFalse(over, f"over the limit: {over}; worst: {worst}")

    def interrupt_twice(self, slow_rm: pathlib.Path) -> pathlib.Path:
        """Stop standard-update inside update-index, twice, 0.4 s apart.

        The first signal starts the cleanup; ``slow_rm`` (a shim dir) slows
        it so the second lands mid-cleanup. Returns the scratch TMPDIR.
        """
        import signal
        import time

        self.need_an_index_edit()
        marker = self.tmp / "in-update-index"
        git = self.shim_dir(
            "git",
            f'[ "$1" = update-index ] && {{ : > "{marker.as_posix()}"; '
            "exec sleep 30; }",
            True,
        )
        scratch = self.tmp / "tmpdir"
        scratch.mkdir()
        env = {k: v for k, v in os.environ.items() if k != "MAKEFLAGS"}
        env["PATH"] = os.pathsep.join([str(slow_rm), str(git), env["PATH"]])
        env["TMPDIR"] = str(scratch)
        proc = subprocess.Popen(
            ["make", "-s", "--no-print-directory", "-C", str(self.app),
             "standard-update"],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        end = time.monotonic() + HANG_SECONDS
        while not marker.exists() and time.monotonic() < end:
            time.sleep(0.05)
        self.assertTrue(marker.exists(), "never reached update-index")
        os.killpg(proc.pid, signal.SIGINT)
        time.sleep(0.4)
        os.killpg(proc.pid, signal.SIGTERM)
        proc.wait(timeout=HANG_SECONDS)
        # make exits before its shell finishes the trap: let it settle.
        time.sleep(2)
        return scratch

    @unittest.skipUnless(os.name == "posix", "needs POSIX signals")
    def test_a_second_signal_during_cleanup_still_removes_the_lock(
        self,
    ) -> None:
        # U1: a signal that lands while the EXIT trap runs made dash
        # abandon it. `rm` is slowed so the second one arrives mid-cleanup.
        scratch = self.interrupt_twice(self.shim_dir("rm", "sleep 1", True))
        lock = self.app / ".git" / "index.lock"
        self.assertFalse(lock.exists(), "the second signal left index.lock")
        self.assertEqual(os.listdir(scratch), [], "and the stage")

    @unittest.skipUnless(os.name == "posix", "needs POSIX shell shims")
    def test_a_failure_after_the_rename_cannot_remove_anothers_lock(
        self,
    ) -> None:
        # After the final rename the update is committed and ownership has
        # ended. Another git may take index.lock at once; a step that then
        # fails under `-e` (here `cat`) exits the shell, and an EXIT trap
        # still armed would remove THEIR lock. The mv shim plays that git.
        self.need_an_index_edit()
        lock = self.app / ".git" / "index.lock"
        real = pathlib.PurePath(shutil.which("mv") or "mv").as_posix()
        mv = self.shim_dir(
            "mv",
            f'case "$1" in *.lock) "{real}" "$@" || exit 1; '
            f'echo foreign > "{lock.as_posix()}"; exit 0 ;; esac',
            True,
        )
        cat = self.shim_dir("cat", "exit 1", False)
        shim = self.tmp / "shim-both"
        shim.mkdir()
        for d in (mv, cat):
            for f in d.iterdir():
                shutil.copy(f, shim / f.name)
        r = self.make("standard-update", shim, flags=(".SHELLFLAGS=-ec",))
        out = r.stdout + r.stderr
        self.assertTrue(lock.exists(), "the cleanup removed a foreign lock")
        self.assertEqual(lock.read_text().strip(), "foreign", out)
        self.assertEqual(self.modes()["tool.sh"], "100755", out)

    @unittest.skipUnless(os.name == "posix", "needs POSIX signals")
    def test_a_signal_after_the_disarm_is_still_ignored(self) -> None:
        # The disarm after the rename keeps signals IGNORED (`trap ''`). A
        # `trap -` there would restore the defaults, and a TERM landing
        # later (here from the `cat` that prints the messages, which runs
        # after the disarm) would kill a finished update with 143.
        self.need_an_index_edit()
        # Once only: standard.mk changed, so the recipe re-runs in a fresh
        # make, and that second pass has no index edit, takes no lock and so
        # has no disarm; a TERM there is an ordinary signal.
        once = (self.tmp / "signalled").as_posix()
        cat = self.shim_dir(
            "cat",
            f'[ -e "{once}" ] || {{ : > "{once}"; kill -TERM $PPID; '
            "sleep 0.3; }",
            True,
        )
        r = self.make("standard-update", cat)
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 0, out)
        self.assertEqual(self.modes()["tool.sh"], "100755", out)
        self.assertFalse((self.app / ".git" / "index.lock").exists(), out)

    def mutate_between_the_phases(self, commands: str) -> str:
        """Run standard-update, changing the index after phase 1.

        The shim runs ``commands`` (real git on ``$G``) once, when the
        recipe first asks where the index is: that is after phase 1 has read
        every mode and before the lock is taken.
        """
        self.need_an_index_edit()
        before = self.tree_state()[0]
        done = (self.tmp / "mutated").as_posix()
        real = pathlib.PurePath(shutil.which("git") or "git").as_posix()
        shim = self.shim_dir(
            "git",
            f'G="{real}"\n'
            '[ "$1 $2" = "rev-parse --git-path" ] && [ ! -e "' + done
            + '" ] && { : > "' + done + '"; ' + commands + "; }",
            True,
        )
        r = self.make("standard-update", shim)
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertFalse((self.app / ".git" / "index.lock").exists(), out)
        # Canonical drifted in every file, so each would have been replaced:
        # the refusal comes before any file is touched.
        self.assertEqual(self.tree_state()[0], before, out)
        return out

    def test_an_entry_made_intent_to_add_after_phase_1_is_refused(
        self,
    ) -> None:
        # U2: phase 1 saw tool.sh tracked. Between the phases it became
        # intent-to-add; editing it would stage the empty blob as 100755.
        out = self.mutate_between_the_phases(
            '"$G" rm -q -f --cached tool.sh; "$G" add -N tool.sh'
        )
        self.assertIn("index changed under it", out)
        mode, _ = self.entry("tool.sh")
        self.assertEqual(mode, "100644", out)

    def test_an_entry_removed_after_phase_1_is_refused_clearly(self) -> None:
        out = self.mutate_between_the_phases('"$G" rm -q -f --cached tool.sh')
        self.assertIn("index changed under it", out)
        self.assertNotIn("cacheinfo", out)

    @unittest.skipUnless(os.name == "posix", "needs POSIX signals")
    def test_a_signal_at_the_final_rename_is_a_completed_update(self) -> None:
        # U3: the rename is the commit point. A signal landing during it
        # used to turn a finished update into exit 143. The shim renames
        # the lock, then signals the recipe's shell and waits.
        self.need_an_index_edit()
        real = pathlib.PurePath(shutil.which("mv") or "mv").as_posix()
        shim = self.shim_dir(
            "mv",
            'case "$1" in *.lock) "' + real + '" "$@"; rc=$?; '
            "kill -TERM $PPID; sleep 0.3; exit $rc ;; esac",
            True,
        )
        r = self.make("standard-update", shim)
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 0, out)
        self.assertEqual(self.modes()["tool.sh"], "100755", out)
        self.assertFalse((self.app / ".git" / "index.lock").exists(), out)


class RuleAgreement(unittest.TestCase):
    """The ``#!`` rule is written twice; this is the gate that they agree.

    ``_std_mode`` (standard.mk) decides ``want`` from a file's first two
    bytes, and scripts/served-scripts.py applies the same rule to the files it
    serves. One is shell in a make recipe and the other Python, so they cannot
    share code (#301). Both are run here over the same bytes.
    """

    CONDITION = re.compile(r"\[ \"[^\]]*head -c2[^\]]*\]")
    SAMPLES = (b"#!/bin/sh\n", b"#!", b"#", b"", b"# !x\n", b" #!x\n", b"x")

    def test_mirror_and_std_mode_decide_the_same(self) -> None:
        found = self.CONDITION.findall(STD.read_text(encoding="utf-8"))
        self.assertEqual(len(found), 1, f"expected one #! test, got {found}")
        # In a make recipe `$$` is `$` and `\#` is `#`.
        cond = found[0].replace("$$", "$").replace("\\#", "#")
        self.assertIn('"$f"', cond)
        served = runpy.run_path(str(ROOT / "scripts/served-scripts.py"))
        with tempfile.TemporaryDirectory() as tmp:
            f = pathlib.Path(tmp) / "f"
            for data in self.SAMPLES:
                with self.subTest(data=data):
                    f.write_bytes(data)
                    r = subprocess.run(
                        ["sh", "-c", cond], cwd=tmp, env={**os.environ, "f": "f"}
                    )
                    self.assertIn(r.returncode, (0, 1))
                    self.assertEqual(
                        served["mode"](data) == 0o755, r.returncode == 0
                    )


class CanonicalModes(unittest.TestCase):
    """Canonical's own files follow the same rule, so the source cannot drift."""

    def test_every_tracked_file_mode_follows_its_shebang(self) -> None:
        bad = []
        n = 0
        for path, mode in index_modes(ROOT).items():
            if mode not in ("100644", "100755"):
                continue  # a symlink or a submodule has no mode to check
            n += 1
            with open(ROOT / path, "rb") as fh:
                shebang = fh.read(2) == b"#!"
            if shebang != (mode == "100755"):
                bad.append(
                    f"{path}: {mode}, "
                    + ("starts with #!" if shebang else "has no #!")
                )
        # A loop over nothing passes silently, which would make this test a
        # description of a check rather than a check.
        self.assertGreater(n, 0, "the index listed no files")
        self.assertEqual(
            bad,
            [],
            "mode disagrees with content; fix with "
            "`git update-index --chmod=+x|-x <path>`:\n" + "\n".join(bad),
        )


if __name__ == "__main__":
    unittest.main()
