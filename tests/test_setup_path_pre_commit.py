"""`make setup` where pre-commit is a PATH tool and there is no project (#262).

#257's ``setup`` reads the config's hook types through pre-commit's own
loader, in ``PRE_COMMIT_PYTHON``, which defaults to ``$(DEV_RUN) python``.
In a repo with no ``pyproject.toml`` -- the owner's ``~/.claude`` -- that is
a bare interpreter without ``pre_commit``, while ``PRE_COMMIT``
(``$(DEV_RUN) pre-commit``) resolves off PATH to a uv tool, so ``setup``
failed before writing any hook:
``ModuleNotFoundError: No module named 'pre_commit'``.

Now, when ``PRE_COMMIT_PYTHON`` cannot import ``pre_commit`` and
``PRE_COMMIT`` is that PATH tool, the loader runs in the interpreter of the
pre-commit on PATH, read off the entry script its installer wrote.

The entry scripts here are the installers' own, never written by hand: a
wheel (built below with the stdlib) carries a stub ``pre_commit`` and a
``pre-commit`` console script, and uv (``uv pip install``) or pip, which
writes scripts with distlib's ScriptMaker (in a ``uv venv --seed``),
installs it. A short path gets a shebang. A long path, or one with a space,
gets ``#!/bin/sh`` and an ``'''exec'`` line, whose interpreter uv
single-quotes and pip leaves bare or double-quotes: each form is installed
for real.

The fixture repo has no ``pyproject.toml``; ``DEV_RUN`` stands in for
``uv run --group dev`` with no project (``python`` is a bare, site-less
``python3``; anything else runs off PATH); and the PATH is every executable
on this machine's PATH but ``pre-commit``, linked into one directory, then
the fixture's own tool.

``Sabotaged*`` runs the plain case against #257's default, which must fail.
Stdlib only; needs git, bash, GNU make and uv (CI installs the pinned one).
A missing uv fails, naming it, and never skips.
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
FIXED = (ROOT / "standard.mk").read_text(encoding="utf-8")

STUB = (
    "import json\n"
    "def load_config(path):\n"
    "    with open(path) as f:\n"
    "        return json.load(f)\n"
)
REFUSE = "def load_config(path):\n    raise SystemExit('PATH tool asked')\n"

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

#: Over the 127 bytes a shebang may hold, so installers write the exec line.
LONG = ("d" * 60, "e" * 60)


def old_default() -> str:
    """The hook types read in PRE_COMMIT_PYTHON only, as #257 shipped."""
    new, n = re.subn(
        r"^define _STD_HOOK_TYPES_SH_TEXT\n.*?^_STD_HOOK_TYPES = [^\n]*\n",
        "_STD_HOOK_TYPES = $(PRE_COMMIT_PYTHON) -c '$(_STD_HOOK_LOADER)'\n",
        FIXED,
        count=1,
        flags=re.M | re.S,
    )
    if n != 1:
        raise AssertionError("sabotage pattern no longer matches")
    return new


def wheel(where: pathlib.Path, clientlib: str) -> pathlib.Path:
    """A wheel holding a ``pre_commit`` package and a console script."""
    files = {
        "pre_commit/__init__.py": "",
        "pre_commit/clientlib.py": clientlib,
        "pre_commit/main.py": "def main():\n    return 0\n",
        "pre_commit-0.0.1.dist-info/METADATA": (
            "Metadata-Version: 2.1\nName: pre-commit\nVersion: 0.0.1\n"
        ),
        "pre_commit-0.0.1.dist-info/WHEEL": (
            "Wheel-Version: 1.0\nGenerator: test\nRoot-Is-Purelib: true\n"
            "Tag: py3-none-any\n"
        ),
        "pre_commit-0.0.1.dist-info/entry_points.txt": (
            "[console_scripts]\npre-commit = pre_commit.main:main\n"
        ),
    }
    where.mkdir(parents=True, exist_ok=True)
    whl = where / "pre_commit-0.0.1-py3-none-any.whl"
    record = []
    with zipfile.ZipFile(whl, "w") as z:
        for name, text in files.items():
            data = text.encode()
            z.writestr(name, data)
            digest = hashlib.sha256(data).digest()
            b64 = base64.urlsafe_b64encode(digest).rstrip(b"=").decode()
            record.append(f"{name},sha256={b64},{len(data)}")
        rec = "pre_commit-0.0.1.dist-info/RECORD"
        z.writestr(rec, "\n".join(record + [f"{rec},,"]) + "\n")
    return whl


def _ok(argv: "list[str]") -> None:
    r = subprocess.run(argv, capture_output=True, text=True, timeout=300)
    if r.returncode:
        raise AssertionError(f"{argv}: {r.stdout}{r.stderr}")


class _Repo(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        # Fail, never skip: unittest reports a skip as OK (#121).
        cls.uv = shutil.which("uv")
        if cls.uv is None:
            raise RuntimeError(
                "uv is not on PATH: these tests install pre-commit's entry "
                "scripts with the real installers (uv, and pip in a seeded "
                "uv venv). Install uv."
            )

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

    # ── the tools, installed for real ────────────────────────────────────

    def uv_tool(self, venv: pathlib.Path, clientlib: str = STUB) -> str:
        """pre-commit installed by uv into *venv*; its entry, on PATH."""
        whl = wheel(self.tmp / "whl-uv", clientlib)
        _ok([self.uv, "venv", "-q", "--python", sys.executable, str(venv)])
        _ok([self.uv, "pip", "install", "-q", "--offline", "--no-index",
             "--python", str(venv / "bin" / "python"), str(whl)])
        return self.on_path(venv)

    def pip_tool(self, venv: pathlib.Path) -> str:
        """pre-commit installed by pip (distlib's ScriptMaker)."""
        whl = wheel(self.tmp / "whl-pip", STUB)
        _ok([self.uv, "venv", "-q", "--seed", "--python", sys.executable,
             str(venv)])
        _ok([str(venv / "bin" / "python"), "-m", "pip", "install", "-q",
             "--no-index", "--disable-pip-version-check", str(whl)])
        return self.on_path(venv)

    def scriptmaker_tool(self, venv: pathlib.Path) -> str:
        """pip's install, then the entry rewritten by distlib's ScriptMaker
        given the raw interpreter path, as a caller other than pip gives
        it: a path with a space is then left bare."""
        self.pip_tool(venv)
        (self.toolbin / "pre-commit").unlink()
        py = venv / "bin" / "python"
        _ok([str(py), "-c", (
            "import sys\n"
            "from pip._vendor.distlib.scripts import ScriptMaker\n"
            "m = ScriptMaker(None, sys.argv[1])\n"
            "m.executable = sys.argv[2]\n"
            "m.variants = {''}\n"
            "m.clobber = True\n"
            "m.make('pre-commit = pre_commit.main:main')\n"
        ), str(venv / "bin"), str(py)])
        return self.on_path(venv)

    def on_path(self, venv: pathlib.Path) -> str:
        entry = venv / "bin" / "pre-commit"
        (self.toolbin / "pre-commit").symlink_to(entry)
        return entry.read_text(encoding="utf-8")

    def entry(self, text: str) -> None:
        pc = self.toolbin / "pre-commit"
        pc.write_text(text, encoding="utf-8")
        pc.chmod(0o755)

    # ── setup and what it wrote ───────────────────────────────────────────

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

    def assert_named_failure(self, r, *needles: str) -> None:
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn("set PRE_COMMIT_PYTHON", r.stderr)
        for n in needles:
            self.assertIn(n, r.stderr)
        self.assertEqual(self.hooks(), {}, "a failed setup wrote a hook")


class SetupFindsThePathTool(_Repo):
    def test_the_bare_interpreter_cannot_import_pre_commit(self):
        # The premise: without it the plain case is not the plain case.
        r = self._run(["bin/devrun", "python", "-c", "import pre_commit"])
        self.assertNotEqual(r.returncode, 0, "the fixture's python imports it")

    def test_uv_with_a_shebang(self):
        text = self.uv_tool(self.tmp / "tool")
        self.assertTrue(text.startswith("#!/"), text[:80])
        self.assertNotIn("'''exec'", text)
        r = self.setup_()
        self.assert_neutral_hooks(r)
        # The fallback says it was taken, and why (the probe's last line).
        self.assertIn("reading the hook types with", r.stderr)
        self.assertIn("No module named 'pre_commit'", r.stderr)

    def test_uv_at_a_long_path_single_quotes_the_exec_line(self):
        text = self.uv_tool(self.tmp.joinpath(*LONG) / "tool")
        self.assertIn("\n'''exec' '/", text)
        self.assert_neutral_hooks(self.setup_())

    def test_uv_at_a_path_with_a_space(self):
        text = self.uv_tool(self.tmp / "a tool" / "venv")
        self.assertIn("\n'''exec' '/", text)
        self.assert_neutral_hooks(self.setup_())

    def test_pip_at_a_long_path_leaves_the_exec_line_bare(self):
        text = self.pip_tool(self.tmp.joinpath(*LONG) / "tool")
        self.assertRegex(text, r"\n'''exec' /\S+ \"\$0\"")
        self.assert_neutral_hooks(self.setup_())

    def test_pip_at_a_path_with_a_space_double_quotes_it(self):
        text = self.pip_tool(self.tmp / "a tool" / "venv")
        self.assertIn("\n'''exec' \"/", text)
        self.assert_neutral_hooks(self.setup_())

    def test_scriptmaker_leaves_a_path_with_a_space_bare(self):
        text = self.scriptmaker_tool(self.tmp / "sp ace" / "venv")
        self.assertRegex(text, r"\n'''exec' /\S+ \S+ \"\$0\" \"\$@\"\n")
        self.assert_neutral_hooks(self.setup_())

    def test_a_project_interpreter_that_imports_it_comes_first(self):
        # The PATH tool is the fallback, never the first answer: here its
        # loader would fail if it were asked.
        proj = self.tmp / "proj"
        self.uv_tool(proj)
        (self.toolbin / "pre-commit").unlink()
        self.uv_tool(self.tmp / "tool", REFUSE)
        r = self.setup_(f"PRE_COMMIT_PYTHON={proj / 'bin' / 'python'}")
        self.assert_neutral_hooks(r)
        self.assertNotIn("reading the hook types with", r.stderr)

    def test_a_shell_shim_is_not_handed_python(self):
        # pyenv and asdf shims run under bash, not Python.
        for shebang in ("#!/usr/bin/env bash", "#!/bin/bash",
                        "#!/usr/bin/env sh"):
            with self.subTest(shebang=shebang):
                self.entry(f"{shebang}\nexec true\n")
                r = self.setup_()
                self.assert_named_failure(r, "neither can")
                self.assertNotIn("syntax error", r.stderr)

    def test_a_python_without_pre_commit_fails_naming_the_fix(self):
        self.entry(f"#!{sys.executable} -I -S\nraise SystemExit(0)\n")
        self.assert_named_failure(self.setup_(), "neither can")

    def test_a_pre_commit_that_is_not_the_path_tool_fails(self):
        # `uvx pre-commit` runs another pre-commit than the PATH one: its
        # interpreter is not readable here, so setup must not guess.
        self.uv_tool(self.tmp / "tool")
        r = self.setup_("PRE_COMMIT=uvx pre-commit")
        self.assert_named_failure(r, "is not the pre-commit on PATH")

    def test_an_entry_naming_no_interpreter_fails(self):
        self.entry("echo not a script\n")
        self.assert_named_failure(self.setup_(), "names no interpreter")

    def test_no_pre_commit_anywhere_fails_naming_the_fix(self):
        self.assert_named_failure(self.setup_(), "no pre-commit is on PATH")


class SabotagedOldDefault(_Repo):
    def std(self) -> str:
        return old_default()

    def test_the_plain_case_is_caught_failing(self):
        self.uv_tool(self.tmp / "tool")
        r = self.setup_()
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn("pre_commit", r.stderr)
        self.assertEqual(self.hooks(), {})


if __name__ == "__main__":
    unittest.main()
