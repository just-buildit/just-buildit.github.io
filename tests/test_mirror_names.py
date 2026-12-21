"""The mirror serves the installers under their new and old names.

just-runit's installers are ``get-jrx.sh`` and ``get-jrx.ps1``; they were
``get-jb.*``, and one-liners with the old address live in READMEs and CI
jobs this repo cannot reach. So ``mirror.yml`` serves both names, and the
old one must fetch the SAME source as the new one: a second source would be
a second copy, free to drift from the installer everyone else gets.

Guarded here, against the workflow text:

1. each old name's URL is exactly its new name's URL;
2. every name the fetch step writes is in the step that sets file modes,
   or it is published 644 and ``bash get-jrx.sh`` style use breaks (#289);
3. ``jbs/`` keeps copies under the old names, made from the new files;
4. nothing is mirrored to ``/just-runit``, which just-runit's own Pages
   site shadows with a 301.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MIRROR = ROOT / ".github/workflows/mirror.yml"

#: New installer name -> the old name that must serve the same file.
RENAMED = {"get-jrx.sh": "get-jb.sh", "get-jrx.ps1": "get-jb.ps1"}


def sources(text: str) -> "dict[str, str]":
    """The fetch step's ``[dest]="url"`` entries.

    >>> sources('x\\n  [a.sh]="https://h/a"\\n  [b]="https://h/b"\\n')
    {'a.sh': 'https://h/a', 'b': 'https://h/b'}
    """
    return dict(re.findall(r'^\s*\[([^\]]+)\]="([^"]+)"', text, re.M))


def moded(text: str) -> "list[str]":
    """The names the set-modes loop walks (``for f in ...; do``)."""
    m = re.search(r"^\s*for f in (.+?); do\s*$", text, re.M)
    return m.group(1).split() if m else []


class MirrorNames(unittest.TestCase):
    def setUp(self) -> None:
        self.text = MIRROR.read_text()
        self.src = sources(self.text)

    def test_fetch_step_is_read(self) -> None:
        # A parse that found nothing would pass every check below.
        self.assertIn("install-deps.sh", self.src)
        self.assertGreaterEqual(len(self.src), 5)

    def test_old_names_fetch_the_new_source(self) -> None:
        for new, old in RENAMED.items():
            with self.subTest(new=new):
                self.assertIn(new, self.src)
                self.assertTrue(self.src[new].endswith("/" + new))
                self.assertEqual(self.src.get(old), self.src[new])

    def test_every_fetched_name_gets_its_mode(self) -> None:
        walked = moded(self.text)
        self.assertIn("jbs/*", walked)
        for dest in self.src:
            with self.subTest(dest=dest):
                self.assertIn(dest, walked)

    def test_no_root_file_a_project_site_shadows(self) -> None:
        # /just-runit/ is the just-runit repo's Pages site; GitHub answers
        # /just-runit with a 301 to it, so a root file of that name is never
        # served, and `curl -L` saves the redirect's HTML instead.
        self.assertNotIn("just-runit", self.src)

    def test_jbs_keeps_old_names_as_copies(self) -> None:
        for new, old in RENAMED.items():
            with self.subTest(old=old):
                cp = rf"cp jbs/{re.escape(new)} jbs/{re.escape(old)}"
                self.assertRegex(self.text, rf"(?m)^\s*{cp}\s*$")


if __name__ == "__main__":
    unittest.main()
