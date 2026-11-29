"""`make setup` in one worktree does not change what another one commits with.

Git worktrees share one hooks directory. ``pre-commit install`` writes its
hook there with an absolute interpreter path baked in (``INSTALL_PYTHON``),
so ``make setup`` in worktree B repointed every checkout's commits at B's
venv, and removing B left them pointing at nothing (doppler-dsp/doppler
#3360). ``setup`` now writes a hook that names no interpreter: it runs from
the checkout the commit is made in and asks that checkout's own Makefile
(``pre-commit-hook-impl``, which calls its ``PRE_COMMIT``).

The scenario is a scratch repository with a main checkout and a worktree.
``PRE_COMMIT`` is a fake with both of pre-commit's faces: ``install`` writes
a hook that bakes in the path of the checkout it was run from, exactly as
the real one bakes its interpreter, and ``hook-impl`` records which checkout
ran it. The invariant:

- ``setup`` in the worktree leaves the shared hook's bytes as ``setup`` in
  the main checkout wrote them;
- a commit in each checkout runs that checkout's own ``PRE_COMMIT``;
- removing the worktree leaves the main checkout's commits working.

``SabotagedSetup`` runs the same scenario against a ``standard.mk`` whose
``setup`` is the old ``$(PRE_COMMIT) install`` and requires the invariant to
BREAK: a test that passes either way is not holding anything. Stdlib only;
needs git and GNU make.
"""

from __future__ import annotations

import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
STD = ROOT / "standard.mk"

#: The fake pre-commit, committed into the scratch repo so each checkout has
#: its own copy at its own path. `install` bakes that path into the shared
#: hook, as pre-commit bakes INSTALL_PYTHON; `hook-impl` logs who ran.
FAKE = """#!/bin/sh
case "$1" in
install)
    h=$(git rev-parse --git-path hooks/pre-commit)
    mkdir -p "$(dirname "$h")"
    printf '#!/bin/sh\\nexec %s hook-impl "$@"\\n' "$0" > "$h"
    chmod +x "$h" ;;
hook-impl)
    echo "$(cd "$(dirname "$0")" && pwd)" >> "$RAN_LOG" ;;
esac
"""

MAKEFILE = (
    "TEST_CMD = @echo test\n"
    "TEST_FAST_CMD = @echo test-fast\n"
    "CLEAN_PATHS = dist/\n"
    "override VENDORED_FILES =\n"
    "SYNC_CMD = @true\n"
    "PRE_COMMIT = $(CURDIR)/fake-pc\n"
    "include standard.mk\n"
)


def _git(cwd: pathlib.Path, *args: str, env=None) -> str:
    r = subprocess.run(
        ["git", "-C", str(cwd), *args],
        capture_output=True,
        text=True,
        env=env,
        timeout=60,
    )
    if r.returncode:
        raise AssertionError(f"git {args}: {r.stdout}{r.stderr}")
    return r.stdout


class _Scenario(unittest.TestCase):
    """A main checkout plus one worktree, both set up; subclasses vary std."""

    std_text = STD.read_text(encoding="utf-8")

    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.main = self.tmp / "main"
        self.wt = self.tmp / "wt"
        self.log = self.tmp / "ran.log"
        self.env = {
            k: v
            for k, v in os.environ.items()
            if k not in ("MAKEFLAGS", "GIT_DIR", "GIT_WORK_TREE")
        }
        self.env.update(
            RAN_LOG=str(self.log),
            GIT_AUTHOR_NAME="t",
            GIT_AUTHOR_EMAIL="t@example.invalid",
            GIT_COMMITTER_NAME="t",
            GIT_COMMITTER_EMAIL="t@example.invalid",
        )
        self.main.mkdir()
        _git(self.main, "init", "-q", "-b", "main", env=self.env)
        (self.main / "standard.mk").write_text(self.std_text, "utf-8")
        (self.main / "Makefile").write_text(MAKEFILE, "utf-8")
        (self.main / ".pre-commit-config.yaml").write_text("repos: []\n")
        fake = self.main / "fake-pc"
        fake.write_text(FAKE, "utf-8")
        fake.chmod(0o755)
        _git(self.main, "add", "-A", env=self.env)
        _git(self.main, "commit", "-q", "--no-verify", "-m", "seed",
             env=self.env)
        _git(self.main, "worktree", "add", "-q", str(self.wt), "-b", "b",
             env=self.env)

    def setup_in(self, where: pathlib.Path) -> None:
        r = subprocess.run(
            ["make", "-s", "--no-print-directory", "-C", str(where),
             "setup"],
            capture_output=True, text=True, env=self.env, timeout=120,
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def hook_bytes(self) -> bytes:
        h = _git(self.main, "rev-parse", "--git-path", "hooks/pre-commit",
                 env=self.env).strip()
        return (self.main / h).read_bytes() if not os.path.isabs(h) else (
            pathlib.Path(h).read_bytes()
        )

    def commit_in(self, where: pathlib.Path) -> str:
        """Commit a change in ``where``; return the checkout the hook ran."""
        self.log.write_text("")
        f = where / "change.txt"
        f.write_text(f.read_text() + "x" if f.exists() else "x")
        _git(where, "add", "change.txt", env=self.env)
        _git(where, "commit", "-q", "-m", "c", env=self.env)
        ran = self.log.read_text().split()
        self.assertEqual(len(ran), 1, f"hook ran {ran!r} for one commit")
        return ran[0]

    def invariant_holds(self) -> list[str]:
        """Each way the invariant can break here, as a message."""
        broken = []
        self.setup_in(self.main)
        before = self.hook_bytes()
        self.setup_in(self.wt)
        if self.hook_bytes() != before:
            broken.append("setup in the worktree rewrote the shared hook")
        if self.commit_in(self.main) != str(self.main.resolve()):
            broken.append("a main-checkout commit ran another pre-commit")
        if self.commit_in(self.wt) != str(self.wt.resolve()):
            broken.append("a worktree commit ran another pre-commit")
        _git(self.main, "worktree", "remove", "--force", str(self.wt),
             env=self.env)
        try:
            if self.commit_in(self.main) != str(self.main.resolve()):
                broken.append("after removing the worktree, main ran another")
        except AssertionError as e:
            broken.append(f"after removing the worktree, main failed: {e}")
        return broken


class SetupSharesOneHook(_Scenario):
    """The fixed ``setup``: the invariant holds."""

    def test_setup_in_a_worktree_changes_nothing_for_another(self) -> None:
        self.assertEqual(self.invariant_holds(), [])


class SabotagedSetup(_Scenario):
    """The old ``setup`` (``$(PRE_COMMIT) install``) must break it."""

    std_text = re.sub(
        r"(?m)^setup: (## [^\n]*)\n(?:\t[^\n]*\n)+",
        "setup: \\1\n\t$(SYNC_CMD)\n\t$(PRE_COMMIT) install\n",
        STD.read_text(encoding="utf-8"),
        count=1,
    )

    def test_the_old_setup_is_caught(self) -> None:
        self.assertIn("\t$(PRE_COMMIT) install\n", self.std_text)
        broken = self.invariant_holds()
        self.assertIn(
            "setup in the worktree rewrote the shared hook", broken
        )
        self.assertIn("a main-checkout commit ran another pre-commit", broken)


if __name__ == "__main__":
    unittest.main()
