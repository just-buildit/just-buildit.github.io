"""What standard.mk exports to EVERY recipe of an adopter stays empty.

An exported variable reaches the environment of every recipe the adopter
runs, and that environment has a budget: GNU xargs on msys refuses to start
when the environment plus the command line leave less than LINE_MAX of
argument space. doppler holds its whole Makefile to 3500 added bytes
(test_make_env_budget.py), and the re-vendor of #257 broke it at 3815:
standard.mk exported the hook script (_STD_GIT_HOOK, 976 bytes) and the
hook-types script (_STD_HOOK_TYPES_SH, 1477) to every recipe, though only
`setup` reads them. They are now target-specific exports of the one recipe that reads them.

The case dumps a recipe's environment under a bare makefile and under a
minimal adopter that includes standard.mk, and names what standard.mk
ADDED. Measured on the fix: nothing. A deliberate export to every recipe
belongs in ALLOWED, with the reason and its size, so the cost is a
decision rather than an accident.
"""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
STD = ROOT / "standard.mk"

#: A minimal adopter: the variables standard.mk requires, nothing else.
MAKEFILE = (
    "TEST_CMD = @echo test\n"
    "TEST_FAST_CMD = @echo test-fast\n"
    "CLEAN_PATHS = dist/\n"
    "override VENDORED_FILES =\n"
    "SYNC_CMD = @true\n"
    "include standard.mk\n"
)
# python3, not `env -0`: under test_no_silent_skip's PATH farm the first
# `env` on PATH can be a non-executable (uv's ~/.local/bin/env).
PROBE = (
    "envdump:\n"
    "\t@python3 -c 'import os, sys; sys.stdout.buffer.write("
    "b\"\\0\".join(k.encode() + b\"=\" + v.encode() "
    "for k, v in os.environ.items()))'\n"
)

#: Variables standard.mk may export to every recipe, by name. Empty: a new
#: one is a decision, made here with its reason.
ALLOWED: frozenset[str] = frozenset()


def added_env(std_text: str) -> dict[str, int]:
    """Bytes each variable standard.mk adds to a plain recipe's env."""
    with tempfile.TemporaryDirectory() as t:
        tmp = Path(t)
        probe = tmp / "probe.mk"
        probe.write_text(PROBE, "utf-8")
        bare = tmp / "bare"
        bare.mkdir()
        adopter = tmp / "adopter"
        adopter.mkdir()
        (adopter / "standard.mk").write_text(std_text, "utf-8")
        (adopter / "Makefile").write_text(MAKEFILE, "utf-8")
        env = {"PATH": os.environ["PATH"], "HOME": str(tmp)}

        def dump(cwd: Path, files: list[str]) -> dict[bytes, bytes]:
            r = subprocess.run(
                ["make", "-s", "-C", str(cwd)]
                + [a for f in files for a in ("-f", f)]
                + ["envdump"],
                capture_output=True, env=env, check=True,
            )
            out = {}
            for e in r.stdout.split(b"\0"):
                k, _, v = e.partition(b"=")
                if k:
                    out[k] = v
            return out

        base = dump(bare, [str(probe)])
        full = dump(adopter, ["Makefile", str(probe)])
    return {
        k.decode(): len(k) + len(v) + 2
        for k, v in full.items()
        if base.get(k) != v
    }


class EveryRecipeEnvironment(unittest.TestCase):
    def test_standard_mk_exports_nothing_to_every_recipe(self):
        added = added_env(STD.read_text("utf-8"))
        extra = {k: n for k, n in added.items() if k not in ALLOWED}
        self.assertEqual(
            extra, {},
            f"standard.mk exports {sum(extra.values())} bytes to every "
            f"recipe of an adopter: {extra}. Make the export "
            "target-specific (`<target>: export VAR := $(VAR)`), or add it "
            "to ALLOWED with its reason.",
        )

    def test_a_global_hook_export_is_caught(self):
        """The #257 shape: `export _STD_GIT_HOOK` at file scope."""
        text = STD.read_text("utf-8")
        old = (
            "setup .std-lint-hook: export _STD_GIT_HOOK = "
            "$(_STD_GIT_HOOK_TEXT)\n"
        )
        self.assertEqual(text.count(old), 1, "the fix moved; update this")
        added = added_env(
            text.replace(old, "export _STD_GIT_HOOK = $(_STD_GIT_HOOK_TEXT)\n")
        )
        self.assertIn("_STD_GIT_HOOK", added)


if __name__ == "__main__":
    unittest.main()
