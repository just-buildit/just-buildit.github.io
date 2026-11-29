"""`make setup` where pre-commit is a PATH tool and there is no project (#262).

#257's ``setup`` reads the config's hook types through pre-commit's own
loader, in ``PRE_COMMIT_PYTHON``, which defaults to ``$(DEV_RUN) python``.
In a repo with no ``pyproject.toml`` -- the owner's ``~/.claude`` -- that is
a bare interpreter without ``pre_commit``, while ``PRE_COMMIT``
(``$(DEV_RUN) pre-commit``) resolves off PATH to a uv tool, so ``setup``
failed before writing any hook:
``ModuleNotFoundError: No module named 'pre_commit'``.

Now, when ``PRE_COMMIT_PYTHON`` cannot import ``pre_commit``, the loader runs
in the interpreter of the pre-commit on PATH, read off its entry script:
the shebang, or under ``#!/bin/sh`` the ``'''exec' "<python>"`` line a path
too long for a shebang is written as. Anything else fails, naming the fix.

The fixture is that repo: no ``pyproject.toml``; ``DEV_RUN`` stands in for
``uv run --group dev`` with no project (its ``python`` is a bare, site-less
``python3``; anything else runs off PATH); and pre-commit is only on PATH,
an entry script in a real venv (``python3 -m venv``) whose site-packages
hold a ``pre_commit.clientlib`` that reads the config. The config is JSON,
which is YAML, and declares ``pre-commit`` and ``pre-push``.

``Sabotaged*`` runs the plain case against a standard.mk with the old
default restored and requires it to FAIL. Stdlib only; needs git, bash,
GNU make and ``python3 -m venv``.
"""

from __future__ import annotations

import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
FIXED = (ROOT / "standard.mk").read_text(encoding="utf-8")

STUB = (
    "import json\n"
    "def load_config(path):\n"
    "    with open(path) as f:\n"
    "        return json.load(f)\n"
)

#: `uv run --group dev` with no project: `python` is a bare interpreter
#: (site-less, so no pre_commit whatever this machine has installed), and
#: any other command is the one on PATH.
DEV_RUN = (
    "#!/bin/sh\n"
    'if [ "$1" = python ]; then shift; exec python3 -I -S "$@"; fi\n'
    'exec "$@"\n'
)

MAKEFILE = (
    "TEST_CMD = @echo test\n"
    "TEST_FAST_CMD = @echo test-fast\n"
    "CLEAN_PATHS = dist/\n"
    "override VENDORED_FILES =\n"
    "SYNC_CMD = @true\n"
    "DEV_RUN = $(CURDIR)/bin/devrun\n"
    "include standard.mk\n"
)

CONFIG = {
    "default_install_hook_types": ["pre-commit", "pre-push"],
    "repos": [],
}


def old_default() -> str:
    """The hook types read in PRE_COMMIT_PYTHON only, as #257 shipped."""
    new, n = re.subn(
        r"^_STD_HOOK_TYPES = .*?fi\n",
        "_STD_HOOK_TYPES = $(PRE_COMMIT_PYTHON) -c '$(_STD_HOOK_LOADER)'\n",
        FIXED,
        count=1,
        flags=re.M | re.S,
    )
    if n != 1:
        raise AssertionError("sabotage pattern no longer matches")
    return new


class _Repo(unittest.TestCase):
    def std(self) -> str:
        return FIXED

    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.repo = self.tmp / "repo"
        (self.repo / "bin").mkdir(parents=True)
        (self.repo / "standard.mk").write_text(self.std(), encoding="utf-8")
        (self.repo / "Makefile").write_text(MAKEFILE, encoding="utf-8")
        (self.repo / ".pre-commit-config.yaml").write_text(
            json.dumps(CONFIG), encoding="utf-8"
        )
        devrun = self.repo / "bin" / "devrun"
        devrun.write_text(DEV_RUN, encoding="utf-8")
        devrun.chmod(0o755)
        self.toolbin = self.tmp / "toolbin"
        self.toolbin.mkdir()
        # Never this machine's own pre-commit: the tool on PATH is the
        # fixture's. Every other executable on PATH is linked into one
        # private directory, the first of a name winning as on PATH, since a
        # pre-commit can sit beside python3 (a uv or pipx bin directory)
        # where no subset of the PATH directories drops it alone.
        sysbin = self.tmp / "sysbin"
        sysbin.mkdir()
        for d in os.environ.get("PATH", "").split(os.pathsep):
            if not os.path.isdir(d):
                continue
            for name in sorted(os.listdir(d)):
                link = sysbin / name
                if name != "pre-commit" and not os.path.lexists(link):
                    link.symlink_to(os.path.join(d, name))
        self.env = {
            k: v
            for k, v in os.environ.items()
            if k not in ("MAKEFLAGS", "GIT_DIR", "GIT_WORK_TREE", "PATH")
        }
        self.env["PATH"] = os.pathsep.join([str(self.toolbin), str(sysbin)])
        self._run(["git", "init", "-q", "-b", "main"])

    def _run(self, argv):
        return subprocess.run(
            argv,
            cwd=self.repo,
            env=self.env,
            capture_output=True,
            text=True,
            timeout=120,
        )

    def tool(self, where: pathlib.Path, stub: str = STUB) -> pathlib.Path:
        """A pre-commit venv at *where*; returns its interpreter."""
        subprocess.run(
            [sys.executable, "-m", "venv", "--without-pip", str(where)],
            check=True,
            capture_output=True,
        )
        py = where / "bin" / "python"
        site = subprocess.run(
            [str(py), "-c", "import sysconfig; print(sysconfig.get_paths()"
             "['purelib'])"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
        pkg = pathlib.Path(site) / "pre_commit"
        pkg.mkdir(parents=True)
        (pkg / "__init__.py").write_text("")
        (pkg / "clientlib.py").write_text(stub)
        return py

    def entry(self, text: str) -> None:
        pc = self.toolbin / "pre-commit"
        pc.write_text(text, encoding="utf-8")
        pc.chmod(0o755)

    def setup_(self, *args: str):
        return self._run(["make", "-s", "setup", *args])

    def hooks(self) -> "dict[str, str]":
        d = self.repo / ".git" / "hooks"
        return {
            t: (d / t).read_text(encoding="utf-8")
            for t in ("pre-commit", "pre-push")
            if (d / t).is_file()
        }

    def assert_neutral_hooks(self, r) -> None:
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        got = self.hooks()
        self.assertEqual(sorted(got), ["pre-commit", "pre-push"], r.stdout)
        for t, text in got.items():
            self.assertIn("pre-commit-hook-impl", text, t)
            self.assertNotIn("INSTALL_PYTHON", text, t)


class SetupFindsThePathTool(_Repo):
    def test_the_bare_interpreter_cannot_import_pre_commit(self):
        # The premise: without it the plain case is not the plain case.
        r = self._run(["bin/devrun", "python", "-c", "import pre_commit"])
        self.assertNotEqual(r.returncode, 0, "the fixture's python imports it")

    def test_a_shebang_names_the_tool_interpreter(self):
        py = self.tool(self.tmp / "tool")
        self.entry(f"#!{py}\nraise SystemExit('not run by setup')\n")
        self.assert_neutral_hooks(self.setup_())

    def test_a_long_path_written_as_an_exec_line(self):
        # Past a shebang's length limit, uv and pip write a trampoline.
        deep = self.tmp.joinpath(*["d" * 40] * 4) / "tool"
        py = self.tool(deep)
        self.assertGreater(len(str(py)), 127)
        self.entry(
            "#!/bin/sh\n"
            f"'''exec' \"{py}\" \"$0\" \"$@\"\n"
            "' '''\n"
            "raise SystemExit('not run by setup')\n"
        )
        self.assert_neutral_hooks(self.setup_())

    def test_a_project_interpreter_that_imports_it_comes_first(self):
        # The PATH tool is the fallback, never the first answer: here it
        # would fail if it were asked.
        proj = self.tool(self.tmp / "proj")
        refuse = "def load_config(path):\n    raise SystemExit('PATH tool')\n"
        bad = self.tool(self.tmp / "tool", refuse)
        self.entry(f"#!{bad}\nraise SystemExit('not run by setup')\n")
        self.assert_neutral_hooks(self.setup_(f"PRE_COMMIT_PYTHON={proj}"))

    def test_an_unreadable_entry_fails_naming_the_fix(self):
        self.entry("#!/bin/sh\necho a shell wrapper\n")
        r = self.setup_()
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn("PRE_COMMIT_PYTHON", r.stderr)
        self.assertEqual(self.hooks(), {})

    def test_no_pre_commit_anywhere_fails_naming_the_fix(self):
        r = self.setup_()
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn("no pre-commit is on PATH", r.stderr)
        self.assertIn("PRE_COMMIT_PYTHON", r.stderr)
        self.assertEqual(self.hooks(), {})


class SabotagedOldDefault(_Repo):
    def std(self) -> str:
        return old_default()

    def test_the_plain_case_is_caught_failing(self):
        py = self.tool(self.tmp / "tool")
        self.entry(f"#!{py}\nraise SystemExit('not run by setup')\n")
        r = self.setup_()
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn("pre_commit", r.stderr)
        self.assertEqual(self.hooks(), {})


if __name__ == "__main__":
    unittest.main()
