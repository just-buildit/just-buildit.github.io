"""``msvc-env.sh`` asks vswhere for the target's own C++ tools (#342).

The ARM64 compiler is a Visual Studio component of its own, so a Visual Studio
can have it without the x86/x64 one, or the reverse. The script used to ask
for the x86/x64 component whatever the arch: an ARM64-only install was
refused, and an install that could not build for arm64 could be picked.

A Windows runner cannot show this, because its Visual Studio has both. So the
script runs here against stubs on ``PATH``: a ``vswhere`` that knows one
Visual Studio with exactly one component, and a ``cmd.exe`` that answers as
``vcvarsall.bat`` would. ``tests/msvc-env.Tests.ps1`` holds the same cases for
the pwsh twin. Stdlib only; needs bash.
"""

from __future__ import annotations

import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "msvc-env.sh"
PREFIX = "Microsoft.VisualStudio.Component.VC.Tools."

# Prints the install only when asked for the one component it has.
VSWHERE = """#!/bin/sh
for a in "$@"; do
    [ "$a" = "$STUB_HAS" ] && printf 'C:\\\\VS\\r\\n'
done
exit 0
"""

# `cmd.exe //d //c FILE`: the batch file that calls vcvarsall also sets the
# target arch; the one before it is a bare `set`.
CMD = """#!/bin/sh
echo STUB=1
if grep -q vcvarsall "$3"; then echo "VSCMD_ARG_TGT_ARCH=$STUB_TARGET"; fi
"""

CYGPATH = """#!/bin/sh
printf '%s\\n' "$2"
"""


class Component(unittest.TestCase):
    """Which component each arch asks for."""

    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.bin = self.tmp / "bin"
        self.stub(self.bin / "cmd.exe", CMD)
        self.stub(self.bin / "cygpath", CYGPATH)
        self.stub(
            self.tmp / "Microsoft Visual Studio/Installer/vswhere.exe", VSWHERE
        )

    @staticmethod
    def stub(path: pathlib.Path, body: str) -> None:
        """Write ``body`` to ``path`` as an executable."""
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(body)
        path.chmod(0o755)

    def run_env(
        self, arch: str, has: str, target: str
    ) -> subprocess.CompletedProcess[str]:
        """Run the script where Visual Studio has only component ``has``."""
        return subprocess.run(
            ["bash", str(SCRIPT), arch],
            env={
                **os.environ,
                "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
                "ProgramFiles(x86)": str(self.tmp),
                "GITHUB_ENV": str(self.tmp / "github_env"),
                "STUB_HAS": PREFIX + has,
                "STUB_TARGET": target,
            },
            capture_output=True,
            text=True,
            timeout=60,
        )

    def test_each_arch_asks_for_its_own_tools(self) -> None:
        for arch, has, other, target in (
            ("arm64", "ARM64", "x86.x64", "arm64"),
            ("x64_arm64", "ARM64", "x86.x64", "arm64"),
            ("X64_ARM64", "ARM64", "x86.x64", "arm64"),
            ("x64", "x86.x64", "ARM64", "x64"),
            ("x86", "x86.x64", "ARM64", "x86"),
            ("arm64_amd64", "x86.x64", "ARM64", "x64"),
        ):
            with self.subTest(arch=arch, installed=has):
                r = self.run_env(arch, has, target)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertIn(f"msvc-env: {arch} from C:\\VS", r.stdout)
            with self.subTest(arch=arch, installed=other):
                r = self.run_env(arch, other, target)
                self.assertEqual(r.returncode, 1, r.stdout)
                self.assertIn(
                    f"no Visual Studio with the C++ tools for {arch} "
                    f"({PREFIX}{has})",
                    r.stderr,
                )


if __name__ == "__main__":
    unittest.main()
