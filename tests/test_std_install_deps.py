"""``make install-deps`` runs ``jrx``, or ``jbx`` on an older box (#346).

just-bashit became just-runit and its runner ``jbx`` became ``jrx``. A box
set up before that has only ``jbx``, which runs the same ``install-deps``, so
the recipe uses it rather than fetching the installer again. A box with
neither fetches it, and then has ``jrx``.

Each case runs the real recipe with ``PATH`` holding only stubs and the few
tools it needs, so a runner installed on this machine cannot answer. Stdlib
only; needs GNU make.
"""

from __future__ import annotations

import pathlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent


class InstallDeps(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.bin = self.tmp / "bin"
        self.local = self.tmp / "home" / ".local" / "bin"
        self.log = self.tmp / "log"
        self.bin.mkdir()
        self.local.mkdir(parents=True)
        for tool in ("sh", "bash", "make", "cat", "chmod", "git", "sed",
                     "grep", "awk", "tr", "sort", "head", "cut", "uname",
                     "dirname", "basename", "env", "python3"):
            real = shutil.which(tool)
            if real:
                (self.bin / tool).symlink_to(real)
        shutil.copy(ROOT / "standard.mk", self.tmp / "standard.mk")
        (self.tmp / "Makefile").write_text(
            "TEST_CMD = true\nTEST_FAST_CMD = true\nCLEAN_PATHS = x\n"
            "include standard.mk\n"
        )
        # The installer `curl … | bash` would run: it logs, and leaves jrx.
        self.stub(
            self.bin / "curl",
            f"echo 'echo fetched >> \"{self.log}\"; "
            f"printf \"#!/bin/sh\\necho jrx \\$* >> {self.log}\\n\" "
            f"> \"{self.local}/jrx\"; chmod +x \"{self.local}/jrx\"'",
        )

    @staticmethod
    def stub(path: pathlib.Path, body: str) -> None:
        path.write_text(f"#!/bin/sh\n{body}\n")
        path.chmod(0o755)

    def runner(self, where: pathlib.Path, name: str, rc: int = 0) -> None:
        """Install a stub runner that logs its name and arguments."""
        self.stub(where / name, f'echo {name} "$@" >> "{self.log}"; exit {rc}')

    def make(self) -> "tuple[int, list[str]]":
        r = subprocess.run(
            ["make", "install-deps"],
            cwd=self.tmp,
            env={"PATH": str(self.bin), "HOME": str(self.tmp / "home")},
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.err = r.stderr
        log = self.log.read_text().splitlines() if self.log.exists() else []
        return r.returncode, log

    def test_jrx_is_preferred(self) -> None:
        self.runner(self.bin, "jrx")
        self.runner(self.bin, "jbx")
        self.assertEqual(self.make(), (0, ["jrx install-deps"]))

    def test_a_box_with_only_jbx_uses_it_and_fetches_nothing(self) -> None:
        self.runner(self.bin, "jbx")
        self.assertEqual(self.make(), (0, ["jbx install-deps"]))

    def test_a_box_with_neither_fetches_the_installer_and_runs_jrx(
        self,
    ) -> None:
        self.assertEqual(self.make(), (0, ["fetched", "jrx install-deps"]))

    def test_a_failing_install_fails_the_target(self) -> None:
        for name in ("jbx", "jrx"):
            with self.subTest(runner=name):
                self.runner(self.bin, name, rc=3)
                rc, log = self.make()
                self.assertNotEqual(rc, 0)
                self.assertEqual(log[-1], f"{name} install-deps")


class PwshLib(unittest.TestCase):
    """pwsh-lib.sh finds windows.sh in both layouts that vendor it."""

    def test_windows_sh_is_found_in_each_layout(self) -> None:
        for where in ("jbs", "src/just_runit"):
            with self.subTest(layout=where), \
                    tempfile.TemporaryDirectory() as d:
                root = pathlib.Path(d)
                (root / "scripts").mkdir()
                (root / where).mkdir(parents=True)
                (root / where / "windows.sh").write_text("")
                shutil.copy(ROOT / "scripts" / "pwsh-lib.sh", root / "scripts")
                r = subprocess.run(
                    ["bash", "-c", ". scripts/pwsh-lib.sh; _pwsh_windows_sh"],
                    cwd=root, capture_output=True, text=True, timeout=60,
                )
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertTrue(
                    r.stdout.strip().endswith(f"{where}/windows.sh"), r.stdout
                )


if __name__ == "__main__":
    unittest.main()
