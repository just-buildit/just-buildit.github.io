#!/usr/bin/env python3
"""Serve just-runit's released scripts, and prove that is what is served.

``jrx`` runs its own scripts from this site. What is served must therefore be
what just-runit released, file for file:

``jbs/v<VERSION>/``
    one folder per release from 0.24.0 on, never changed afterwards. That
    release's jrx reads it, and refuses a file that differs from its own list.
``jbs/`` and the installers at the root
    the latest release, for the installers and for a jrx older than 0.24.0.
    ``get-jb.*`` are the installers' old name and hold the same bytes.

``write`` copies one release here; ``mirror.yml`` runs it. ``check`` compares
every served file with just-runit's own tags, by git blob, and CI runs it on
every pull request, so an edit to a served script cannot be merged here: it
has to be released by just-runit first.

Usage
-----
::

    served-scripts.py write TAG [--upstream URL] [--root DIR]
    served-scripts.py check     [--upstream URL] [--root DIR]

Exit status is 0 when done or when everything matches, 1 with one line per
difference, 2 on bad usage or when the upstream cannot be read.
"""

from __future__ import annotations

import argparse
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

UPSTREAM = "https://github.com/just-buildit/just-runit"
SRC = "src/just_runit"

#: The first release whose jrx reads a folder of its own.
FIRST = (0, 24, 0)

#: Installer -> its old name, served with the same bytes.
OLD_NAMES = {"get-jrx.sh": "get-jb.sh", "get-jrx.ps1": "get-jb.ps1"}

#: Served at the site's root as well.
ROOT_FILES = ("get-jrx.sh", "get-jrx.ps1", "install-deps.sh")


def version(tag: str) -> "tuple[int, ...] | None":
    """``v1.2.3`` as numbers, or None for anything else.

    >>> version("v0.24.0")
    (0, 24, 0)
    >>> version("v1.2.3-rc1") is None
    True
    """
    m = re.fullmatch(r"v(\d+)\.(\d+)\.(\d+)", tag)
    return tuple(int(n) for n in m.groups()) if m else None


def served(name: str) -> bool:
    """Is a file of just-runit's package one the site serves?

    >>> [served(n) for n in ("pkg.sh", "pkg.ps1", "just-runit", "x.py")]
    [True, True, True, False]
    """
    return name.endswith((".sh", ".ps1")) or name == "just-runit"


def mode(data: bytes) -> int:
    """The mode a file is served with: executable if it starts with ``#!``.

    ``_std_mode`` in standard.mk applies the same rule to a tracked file (#289,
    #301); tests/test_std_modes.py holds the two together.

    >>> oct(mode(b"#!/bin/sh")), oct(mode(b"# a library"))
    ('0o755', '0o644')
    """
    return 0o755 if data[:2] == b"#!" else 0o644


def git(*args: str, cwd: Path) -> str:
    """Run git in cwd and return its output; its failure is ours."""
    return subprocess.run(
        ["git", *args], cwd=cwd, check=True, stdout=subprocess.PIPE, text=True
    ).stdout


def release(clone: Path, tag: str) -> "dict[str, str]":
    """``{name: git blob id}`` of the served files in a release."""
    out = {}
    for line in git("ls-tree", f"refs/tags/{tag}", f"{SRC}/", cwd=clone).splitlines():
        meta, path = line.split("\t")
        name = path[len(SRC) + 1 :]
        if served(name):
            out[name] = meta.split()[2]
    if "just-runit" not in out:
        raise SystemExit(f"served-scripts: {tag} has no {SRC}/just-runit")
    return out


def with_old_names(files: "dict[str, str]") -> "dict[str, str]":
    """The release's files plus the installers under their old names."""
    return {**files, **{old: files[new] for new, old in OLD_NAMES.items()}}


def layout(root: Path, clone: Path) -> "tuple[dict[str, str], list[str]]":
    """What the site must hold, ``{path: blob}``, and what is wrong already."""
    tags = {t for t in git("tag", "--list", "v*", cwd=clone).split() if version(t)}
    have = [p.name for p in sorted((root / "jbs").glob("v*")) if p.is_dir()]
    want: "dict[str, str]" = {}
    wrong = []
    for tag in have:
        if tag not in tags:
            wrong.append(f"jbs/{tag}/ is not a just-runit release")
            continue
        want |= {f"jbs/{tag}/{n}": b for n, b in release(clone, tag).items()}

    m = re.search(
        r'^_VERSION="([^"]+)"', (root / "jbs/just-runit").read_text(), re.M
    )
    latest = f"v{m.group(1)}" if m else ""
    if latest not in tags:
        wrong.append(f"jbs/just-runit is {latest or 'no version'}, not a release")
        return want, wrong
    flat = with_old_names(release(clone, latest))
    want |= {f"jbs/{n}": b for n, b in flat.items()}
    want |= {n: flat[n] for n in (*ROOT_FILES, *OLD_NAMES.values())}

    # A release may be newer than the site: its mirror pull request is still
    # to come. Up to the one served, every folder has to be there.
    for tag in tags:
        if FIRST <= version(tag) <= version(latest) and tag not in have:
            wrong.append(f"jbs/{tag}/ is missing")
    return want, sorted(wrong)


def check(root: Path, clone: Path) -> "list[str]":
    """One line for each served file that is not the released one."""
    want, wrong = layout(root, clone)
    have = [
        str(p.relative_to(root)) for p in (root / "jbs").rglob("*") if p.is_file()
    ] + [n for n in (*ROOT_FILES, *OLD_NAMES.values()) if (root / n).exists()]
    # The bytes as they are, whatever a .gitattributes says about them.
    ids = git("hash-object", "--no-filters", "--", *have, cwd=root).split()
    got = dict(zip(have, ids))
    for path in sorted(want.keys() | got.keys()):
        if path not in got:
            wrong.append(f"{path} is missing")
        elif path not in want:
            wrong.append(f"{path} is in no release")
        elif got[path] != want[path]:
            wrong.append(f"{path} differs from the release")
    return wrong


def write(root: Path, clone: Path, tag: str) -> None:
    """Put one release's files in place: its folder, jbs/ and the root."""
    names = release(clone, tag)
    git("checkout", "-q", f"refs/tags/{tag}", "--", SRC, cwd=clone)
    jbs = root / "jbs"
    jbs.mkdir(exist_ok=True)
    for p in jbs.iterdir():
        if p.is_file():
            p.unlink()

    def put(name: str, dest: Path) -> None:
        shutil.copyfile(clone / SRC / name, dest)
        dest.chmod(mode(dest.read_bytes()))

    folder = jbs / tag
    # An existing folder is left alone; `check` says if it differs.
    if version(tag) >= FIRST and not folder.exists():
        folder.mkdir()
        for name in names:
            put(name, folder / name)
    for name in names:
        put(name, jbs / name)
    for name in ROOT_FILES:
        put(name, root / name)
    for new, old in OLD_NAMES.items():
        put(new, jbs / old)
        put(new, root / old)


def main(argv: "list[str]") -> int:
    ap = argparse.ArgumentParser(description="Serve just-runit's releases.")
    ap.add_argument("mode", choices=("write", "check"))
    ap.add_argument("tag", nargs="?")
    ap.add_argument("--upstream", default=UPSTREAM)
    ap.add_argument("--root", type=Path, default=Path(__file__).parents[1])
    a = ap.parse_args(argv)
    if (a.mode == "write") != bool(a.tag) or (a.tag and not version(a.tag)):
        ap.error("write takes a TAG like v1.2.3, check takes none")
    with tempfile.TemporaryDirectory() as tmp:
        clone = Path(tmp) / "just-runit"
        try:
            # Every release's file list; the files themselves only on write.
            git(
                "clone", "-q", "--filter=blob:none", "--no-checkout",
                a.upstream, str(clone), cwd=Path(tmp),
            )
            if a.mode == "write":
                write(a.root, clone, a.tag)
            wrong = check(a.root, clone)
        except subprocess.CalledProcessError as e:
            print(f"served-scripts: {' '.join(e.cmd)} failed", file=sys.stderr)
            return 2
    for line in wrong:
        print(f"::error::{line}")
    if not wrong:
        print("served-scripts: every served script is the released one")
    return 1 if wrong else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
