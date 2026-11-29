"""`make setup` in one worktree does not change what another one runs.

Git worktrees share one hooks directory. ``pre-commit install`` writes each
hook there with an absolute interpreter path baked in (``INSTALL_PYTHON``),
so ``make setup`` in worktree B repointed every checkout's commits at B's
venv, and removing B left them pointing at nothing (doppler-dsp/doppler
#3360). ``setup`` now writes, for every hook type the config declares, one
fixed text that names no interpreter: it runs from the checkout the commit
or push is made in and asks that checkout's own Makefile
(``pre-commit-hook-impl``, which calls its ``PRE_COMMIT``). A checkout whose
``standard.mk`` predates that target falls back to its own
``.venv/bin/pre-commit``, and with neither it fails, naming the cause.

The scenario is a scratch repository with a main checkout, a worktree and a
bare remote. ``PRE_COMMIT`` is a fake with both of pre-commit's faces:
``install`` writes a hook that bakes in the path of the checkout it ran from,
exactly as the real one bakes its interpreter, and ``hook-impl`` records
which checkout ran it and for which hook type. The config declares
``pre-commit`` and ``pre-push``. It is JSON, which is YAML, and
``PRE_COMMIT_PYTHON`` runs standard.mk's own loader code against a stub
``pre_commit.clientlib`` that reads it, so the types come through the same
code a real repo runs.

Each ``Sabotaged*`` class runs a scenario against a standard.mk with one
part of the fix undone and requires it to BREAK, so no test here passes
both ways. Stdlib only; needs git, bash and GNU make.
"""

from __future__ import annotations

import json
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
STD = ROOT / "standard.mk"
FIXED = STD.read_text(encoding="utf-8")

#: The fake pre-commit, committed into the scratch repo so each checkout has
#: its own copy at its own path. `install` bakes that path into the shared
#: hook, as pre-commit bakes INSTALL_PYTHON; `hook-impl` logs who ran.
FAKE = """#!/usr/bin/env python3
import json, os, stat, subprocess, sys
here = os.path.abspath(sys.argv[0])
args = sys.argv[1:]
if args[0] == "install":
    h = subprocess.run(["git", "rev-parse", "--git-path", "hooks/pre-commit"],
                       capture_output=True, text=True, check=True).stdout.strip()
    os.makedirs(os.path.dirname(h) or ".", exist_ok=True)
    with open(h, "w") as f:
        f.write("#!/bin/sh\\nexec %s hook-impl --hook-type=pre-commit -- \\"$@\\"\\n" % here)
    os.chmod(h, os.stat(h).st_mode | stat.S_IXUSR)
elif args[0] == "hook-impl":
    t = next(a.split("=", 1)[1] for a in args if a.startswith("--hook-type="))
    argv = args[args.index("--") + 1:] if "--" in args else []
    stdin = sys.stdin.read() if t == "pre-push" else ""
    checkout = os.path.dirname(os.path.dirname(here))
    with open(os.environ["RAN_LOG"], "a") as f:
        f.write(json.dumps([checkout, t, argv, stdin]) + "\\n")
"""

#: pre_commit.clientlib as far as standard.mk's loader call needs it.
STUB = (
    "import json\n"
    "def load_config(path):\n"
    "    with open(path) as f:\n"
    "        return json.load(f)\n"
)

MAKEFILE = (
    "TEST_CMD = @echo test\n"
    "TEST_FAST_CMD = @echo test-fast\n"
    "CLEAN_PATHS = dist/\n"
    "override VENDORED_FILES =\n"
    "SYNC_CMD = @true\n"
    "PRE_COMMIT = $(CURDIR)/bin/pre-commit\n"
    "PRE_COMMIT_PYTHON = PYTHONPATH=$(STUB_DIR) python3\n"
    "include standard.mk\n"
)

CONFIG = {"default_install_hook_types": ["pre-commit", "pre-push"],
          "repos": []}


def _undo(text: str, pattern: str, repl: str) -> str:
    """``text`` with one part of the fix undone; refuses a stale pattern."""
    new, n = re.subn(pattern, repl, text, count=1, flags=re.M | re.S)
    if n != 1:
        raise AssertionError(f"sabotage pattern no longer matches: {pattern}")
    return new


# The variants are built when a sabotage test runs, never at import: with
# the REAL standard.mk sabotaged by hand, SetupSharesOneHook must still load
# and judge it, rather than the module failing on a pattern that moved.


def old_setup() -> str:
    """setup as it was: pre-commit's own installer."""
    return _undo(
        FIXED,
        r"^setup: (## [^\n]*)\n(?:\t[^\n]*\n)+",
        "setup: \\1\n\t$(SYNC_CMD)\n\t$(PRE_COMMIT) install\n",
    )


def only_pre_commit() -> str:
    """The config's types ignored: pre-commit only."""
    return _undo(
        FIXED,
        r"^\t@types=\$\$\(\$\(_STD_HOOK_TYPES\)\) \|\| exit 1; \\$",
        "\t@types=pre-commit; \\\\",
    )


def no_fallback() -> str:
    """The hook without its fallback to the checkout's own venv."""
    return _undo(
        FIXED,
        r'^if \[ -x "\$\$top/\.venv/bin/pre-commit" \]; then\n.*?\nfi\n',
        "",
    )


def flattened_args() -> str:
    """git's args flattened to "$*" and expanded by make, as before."""
    text = _undo(
        FIXED,
        r"^    args=\n    for a in .*?\n    done\n.*?exec make -s "
        r"--no-print-directory pre-commit-hook-impl\n",
        "    exec make -s --no-print-directory pre-commit-hook-impl \\\\\n"
        "        STD_HOOK_DIR=\"$$here\" STD_HOOK_TYPE=\"$$type\" "
        "STD_HOOK_ARGS=\"$$*\"\n",
    )
    return _undo(
        text,
        r"^pre-commit-hook-impl: ([^\n]*)\n(?:\t[^\n]*\n)+",
        "pre-commit-hook-impl: \\1\n"
        "\t@$(PRE_COMMIT) hook-impl --config=.pre-commit-config.yaml \\\\\n"
        "\t    --hook-type=\"$(or $(STD_HOOK_TYPE),pre-commit)\" \\\\\n"
        "\t    --hook-dir \"$(STD_HOOK_DIR)\" -- $(STD_HOOK_ARGS)\n",
    )


#: The adopter sets PRE_COMMIT_PYTHON AFTER the include, as a Makefile
#: that overrides a standard.mk default naturally does.
LATE = MAKEFILE.replace(
    "PRE_COMMIT_PYTHON = PYTHONPATH=$(STUB_DIR) python3\n", ""
) + "PRE_COMMIT_PYTHON = PYTHONPATH=$(STUB_DIR) python3\n"


def parse_time_exports() -> str:
    """The setup exports as `:=`: expanded where standard.mk is parsed."""
    text = FIXED
    for var in ("_STD_GIT_HOOK", "_STD_HOOK_TYPES_SH"):
        text = _undo(
            text,
            rf"^setup: export {var} = \$\({var}_TEXT\)$",
            f"setup: export {var} := $$({var}_TEXT)",
        )
    return text


def predates() -> str:
    """A standard.mk from before pre-commit-hook-impl, as an older branch has:
    no rule, and not listed either. (Listed with no rule, it would be a phony
    target make calls up to date, which no real older file is.)"""
    text = _undo(
        old_setup(), r"^pre-commit-hook-impl: [^\n]*\n(?:\t[^\n]*\n)+", ""
    )
    text = _undo(text, r"^STD_TARGETS \+= pre-commit-hook-impl\n", "")
    return _undo(text, r"\|pre-commit-hook-impl\|", "|")

def _git(cwd: pathlib.Path, *args: str, env=None, check=True):
    r = subprocess.run(
        ["git", "-C", str(cwd), *args],
        capture_output=True,
        text=True,
        env=env,
        timeout=60,
    )
    if check and r.returncode:
        raise AssertionError(f"git {args}: {r.stdout}{r.stderr}")
    return r


class _Scenario(unittest.TestCase):
    """A main checkout, a worktree and a bare remote, against ``std()``."""

    def std(self) -> str:
        return FIXED

    def makefile(self) -> str:
        return MAKEFILE

    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.main = self.tmp / "main"
        self.wt = self.tmp / "wt"
        self.log = self.tmp / "ran.log"
        stub = self.tmp / "stub" / "pre_commit"
        stub.mkdir(parents=True)
        (stub / "__init__.py").write_text("")
        (stub / "clientlib.py").write_text(STUB)
        self.env = {
            k: v
            for k, v in os.environ.items()
            if k not in ("MAKEFLAGS", "GIT_DIR", "GIT_WORK_TREE")
        }
        self.env.update(
            RAN_LOG=str(self.log),
            STUB_DIR=str(stub.parent),
            GIT_AUTHOR_NAME="t",
            GIT_AUTHOR_EMAIL="t@example.invalid",
            GIT_COMMITTER_NAME="t",
            GIT_COMMITTER_EMAIL="t@example.invalid",
        )
        # a space and a `$`: what flattening or make expansion would break
        self.remote = self.tmp / "remote $X with space.git"
        remote = self.remote
        _git(self.tmp, "init", "-q", "--bare", str(remote), env=self.env)
        self.main.mkdir()
        _git(self.main, "init", "-q", "-b", "main", env=self.env)
        (self.main / "standard.mk").write_text(self.std(), "utf-8")
        (self.main / "Makefile").write_text(self.makefile(), "utf-8")
        (self.main / ".pre-commit-config.yaml").write_text(
            json.dumps(CONFIG) + "\n"
        )
        fake = self.main / "bin" / "pre-commit"
        fake.parent.mkdir()
        fake.write_text(FAKE, "utf-8")
        fake.chmod(0o755)
        _git(self.main, "add", "-A", env=self.env)
        _git(self.main, "commit", "-q", "--no-verify", "-m", "seed",
             env=self.env)
        _git(self.main, "remote", "add", "origin", str(remote), env=self.env)
        _git(self.main, "worktree", "add", "-q", str(self.wt), "-b", "b",
             env=self.env)

    def setup_in(self, where: pathlib.Path) -> None:
        r = subprocess.run(
            ["make", "-s", "--no-print-directory", "-C", str(where),
             "setup"],
            capture_output=True, text=True, env=self.env, timeout=120,
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def hooks(self) -> dict[str, bytes]:
        """The shared hooks directory's contents, by file name."""
        d = _git(self.main, "rev-parse", "--git-path", "hooks",
                 env=self.env).stdout.strip()
        d = pathlib.Path(d) if os.path.isabs(d) else self.main / d
        return {f.name: f.read_bytes() for f in d.iterdir()
                if not f.name.endswith(".sample")}

    def ran(self, *git_args: str, where: pathlib.Path):
        """Run git in ``where``; return (rc, stderr, [(checkout, type)])."""
        self.log.write_text("")
        r = _git(where, *git_args, env=self.env, check=False)
        self.records = [json.loads(l) for l in self.log.read_text()
                        .splitlines() if l]
        rows = [(c, t) for c, t, _, _ in self.records]
        return r.returncode, r.stderr, rows

    def commit(self, where: pathlib.Path):
        f = where / "change.txt"
        f.write_text((f.read_text() if f.exists() else "") + "x")
        _git(where, "add", "change.txt", env=self.env)
        return self.ran("commit", "-q", "-m", "c", where=where)

    def push_exact(self, where: pathlib.Path, ran_in: str) -> list[str]:
        """Push HEAD from ``where``: hook-impl must see git's argv and stdin.

        pre-push gets the remote's name and URL as arguments and one ref
        line on stdin, `<local ref> <local sha> <remote ref> <remote sha>`:
        pushing `HEAD` names the local ref HEAD, and a new branch's remote
        sha is all zeros."""
        branch = _git(where, "rev-parse", "--abbrev-ref", "HEAD",
                      env=self.env).stdout.strip()
        sha = _git(where, "rev-parse", "HEAD", env=self.env).stdout.strip()
        rc, err, rows = self.ran("push", "-q", "origin", "HEAD", where=where)
        want = [ran_in, "pre-push", ["origin", str(self.remote)],
                f"HEAD {sha} refs/heads/{branch} {'0' * 40}\n"]
        if rc or self.records != [want]:
            return [f"a push from {where.name} gave {self.records} "
                    f"not [{want}] ({err.strip()})"]
        return []

    def shared_invariant(self) -> list[str]:
        """Each way `setup in B changes A` shows here, as a message."""
        broken = []
        main, wt = str(self.main.resolve()), str(self.wt.resolve())
        self.setup_in(self.main)
        before = self.hooks()
        self.setup_in(self.wt)
        if self.hooks() != before:
            broken.append("setup in the worktree rewrote the shared hooks")
        rc, err, rows = self.commit(self.main)
        if rc or rows != [(main, "pre-commit")]:
            broken.append(f"a main-checkout commit ran {rows} ({err.strip()})")
        rc, err, rows = self.commit(self.wt)
        if rc or rows != [(wt, "pre-commit")]:
            broken.append(f"a worktree commit ran {rows} ({err.strip()})")
        rc, err, rows = self.ran("push", "-q", "origin", "HEAD",
                                 where=self.main)
        if rc or rows != [(main, "pre-push")]:
            broken.append(f"a main-checkout push ran {rows} ({err.strip()})")
        _git(self.main, "worktree", "remove", "--force", str(self.wt),
             env=self.env)
        rc, err, rows = self.commit(self.main)
        if rc or rows != [(main, "pre-commit")]:
            broken.append(
                f"after removing the worktree, main ran {rows} "
                f"({err.strip()})"
            )
        return broken

    def older_branch(self) -> list[str]:
        """A worktree whose branch predates the target: fallback, or a cause."""
        broken = []
        wt = str(self.wt.resolve())
        self.setup_in(self.main)
        (self.wt / "standard.mk").write_text(predates(), "utf-8")
        _git(self.wt, "commit", "-q", "--no-verify", "-am", "older",
             env=self.env)
        venv = self.wt / ".venv" / "bin"
        venv.mkdir(parents=True)
        shutil.copy(self.wt / "bin" / "pre-commit", venv / "pre-commit")
        rc, err, rows = self.commit(self.wt)
        if rc or rows != [(str(self.wt.resolve() / ".venv"), "pre-commit")]:
            broken.append(
                f"an older branch did not fall back to its venv: {rows} "
                f"({err.strip()})"
            )
        broken += self.push_exact(self.wt, str(self.wt.resolve() / ".venv"))
        shutil.rmtree(self.wt / ".venv")
        rc, err, rows = self.commit(self.wt)
        if rc == 0 or rows:
            broken.append(f"with no venv either, the commit went through {rows}")
        if "no pre-commit-hook-impl target and no .venv/bin/pre-commit" not in err:
            broken.append(f"with neither, the cause is not named: {err!r}")
        del wt
        return broken


class SetupSharesOneHook(_Scenario):
    """The fix: setup in one worktree changes nothing for another."""

    def test_every_declared_hook_is_shared_and_runs_its_own_checkout(self):
        self.assertEqual(self.shared_invariant(), [])

    def test_a_push_reaches_hook_impl_exactly(self):
        """git's argv (a URL with a space and a `$`) and stdin, unchanged."""
        self.setup_in(self.main)
        self.assertEqual(
            self.push_exact(self.main, str(self.main.resolve())), []
        )

    def test_both_declared_types_are_installed(self):
        self.setup_in(self.main)
        self.assertLessEqual({"pre-commit", "pre-push"}, set(self.hooks()))

    def test_an_older_branch_falls_back_or_names_the_cause(self):
        self.assertEqual(self.older_branch(), [])


class SabotagedOldSetup(_Scenario):
    """`$(PRE_COMMIT) install` must break the shared invariant."""

    def std(self) -> str:
        return old_setup()

    def test_the_old_setup_is_caught(self):
        broken = self.shared_invariant()
        self.assertIn("setup in the worktree rewrote the shared hooks", broken)
        self.assertTrue(any("main-checkout push" in b for b in broken), broken)


class SabotagedOnlyPreCommit(_Scenario):
    """Ignoring the config's types must lose the pre-push gate."""

    def std(self) -> str:
        return only_pre_commit()

    def test_a_pre_push_gate_is_caught_missing(self):
        broken = self.shared_invariant()
        self.assertTrue(
            any(b.startswith("a main-checkout push ran []") for b in broken),
            broken,
        )


class SabotagedNoFallback(_Scenario):
    """A hook without the venv fallback must fail an older branch."""

    def std(self) -> str:
        return no_fallback()

    def test_an_older_branch_is_caught_failing(self):
        broken = self.older_branch()
        self.assertTrue(
            any(b.startswith("an older branch did not fall back") for b in broken),
            broken,
        )



class SabotagedFlattenedArgs(_Scenario):
    """git's args as "$*" through make must not reach hook-impl exactly."""

    def std(self) -> str:
        return flattened_args()

    def test_a_flattened_push_is_caught(self):
        self.setup_in(self.main)
        broken = self.push_exact(self.main, str(self.main.resolve()))
        self.assertEqual(len(broken), 1, broken)
        self.assertIn("a push from main gave", broken[0])



class SetupReadsLateSettings(_Scenario):
    """A PRE_COMMIT_PYTHON set after the include is the one setup reads."""

    def makefile(self) -> str:
        return LATE

    def test_late_pre_commit_python_installs_every_type(self):
        self.setup_in(self.main)
        self.assertLessEqual({"pre-commit", "pre-push"}, set(self.hooks()))


class SabotagedParseTimeExport(_Scenario):
    """`:=` captures the adopter's settings before it has made them."""

    def std(self) -> str:
        return parse_time_exports()

    def makefile(self) -> str:
        return LATE

    def test_a_stale_capture_is_caught(self):
        r = subprocess.run(
            ["make", "-s", "--no-print-directory", "-C", str(self.main),
             "setup"],
            capture_output=True, text=True, env=self.env, timeout=120,
        )
        types = set(self.hooks())
        self.assertTrue(
            r.returncode != 0 or "pre-push" not in types,
            f"setup read the late PRE_COMMIT_PYTHON under `:=`: {types}",
        )


if __name__ == "__main__":
    unittest.main()
