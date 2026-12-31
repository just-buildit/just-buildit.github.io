#!/usr/bin/env python3
"""Serve other projects' scripts, and prove they are what those released.

``jrx NAME`` reads ``aliases.toml`` for the script's address. A script of
another project is served from this site, as a copy, because
raw.githubusercontent.com answers a shared address (a CI runner, an office
network) with 403. The address says where the copy came from::

    https://just-buildit.github.io/tools/<owner>/<repo>/<commit>/<path>#sha256=<hash>

The commit is part of the path, so a cached copy is never read with another
version's hash. A folder stays after a repin: someone may still hold the
``aliases.toml`` that names it.

``repin`` moves an alias to another commit: it copies the file here and
rewrites the alias's line. ``check`` proves, and CI runs it on every pull
request, that

- every alias is served from this site, from a file that is there;
- a copy's alias carries the hash of that copy;
- every file under ``tools/`` is the one its project has at that commit, and
  the commit is on that project's default branch. GitHub also serves a
  fork's commits under the original's name, so being found is no proof.

Usage
-----
::

    served-tools.py repin ALIAS COMMIT [--github URL] [--root DIR]
    served-tools.py check              [--github URL] [--root DIR]

Exit status is 0 when done or when everything matches, 1 with one line per
difference, 2 on bad usage or when a project cannot be read.
"""

from __future__ import annotations

import argparse
import hashlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import NamedTuple

SITE = "https://just-buildit.github.io/"
GITHUB = "https://github.com"
TOOLS = "tools"


class Source(NamedTuple):
    """Where a copy comes from: a file of a repository at a commit."""

    repo: str
    commit: str
    path: str

    @property
    def served(self) -> str:
        """The copy's path on this site."""
        return f"{TOOLS}/{self.repo}/{self.commit}/{self.path}"


def source(served: str) -> "Source | None":
    """Read a copy's path back, or None if it does not name a source.

    >>> source("tools/o/r/" + "a" * 40 + "/scripts/x.sh").path
    'scripts/x.sh'
    >>> source("tools/o/r/main/x.sh") is None
    True
    """
    m = re.fullmatch(rf"{TOOLS}/([^/]+/[^/]+)/([0-9a-f]{{40}})/(.+)", served)
    return Source(*m.groups()) if m else None


def aliases(root: Path) -> "dict[str, str]":
    """``{name: address}`` from ``aliases.toml``."""
    text = (root / "aliases.toml").read_text()
    return dict(re.findall(r'^([\w-]+)\s*=\s*"([^"]*)"', text, re.M))


def git(*args: str, cwd: Path) -> bytes:
    """Run git in cwd and return its output; its failure is ours."""
    return subprocess.run(
        ["git", *args], cwd=cwd, check=True, stdout=subprocess.PIPE
    ).stdout


class Projects:
    """The projects' repositories, each cloned once and without its files."""

    def __init__(self, github: str, tmp: Path) -> None:
        self.github, self.tmp = github, tmp

    def clone(self, repo: str) -> Path:
        """A clone holding the default branch's commits; git gets the rest."""
        at = self.tmp / repo
        if not at.exists():
            at.parent.mkdir(exist_ok=True)
            git(
                "clone", "-q", "--single-branch", "--filter=tree:0",
                "--no-checkout", f"{self.github}/{repo}", str(at),
                cwd=self.tmp,
            )
        return at

    def read(self, src: Source) -> "bytes | str":
        """The file's bytes, or a sentence saying why there are none."""
        at = self.clone(src.repo)
        # Not merge-base: asked for a commit it lacks, git would fetch it,
        # and GitHub hands out a fork's commit too.
        if src.commit not in git("rev-list", "HEAD", cwd=at).decode().split():
            return f"{src.commit} is not on {src.repo}'s default branch"
        if not git("ls-tree", src.commit, "--", src.path, cwd=at):
            return f"{src.repo} has no {src.path} at {src.commit}"
        return git("cat-file", "blob", f"{src.commit}:{src.path}", cwd=at)


def check(root: Path, projects: Projects) -> "list[str]":
    """One line per alias or copy that is not what it says it is."""
    wrong = []
    for name, url in aliases(root).items():
        address, _, digest = url.partition("#sha256=")
        served = address.removeprefix(SITE)
        file = root / served
        if served == address:
            wrong.append(f"{name} is not served from {SITE}")
        elif not file.is_file():
            wrong.append(f"{name}: {served} is missing")
        elif served.startswith(f"{TOOLS}/") and (
            digest != hashlib.sha256(file.read_bytes()).hexdigest()
        ):
            wrong.append(f"{name}: #sha256 is not the hash of {served}")
    for file in sorted((root / TOOLS).rglob("*")):
        if file.is_dir() and not file.is_symlink():
            continue
        served = file.relative_to(root).as_posix()
        src = source(served)
        if src is None or file.is_symlink():
            wrong.append(f"{served} names no repository, commit and file")
            continue
        want = projects.read(src)
        if isinstance(want, str):
            wrong.append(f"{served}: {want}")
        elif file.read_bytes() != want:
            wrong.append(f"{served} differs from {src.repo}'s")
    return wrong


def repin(root: Path, projects: Projects, name: str, commit: str) -> "str | None":
    """Copy the alias's file at a commit; return why not, or None."""
    url = aliases(root).get(name, "")
    old = source(url.partition("#")[0].removeprefix(SITE))
    if old is None:
        return f"{name} is no alias for a file under {SITE}{TOOLS}/"
    new = old._replace(commit=commit)
    data = projects.read(new)
    if isinstance(data, str):
        return data
    file = root / new.served
    file.parent.mkdir(parents=True, exist_ok=True)
    file.write_bytes(data)
    file.chmod(0o755 if data[:2] == b"#!" else 0o644)
    table = root / "aliases.toml"
    pin = f"{SITE}{new.served}#sha256={hashlib.sha256(data).hexdigest()}"
    table.write_text(table.read_text().replace(f'"{url}"', f'"{pin}"'))
    return None


def main(argv: "list[str]") -> int:
    ap = argparse.ArgumentParser(description="Serve other projects' scripts.")
    ap.add_argument("mode", choices=("repin", "check"))
    ap.add_argument("alias", nargs="?")
    ap.add_argument("commit", nargs="?")
    ap.add_argument("--github", default=GITHUB)
    ap.add_argument("--root", type=Path, default=Path(__file__).parents[1])
    a = ap.parse_args(argv)
    if (a.mode == "repin") != bool(a.commit) or (a.mode == "check" and a.alias):
        ap.error("repin takes an ALIAS and a COMMIT, check takes neither")
    if a.commit and not re.fullmatch("[0-9a-f]{40}", a.commit):
        ap.error("COMMIT is the full 40-character id")
    with tempfile.TemporaryDirectory() as tmp:
        projects = Projects(a.github, Path(tmp))
        try:
            why = repin(a.root, projects, a.alias, a.commit) if a.commit else None
            wrong = [why] if why else check(a.root, projects)
        except subprocess.CalledProcessError as e:
            print(f"served-tools: {' '.join(e.cmd)} failed", file=sys.stderr)
            return 2
    for line in wrong:
        print(f"::error::{line}")
    if not wrong:
        print("served-tools: every alias and copy is what it says it is")
    return 1 if wrong else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
