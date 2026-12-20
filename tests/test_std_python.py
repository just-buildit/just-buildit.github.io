"""Every vendored Python script runs under ``STD_PYTHON`` (#327).

``standard.mk`` used to run its scripts with a literal ``python3``. On a
Windows box with Python from winget, ``python3`` is the Microsoft Store
alias stub (doppler-dsp/doppler#3694), and an adopter could not change it:
the file is vendored verbatim. Now one variable, ``STD_PYTHON ?= python3``,
names the interpreter, and an adopter sets it before or after the include,
to one word or several (``py -3``, ``uv run python``).

Three things hold that:

* ``LiteralPython3`` is the gate: no line of ``standard.mk`` outside a
  comment names ``python3`` except the one default, and
  ``scripts/release-watch.sh`` names it only as its own default. A new
  recipe written with a bare ``python3`` fails here, naming the line.
* ``ThroughTheStub`` runs the real targets in a hermetic adopter whose
  Makefile sets ``STD_PYTHON`` AFTER the include to a two-word recording
  stub, with a ``python3`` first on ``PATH`` that exits 1. Each target that
  runs a vendored script must reach the stub, with the stub's extra word
  first, and never the failing ``python3``.
* ``ReleaseWatch`` executes release-watch.sh's own interpreter line, read
  from the script, for an unset, one-word and two-word ``STD_PYTHON``.

Stdlib only; needs GNU make, git and bash.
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
WATCH = ROOT / "scripts" / "release-watch.sh"
WORD = re.compile(r"\bpython3\b")


def posix_bash() -> "str | None":
    """The first bash on PATH that is not one of WSL's launchers.

    On Windows, System32 and the Store's WindowsApps both hold a
    ``bash.exe`` that starts WSL, which runs the line in another system
    with none of this environment. Measured on Windows 11 ARM64: with
    WindowsApps first on PATH (as on a winget box, #327) a bare
    ``which("bash")`` is WSL's, and every word read back was empty.
    """
    dirs = [
        d
        for d in os.environ.get("PATH", "").split(os.pathsep)
        if not re.search(r"(?i)[\\/](system32|windowsapps)[\\/]?$", d)
    ]
    return shutil.which("bash", path=os.pathsep.join(dirs))


def uncommented(path: pathlib.Path) -> "list[tuple[int, str]]":
    """``(line number, line)`` for each line that is not a comment.

    A line is a comment when its first non-blank character is ``#``; that
    covers make comments and a recipe's shell comment alike. A ``#`` later
    in a line is left in: inside a recipe it is usually shell text.
    """
    lines = path.read_text(encoding="utf-8").splitlines()
    return [
        (n, line)
        for n, line in enumerate(lines, 1)
        if not line.lstrip().startswith("#")
    ]


class LiteralPython3(unittest.TestCase):
    def test_standard_mk_names_python3_only_as_the_default(self) -> None:
        bad = [
            f"standard.mk:{n}: {line.strip()}"
            for n, line in uncommented(STD)
            if WORD.search(line)
            and not re.fullmatch(r"STD_PYTHON\s*\?=\s*python3\s*", line)
        ]
        self.assertEqual(
            bad,
            [],
            "a literal python3 in standard.mk; run the script with "
            "$(STD_PYTHON) so an adopter can name another interpreter "
            "(#327)",
        )

    def test_standard_mk_still_holds_the_default(self) -> None:
        # The gate's control: the allowed line exists, so the exemption
        # above is not vacuous.
        self.assertTrue(
            any(
                re.fullmatch(r"STD_PYTHON\s*\?=\s*python3\s*", line)
                for _, line in uncommented(STD)
            )
        )

    def test_release_watch_names_python3_only_as_its_default(self) -> None:
        bad = [
            f"release-watch.sh:{n}: {line.strip()}"
            for n, line in uncommented(WATCH)
            if WORD.search(line) and "${STD_PYTHON:-python3}" not in line
        ]
        self.assertEqual(bad, [], "release-watch.sh must run STD_PYTHON")


@unittest.skipUnless(
    shutil.which("make") and shutil.which("git"), "needs make and git"
)
class ThroughTheStub(unittest.TestCase):
    """The targets that run a vendored Python script, run for real."""

    #: target, extra make arguments, the script it must hand the stub.
    TARGETS = (
        ("close-keywords-check", (), "scripts/close-keywords.py"),
        ("self-hosted-check", (), "scripts/ci-runner.py"),
        ("train", ("PRS=1",), "scripts/train.py"),
        ("train-retire", ("TRAIN=1",), "scripts/train.py"),
        ("ci-docs", (), "scripts/ci-docs.py"),
        ("release-verify-ci", (), "scripts/verify-ci.py"),
        ("ci-changes-wiring-check", (), "scripts/ci-gate-name.py"),
        ("ci-image-check", (), "scripts/ci-image.py"),
        ("ci-image-env", (), "scripts/ci-image.py"),
    )

    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.app = self.tmp / "app"
        self.app.mkdir()
        shutil.copy(STD, self.app / "standard.mk")
        subprocess.run(
            ["git", "-C", str(self.app), "init", "-q"], check=True, timeout=60
        )
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        self.log = self.tmp / "calls.log"
        # The interpreter that must never run: first on PATH, exits 1.
        bad = bin_dir / "python3"
        bad.write_text(
            f"#!/bin/sh\necho \"python3 $*\" >> '{self.log}'\nexit 1\n"
        )
        bad.chmod(0o755)
        # The stub records its whole argv, one call per line, and passes.
        stub = bin_dir / "std-py-stub"
        stub.write_text(f"#!/bin/sh\necho \"stub $*\" >> '{self.log}'\n")
        stub.chmod(0o755)
        # HAS_RELEASE, HAS_CI_IMAGE and HAS_CHANGELOG turn on the targets
        # behind them;
        # their required settings only need to be non-empty here. STD_PYTHON
        # is set AFTER the include, as an adopter overriding it would, and to
        # two words, as `py -3` is.
        (self.app / "Makefile").write_text(
            "TEST_CMD = @echo test\n"
            "TEST_FAST_CMD = @echo test-fast\n"
            "CLEAN_PATHS = dist/\n"
            "override VENDORED_FILES =\n"
            "HAS_RELEASE = 1\n"
            "HAS_CI_IMAGE = 1\n"
            "HAS_CHANGELOG = 1\n"
            "CHANGELOG_CODE_PATHS = src/\n"
            "BUMP_VERSION_CMD = true\n"
            "VERSION_PROBES = true\n"
            # What release-watch runs: its recipe's view of STD_PYTHON.
            "RELEASE_WATCH_CMD = @printf '[%s]\\n' \"$$STD_PYTHON\"\n"
            "CI_IMAGE_REPO = true\n"
            "include standard.mk\n"
            # Forward slashes: on Windows a backslash path is dropped by
            # every recipe that goes through sh (#327).
            f"STD_PYTHON = {stub.as_posix()} -3\n"
            "print-changelog-python:\n"
            "\t@echo '$(CHANGELOG_PYTHON)'\n"
            "print-env:\n"
            "\t@printf '[%s]\\n' \"$${STD_PYTHON-unset}\"\n"
        )
        # ci-changes-wiring-check reads the workflow before it hands the
        # jobs to ci-gate-name.py; one job calling changes.yml gets it there.
        wf = self.app / ".github" / "workflows"
        wf.mkdir(parents=True)
        (wf / "ci.yml").write_text(
            "name: CI\non: [pull_request]\njobs:\n"
            "  changes:\n    uses: ./.github/workflows/changes.yml\n"
            "  test:\n    needs: changes\n    runs-on: ubuntu-latest\n"
            "    steps:\n      - run: echo hi\n"
        )
        self.stub = stub.as_posix()
        self.env = {k: v for k, v in os.environ.items() if k != "MAKEFLAGS"}
        self.env["PATH"] = f"{bin_dir}{os.pathsep}{self.env['PATH']}"

    def run_make(self, target: str, *args: str) -> str:
        r = subprocess.run(
            ["make", "-s", "--no-print-directory", "-C", str(self.app),
             target, *args],
            env=self.env,
            capture_output=True,
            text=True,
            timeout=120,
        )
        return f"exit {r.returncode}\n{r.stdout}{r.stderr}"

    def test_each_target_runs_the_stub_never_python3(self) -> None:
        for target, args, script in self.TARGETS:
            with self.subTest(target=target):
                self.log.write_text("")
                out = self.run_make(target, *args)
                calls = self.log.read_text().splitlines()
                self.assertIn(
                    f"stub -3 {script}",
                    " ".join(calls),
                    f"{target} did not run {script} through STD_PYTHON; "
                    f"calls {calls}\n{out}",
                )
                self.assertFalse(
                    [c for c in calls if c.startswith("python3")],
                    f"{target} ran the literal python3: {calls}",
                )

    def test_release_watch_hands_it_to_its_script(self) -> None:
        # Exported to release-watch's recipe, so release-watch.sh (run from
        # RELEASE_WATCH_CMD) reads the adopter's value, set after the
        # include. The trailing space is split away by the script.
        out = self.run_make("release-watch", "VERSION=1.2.3")
        self.assertEqual(
            out.replace(" ]", "]"), f"exit 0\n[{self.stub} -3]\n"
        )

    def test_no_other_recipe_gets_it(self) -> None:
        # Not exported to every recipe: that spends every adopter's
        # environment (#257, tests/test_env_budget.py).
        self.assertEqual(self.run_make("print-env"), "exit 0\n[unset]\n")

    def test_changelog_python_follows_std_python(self) -> None:
        out = self.run_make("print-changelog-python")
        self.assertEqual(out, f"exit 0\n{self.stub} -3\n")


@unittest.skipUnless(posix_bash(), "needs a POSIX bash")
class ReleaseWatch(unittest.TestCase):
    """release-watch.sh's own interpreter line, executed."""

    def words(self, value: "str | None") -> "list[str]":
        line = next(
            line
            for _, line in uncommented(WATCH)
            if "${STD_PYTHON:-python3}" in line
        )
        env = {k: v for k, v in os.environ.items() if k != "STD_PYTHON"}
        if value is not None:
            env["STD_PYTHON"] = value
        out = subprocess.run(
            # Not a bare "bash": Windows looks in System32 before PATH, and
            # both System32's and WindowsApps' bash.exe start WSL.
            [
                str(posix_bash()),
                "-c",
                line + '\nprintf "%s\\n" "${STD_PY[@]}"',
            ],
            env=env,
            capture_output=True,
            text=True,
            check=True,
            timeout=60,
        ).stdout
        return out.splitlines()

    def test_unset_is_python3(self) -> None:
        self.assertEqual(self.words(None), ["python3"])

    def test_one_and_several_words(self) -> None:
        self.assertEqual(self.words("python"), ["python"])
        self.assertEqual(self.words("py -3"), ["py", "-3"])
        # Never globbed: a `*` stays a word, not the directory listing.
        self.assertEqual(self.words("uv run *"), ["uv", "run", "*"])

    def test_verify_ci_runs_under_it(self) -> None:
        text = WATCH.read_text(encoding="utf-8")
        self.assertRegex(text, r'"\$\{STD_PY\[@\]\}" -u "\$VERIFY_CI"')


if __name__ == "__main__":
    unittest.main()
