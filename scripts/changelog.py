#!/usr/bin/env python3
"""Changelog fragments: one file per entry, promoted once per release.

VENDORED VERBATIM from https://just-buildit.github.io/scripts/changelog.py
and checked by ``standard-check`` like ``standard.mk`` itself. Never edit it
in place; change canonical and re-vendor. Every repo-specific value arrives
as an argument from the ``HAS_CHANGELOG`` block of ``standard.mk``.

Why fragments
-------------
Every open pull request used to append to the top of ``## [Unreleased]``, so
each merge knocked every other open PR to CONFLICTING -- ``O(N^2)``
hand-resolutions, none about code, each restarting that PR's CI. doppler
measured it with twelve PRs in flight (2026-08-16), just-makeit with twenty
in one day (2026-09-23). It is a property of the layout, not of anyone's
discipline, so an entry is a FILE::

    changelog.d/<section>/<slug>.md

The directory IS the ``### <Section>`` heading it lands under, and the
content is the entry verbatim, starting with ``- ``. Two PRs touch two
files, and git has nothing to resolve.

Subcommands
-----------
``check BASE``
    The branch gate (``make changelog-check``). A branch that changes code
    must add a fragment; a hand-written ``[Unreleased]`` entry is refused,
    because that file is the churn; every fragment must be well-formed.
``sections BASE``
    ``make changelog-sections-check``. A section that shipped is history:
    no branch may change or delete one, or duplicate its heading.
``assemble [--version X.Y.Z [--major]] [--check]``
    ``make changelog-assemble``. Promote every fragment into
    ``[Unreleased]`` and delete it; with ``--version``, also rename
    ``[Unreleased]`` to the release, once the version rule (``judge``)
    accepts the number. ``--check`` (``make changelog-assembled-check``)
    mutates nothing and exits 1 while any fragment is outstanding.
``version X.Y.Z [--rev REV] [--major]``
    ``make changelog-version-check``, which ``release-branch`` runs
    before it branches or bumps. The version rule alone, mutating nothing:
    is X.Y.Z the one number the fragments call for, over the highest
    ``vX.Y.Z`` tag? ``--rev`` reads the fragments and the CHANGELOG at that
    commit instead of the working tree.

One parser serves all four. doppler's first version parsed
``[Unreleased]`` in awk for the guard and in Python for the assembler, and
just-makeit's section gate was a third; three readings of one file are three
chances to disagree about where a section ends.

Examples
--------
>>> text = "## [Unreleased]\\n\\n- a\\n\\n## [1.0] - 2026-01-01\\n\\n- b\\n"
>>> [s.label for s in sections(text)]
['Unreleased', '1.0']
>>> count_entries(unreleased_body(text))
1
"""

from __future__ import annotations

import argparse
import datetime
import os
import pathlib
import posixpath
import re
import subprocess
from typing import (
    Callable,
    Dict,
    Iterable,
    List,
    Mapping,
    NamedTuple,
    Optional,
    Sequence,
    Tuple,
    Union,
)

#: Keep a Changelog's order, ``breaking`` first because a reader scanning a
#: release wants that news before anything else, and ``docs``, which three of
#: the four adopters already publish. A repo passes its own list with
#: ``--sections`` (``CHANGELOG_SECTIONS`` in the Makefile).
DEFAULT_SECTIONS = (
    "breaking added changed deprecated removed fixed security docs".split()
)

UNRELEASED = "Unreleased"
_HEADING = re.compile(r"^## \[([^\]]+)\](.*)$")
_DATE = re.compile(r"\d{4}-\d{2}-\d{2}")

#: A release version as ``bump-version`` accepts it: no pre-release suffix,
#: because CMake and Cargo reject one.
VERSION_RE = re.compile(r"^\d+\.\d+\.\d+$")


class Section(NamedTuple):
    """One ``## [label]`` section: its heading line through the next ``## ``."""

    label: str
    text: str


def sections(text: str) -> List[Section]:
    """Every ``## [label]`` section of *text*, in file order.

    A section runs from its heading line up to the next ``## `` heading, so
    a changed date on the heading is an edit like a changed entry. Text
    above the first heading (the title, a preamble) belongs to no section.
    A list, not a dict: a duplicated heading must stay visible.

    >>> [s.label for s in sections("# T\\n## [Unreleased]\\n## [1.0]\\n- a\\n")]
    ['Unreleased', '1.0']
    >>> sections("## [1.0]\\n- a\\n## Notes\\n- b\\n")[0].text
    '## [1.0]\\n- a\\n'
    """
    out: List[Section] = []
    label: Optional[str] = None
    buf: List[str] = []
    for line in text.splitlines(keepends=True):
        m = _HEADING.match(line)
        if m or line.startswith("## "):
            if label is not None:
                out.append(Section(label, "".join(buf)))
            label, buf = (m.group(1), [line]) if m else (None, [])
        elif label is not None:
            buf.append(line)
    if label is not None:
        out.append(Section(label, "".join(buf)))
    return out


def unreleased_body(text: str) -> str:
    """The ``[Unreleased]`` section's text below its heading, or ``""``."""
    for s in sections(text):
        if s.label == UNRELEASED:
            return s.text.split("\n", 1)[1] if "\n" in s.text else ""
    return ""


def count_entries(body: str) -> int:
    """Top-level ``- `` entries in *body*.

    >>> count_entries("### Fixed\\n\\n- a\\n    more\\n- b\\n  - nested\\n")
    2
    """
    return sum(1 for line in body.splitlines() if line.startswith("- "))


# ── code spans ───────────────────────────────────────────────────────────────
#
# A code span renders its content VERBATIM, so `jm   upgrade` reaches the
# release notes as exactly that. The formatter makes them: a fragment is a list
# item with a 4-space continuation indent, and a span hand-wrapped across its
# line break is joined by mdformat (markdown-it) with the newline turned into a
# space and the indent beyond the item's own KEPT -- `jm` / `    upgrade`
# becomes `jm   upgrade` (measured on mdformat 1.0.0). No later pass touches
# it, and `assemble` promotes it verbatim. just-makeit had 65 in released
# sections when this was found (just-makeit gh-1630).
#
# So the check looks for the RUN, not the split: by the time lint runs, a
# pre-commit format has already turned one into the other, and a split span
# with its indent is a run too. It is a refusal, not a repair, because a run
# is occasionally meant (a quoted `"    Parameters"`); the remedy for that is a
# fenced block, where whitespace is content and this does not look.

_FENCE = re.compile(r"^ *(`{3,}|~{3,})")
_WS_RUN = re.compile(r"\s{2,}")


def _blank_fences(text: str) -> str:
    """*text* with every fenced block's lines emptied, line count kept.

    Lines are split at "\\n" alone, the one way every helper here counts
    them: `str.splitlines` also breaks at "\\r", "\\x0c" and U+2028, so
    one of those inside a fence became a line of its own and every line
    number after it was one too many.

    >>> _blank_fences("a\\n```\\n`x  y`\\n```\\nb\\n")
    'a\\n\\n\\n\\nb\\n'
    >>> _blank_fences("```\\nx\\u2028y\\n```\\nb")
    '\\n\\n\\nb'
    """
    out: List[str] = []
    fence = ""
    for line in text.split("\n"):
        m = _FENCE.match(line)
        if fence:
            if (
                m
                and m.group(1)[0] == fence[0]
                and len(m.group(1)) >= len(fence)
            ):
                fence = ""
            out.append("")
        elif m:
            fence = m.group(1)
            out.append("")
        else:
            out.append(line)
    return "\n".join(out)


def code_spans(text: str) -> List[Tuple[int, str]]:
    """(offset, content) of each code span in *text*, paired as CommonMark.

    A run of N backticks opens a span that only the next run of exactly N
    closes; a run with no partner is literal text. A backslash escapes one
    backtick outside a span (an opener) and nothing inside one (a closer).
    Fenced blocks hold no spans.

    >>> [c for _, c in code_spans("a `jm\\n    upgrade` b")]
    ['jm\\n    upgrade']
    >>> [c for _, c in code_spans("``x ` y`` and `z`")]
    ['x ` y', 'z']
    >>> [c for _, c in code_spans(r"a \\`b `c\\` d")]
    ['c\\\\']
    >>> code_spans("```\\n`x  y`\\n```\\n")
    []
    """
    text = _blank_fences(text)
    runs = [(m.start(), len(m.group(0))) for m in re.finditer(r"`+", text)]
    out: List[Tuple[int, str]] = []
    i = 0
    while i < len(runs):
        start, n = runs[i]
        if start > 0 and text[start - 1] == "\\":
            start, n = start + 1, n - 1
            if n == 0:
                i += 1
                continue
        for j in range(i + 1, len(runs)):
            if runs[j][1] == n:
                out.append((start, text[start + n : runs[j][0]]))
                i = j + 1
                break
        else:
            i += 1
    return out


def span_runs(text: str) -> List[Tuple[int, str]]:
    """(line, content) of each code span in *text* holding a whitespace run.

    >>> span_runs("- a `jm   upgrade`\\n    b `ok` `c\\n    d`\\n")
    [(1, 'jm   upgrade'), (2, 'c\\n    d')]
    >>> span_runs("`a`  and  `b`, ` padded `")
    []
    """
    return [
        (text.count("\n", 0, off) + 1, content)
        for off, content in code_spans(text)
        if _WS_RUN.search(content)
    ]


def _span_error(where: str, content: str) -> str:
    shown = content.replace("\n", "\\n")
    return (
        f"{where}: a code span holds a run of whitespace (`{shown}`), which "
        "renders verbatim. Usually a span wrapped across a line break that "
        "the formatter then joined with the indent inside it: put it on one "
        "line with single spaces. If the spacing is meant, use a fenced block"
    )


# ── literal escapes ──────────────────────────────────────────────────────────
# A fragment written through an escaped string -- a shell `printf '%s'`, a
# JSON or Python literal -- carries its line breaks as the two characters
# backslash and `n`. Markdown renders those verbatim, so the entry ships as
# one line with `\n` through it: just-makeit's 0.140.0 notes did
# (just-makeit gh-2963), caught only by reading the assembled section.
#
# Outside code -- a code span, a fenced block or an indented code block -- an
# odd run of backslashes before `n`, `t` or `r` is refused. An even run is
# the author escaping the backslash (`\\n` renders as `\n`), which is
# deliberate, and so is anything in code, where a backslash is content. A
# Windows path, a regex or LaTeX in prose (`C:\new`, `$\theta$`, `\nu`) trips
# it too; a code span is where those belong.
#
# Lines are counted by "\n" alone, everywhere here: `str.splitlines` also
# breaks at "\r", "\x0c" and the Unicode separators, so a line number from
# one and a lookup by the other name different lines.

_ESCAPE = re.compile(r"(?<!\\)(?:\\\\)*\\([ntr])")
_ITEM = re.compile(r"( *)([-+*]|\d{1,9}[.)])([ \t]+|$)")


def _blank_indented(text: str) -> str:
    r"""*text* with every indented code block's lines emptied, lines kept.

    An indented code block opens after a blank line, on a line indented
    four columns past the content of the list item it sits in (past the
    margin at the top level), and runs while lines stay that deep or are
    blank. A paragraph's continuation line is never one however deep, nor
    is a line four columns into a ``- `` item, whose content starts at two.
    Spaces only: a fragment's indent is spaces. Every approximation errs
    toward prose, so toward a refusal: code right after a heading, a gap
    of five or more spaces after a marker, ``* * *`` read as an item and a
    line indented by tabs are all checked as prose.

    >>> _blank_indented("- x\n\n        a\\nb\n- y\\n")
    '- x\n\n\n- y\\n'
    >>> _blank_indented("    a\\nb\nc\n")
    '\nc\n'
    >>> _blank_indented("- x\n    a\\nb\n\n    c\\nd\n")
    '- x\n    a\\nb\n\n    c\\nd\n'
    >>> _blank_indented("- x\n  - y\n\n      a\\nb\n\n          c\\nd\n")
    '- x\n  - y\n\n      a\\nb\n\n\n'
    """
    out: List[str] = []
    stack = [0]  # content columns of the open list items, margin first
    blank, code = True, False
    for line in text.split("\n"):
        if not line.strip():
            out.append(line)
            blank = True
            continue
        indent = len(line) - len(line.lstrip(" "))
        if (code or blank) and indent >= stack[-1] + 4:
            out.append("")
            code, blank = True, False
            continue
        code = False
        item = _ITEM.match(line)
        if item or blank:
            # A marker belongs to the item whose content it is not inside;
            # after a blank line, so does a paragraph.
            while len(stack) > 1 and stack[-1] > indent:
                stack.pop()
        if item:
            # A tab after the marker: its content is placed past where a
            # tab could reach, so a misjudged line is read as prose and
            # checked, never passed as code.
            gap = 4 if "\t" in item.group(3) else len(item.group(3) or " ")
            stack.append(indent + len(item.group(2)) + gap)
        out.append(line)
        blank = False
    return "\n".join(out)


def literal_escapes(text: str) -> List[Tuple[int, str]]:
    r"""(line, escape) of each literal backslash escape outside code.

    >>> literal_escapes("- **a.** One.\\nTwo.\\tThree")
    [(1, '\\n'), (1, '\\t')]
    >>> literal_escapes("- a `x\\n` b\n\n```\nx\\n\n```\n- ``y\\r``\n")
    []
    >>> literal_escapes("- escaped \\\\n, but not \\\\\\n\n- x\\r")
    [(1, '\\n'), (2, '\\r')]
    >>> literal_escapes("- x\n\n        a\\nb\n")
    []
    """
    flat = _blank_indented(_blank_fences(text))
    plain = list(flat)
    for off, content in code_spans(flat):
        # `off` is where the opening ticks start; blank them, the content
        # and the closing ticks, keeping line breaks so lines still count.
        ticks = len(flat[off:]) - len(flat[off:].lstrip("`"))
        for i in range(off, off + len(content) + 2 * ticks):
            if plain[i] != "\n":
                plain[i] = " "
    flat = "".join(plain)
    return [
        (flat.count("\n", 0, m.start()) + 1, "\\" + m.group(1))
        for m in _ESCAPE.finditer(flat)
    ]


def escape_lines(text: str) -> List[str]:
    r"""The line of *text* that holds each literal escape, once per escape.

    What the ratchet compares: a line, not a number, so an entry that moved
    is still the one the base had. Looked up by "\n" as the numbers count.

    >>> escape_lines("a\rb\n- c\\nd")
    ['- c\\nd']
    """
    lines = text.split("\n")
    return [lines[n - 1] for n, _ in literal_escapes(text)]


def _escape_error(where: str, escape: str) -> str:
    return (
        f"{where}: a literal `{escape}` outside a code span or fenced block, "
        "which renders as those two characters. That is text written "
        "through an escaped string (printf, JSON, a Python literal): put the "
        "real line break or tab in. If the backslash is meant -- a Windows "
        "path, a regex or LaTeX, such as `C:\\new` or `$\\theta$` -- put it "
        "in a code span"
    )


# ── fragments ────────────────────────────────────────────────────────────────


def fragment_errors(
    root: pathlib.Path, frag_dir: str, section_names: List[str]
) -> List[str]:
    """Why each fragment under *frag_dir* would be promoted wrongly, if at all.

    The one validator: ``check`` runs it on every branch, ``assemble``
    refuses to write while it reports anything. A fragment must sit in a
    known section directory, be a Markdown file, start with ``- ``, and
    carry no ``### `` line -- the directory is its heading, and a heading in
    the body captures every fragment promoted after it (doppler 0.43.0
    published five ``changed/`` entries under **Removed** that way). Nor may
    a code span in it hold a run of whitespace (see ``span_runs``), nor
    its prose a literal backslash escape (see ``literal_escapes``).
    """
    base = root / frag_dir
    if not base.is_dir():
        return []
    errs: List[str] = []
    for p in sorted(base.rglob("*")):
        if p.is_dir() or p.name == "README.md" or p.name == ".gitkeep":
            continue
        rel = p.relative_to(root)
        parts = p.relative_to(base).parts
        if len(parts) != 2 or parts[0] not in section_names:
            errs.append(
                f"{rel}: not in a section directory -- use "
                f"{frag_dir}/<{'|'.join(section_names)}>/<slug>.md"
            )
            continue
        if p.suffix != ".md":
            errs.append(f"{rel}: a fragment is a .md file")
            continue
        entry = p.read_text(encoding="utf-8").strip("\n")
        if not entry.startswith("- "):
            errs.append(
                f"{rel}: does not start with '- ' -- a fragment is the entry "
                "itself, verbatim"
            )
        for n, line in enumerate(entry.splitlines(), 1):
            if line.startswith("### ") or line.startswith("## "):
                errs.append(
                    f"{rel} line {n}: a heading ({line.strip()!r}). The "
                    "directory IS the heading; delete the line, or move the "
                    "file to the section it belongs under"
                )
        for n, content in span_runs(entry):
            errs.append(_span_error(f"{rel} line {n}", content))
        for n, escape in literal_escapes(entry):
            errs.append(_escape_error(f"{rel} line {n}", escape))
    return errs


def by_section(
    paths: Iterable[str], frag_dir: str, section_names: List[str]
) -> Dict[str, List[str]]:
    """The fragments among *paths*, by section in *section_names* order.

    The one reading of which file is a fragment of which section --
    ``<frag_dir>/<section>/<slug>.md``, ``README.md`` aside -- for the
    working tree (``fragments``) and for a commit (``version_check`` at a
    rev). *paths* are POSIX and relative to the repo root, as ``git
    ls-tree`` prints them. Each list is sorted, so the assembled order is
    a property of the tree, not of the order a listing returned.

    >>> by_section(
    ...     [
    ...         "d/fixed/b.md",
    ...         "d/added/a.md",
    ...         "d/fixed/README.md",
    ...         "d/x.md",
    ...         "d/fixed/n/c.md",
    ...         "d/fixed/a.md",
    ...     ],
    ...     "d/",
    ...     ["added", "fixed"],
    ... )
    {'added': ['d/added/a.md'], 'fixed': ['d/fixed/a.md', 'd/fixed/b.md']}
    """
    paths = list(paths)
    base = posixpath.normpath(frag_dir)
    found: Dict[str, List[str]] = {}
    for name in section_names:
        files = sorted(
            p
            for p in paths
            if posixpath.dirname(p) == f"{base}/{name}"
            and p.endswith(".md")
            and posixpath.basename(p) != "README.md"
        )
        if files:
            found[name] = files
    return found


def fragments(
    root: pathlib.Path, frag_dir: str, section_names: List[str]
) -> Dict[str, List[pathlib.Path]]:
    """Every fragment in the working tree, as ``by_section`` reads them."""
    listed = [
        p.relative_to(root).as_posix()
        for p in (root / frag_dir).glob("*/*.md")
    ]
    return {
        name: [root / f for f in files]
        for name, files in by_section(listed, frag_dir, section_names).items()
    }


def title(name: str) -> str:
    """The ``###`` heading a section directory stands for.

    >>> title("fixed")
    'Fixed'
    """
    return name.capitalize()


def _subheading(name: str) -> re.Pattern[str]:
    """The ``### <Name>`` line section *name* is published under."""
    return re.compile(rf"^### {re.escape(title(name))}\s*$", re.M)


def subsection(body: str, name: str) -> str:
    """The text under ``### <Name>`` in *body*, to the next ``### ``.

    ``""`` when *body* has no such heading.

    >>> subsection("\\n### Added\\n\\n- a\\n\\n### Fixed\\n\\n- f\\n", "added")
    '\\n- a\\n\\n'
    >>> subsection("\\n### Fixed\\n\\n- f\\n", "added")
    ''
    """
    m = _subheading(name).search(body)
    if not m:
        return ""
    nxt = re.compile(r"^### ", re.M).search(body, m.end())
    return body[m.end() : nxt.start() if nxt else len(body)]


def insert(body: str, name: str, entries: str, order: List[str]) -> str:
    """Put *entries* under ``### <Name>`` in *body*, creating it if absent.

    An existing heading is APPENDED to, so an entry already there keeps its
    place. A new heading goes above the first existing heading that *order*
    puts after it, else at the end.

    >>> insert("\\n### Fixed\\n\\n- f\\n", "added", "- a", ["added", "fixed"])
    '\\n\\n### Added\\n\\n- a\\n\\n### Fixed\\n\\n- f\\n'
    >>> insert("\\n### Fixed\\n\\n- f\\n", "fixed", "- g", ["fixed"])
    '\\n### Fixed\\n\\n- f\\n\\n- g\\n'
    """
    m = _subheading(name).search(body)
    if m:
        nxt = re.compile(r"^### ", re.M).search(body, m.end())
        cut = nxt.start() if nxt else len(body)
        tail = body[cut:]
        return (
            body[:cut].rstrip("\n")
            + "\n\n"
            + entries
            + "\n"
            + ("\n" + tail if tail else "")
        )
    later = order[order.index(name) + 1 :] if name in order else []
    for other in later:
        m2 = _subheading(other).search(body)
        if m2:
            return (
                body[: m2.start()].rstrip("\n")
                + f"\n\n### {title(name)}\n\n"
                + entries
                + "\n\n"
                + body[m2.start() :]
            )
    return body.rstrip("\n") + f"\n\n### {title(name)}\n\n" + entries + "\n"


def date_separator(text: str) -> str:
    """How this CHANGELOG separates a version from its date.

    Read from the newest released heading, because adopters differ
    (``## [0.6.0] - 2026-09-09`` in one, ``## [0.87.1] — 2026-09-23`` in
    another) and a release must not change a file's own convention. ``" - "``
    (Keep a Changelog) when there is nothing to read it from.

    >>> date_separator("## [Unreleased]\\n## [1.0] — 2026-01-01\\n")
    ' — '
    >>> date_separator("## [Unreleased]\\n")
    ' - '
    """
    for s in sections(text):
        if s.label == UNRELEASED:
            continue
        rest = _HEADING.match(s.text.split("\n", 1)[0])
        d = _DATE.search(rest.group(2)) if rest else None
        if rest and d:  # d is None without rest; this says so to mypy
            return rest.group(2)[: d.start()]
    return " - "


def retitle(text: str, version: str, today: str) -> str:
    """Rename ``[Unreleased]`` to ``[version] <sep> today``, open a fresh one.

    ONE line is replaced, so every entry under the old heading stays where it
    is and becomes the release's body.

    >>> retitle("## [Unreleased]\\n\\n- a\\n", "1.2.3", "2026-01-01")
    '## [Unreleased]\\n\\n## [1.2.3] - 2026-01-01\\n\\n- a\\n'
    """
    if any(s.label == version for s in sections(text)):
        raise SystemExit(
            f"changelog: the CHANGELOG already has a ## [{version}] section.\n"
            "  Re-running would open a second one. Nothing was written."
        )
    m = re.search(r"^## \[Unreleased\][^\n]*", text, re.M)
    if not m:
        raise SystemExit("changelog: no '## [Unreleased]' heading")
    sep = date_separator(text)
    return (
        text[: m.start()]
        + f"## [Unreleased]\n\n## [{version}]{sep}{today}"
        + text[m.end() :]
    )


# ── git ──────────────────────────────────────────────────────────────────────


def git(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", *args], capture_output=True, text=True, check=False
    )


def show(rev: str, path: str) -> str:
    """*path* at *rev*, or ``""`` where it does not exist."""
    r = git("show", f"{rev}:{path}")
    return r.stdout if r.returncode == 0 else ""


def merge_base(ref: str) -> str:
    r = git("merge-base", "HEAD", ref)
    if r.returncode != 0:
        raise SystemExit(
            f"changelog: no merge base with {ref} -- fetch it (CI needs "
            "fetch-depth: 0) or set CHANGELOG_BASE."
        )
    return r.stdout.strip()


# ── check ────────────────────────────────────────────────────────────────────


def _under(path: str, prefixes: List[str]) -> bool:
    """Is *path* inside one of *prefixes*, by whole path component?

    >>> _under("src/a.py", ["src"]), _under("srcfoo/a.py", ["src"])
    (True, False)
    """
    return any(
        path == p.rstrip("/") or path.startswith(p.rstrip("/") + "/")
        for p in prefixes
    )


def check(
    base_ref: str,
    code_paths: List[str],
    changelog: str,
    frag_dir: str,
    section_names: List[str],
) -> int:
    """The branch gate. Returns the exit code; prints why."""
    root = pathlib.Path(".")
    base = merge_base(base_ref)
    # Submodules never ignored: `ignore = all` in .gitmodules otherwise hides
    # a moved pointer, and the branch reads as no change at all
    # (just-buildit.github.io#117).
    status = git(
        "diff",
        "--name-status",
        "--no-renames",
        "--ignore-submodules=none",
        base,
        "HEAD",
    )
    changed: List[Tuple[str, str]] = [
        (ln.split("\t", 1)[0], ln.split("\t", 1)[1])
        for ln in status.stdout.splitlines()
        if "\t" in ln
    ]
    dirty = git("status", "--porcelain", "--", *code_paths).stdout.strip()

    problems = fragment_errors(root, frag_dir, section_names)

    if not changed:
        # With no commits ahead the gate reads nothing -- and "inert" then
        # reads exactly like "checked, fine" while the work sits uncommitted.
        if dirty:
            problems.insert(
                0,
                "inert (no commits ahead of "
                f"{base_ref}), but the tree has uncommitted code changes -- "
                "commit, then run it again",
            )
        else:
            print(f"changelog-check: no commits ahead of {base_ref} -- inert")
    else:
        if dirty:
            print(
                "changelog-check: NOTE -- uncommitted code changes are not "
                "covered below; it reads the commits, not the working tree."
            )
        frag = frag_dir.rstrip("/") + "/"
        added = [
            p
            for s, p in changed
            if s == "A"
            and p.startswith(frag)
            and p.endswith(".md")
            and not p.endswith("README.md")
        ]
        consumed = any(
            s == "D" and p.startswith(frag) and p.endswith(".md")
            for s, p in changed
        )
        base_n = count_entries(unreleased_body(show(base, changelog)))
        head_n = count_entries(unreleased_body(show("HEAD", changelog)))
        if head_n > base_n and not consumed:
            problems.append(
                f"{changelog} [Unreleased] gained an entry by hand "
                f"({base_n} at the base, {head_n} now). That is the line every "
                "other open PR appends to; write it as "
                f"{frag}<section>/<slug>.md instead and revert the hunk -- "
                "`make changelog-assemble` writes that file at release time"
            )
        # A reworded [Unreleased] entry is allowed, so it can gain a spaced
        # span without a fragment. Ratcheted against the base: one that is
        # already there is not this branch's to fix.
        base_spans = [
            c for _, c in span_runs(unreleased_body(show(base, changelog)))
        ]
        for _, c in span_runs(unreleased_body(show("HEAD", changelog))):
            if c in base_spans:
                base_spans.remove(c)
            else:
                problems.append(_span_error(f"{changelog} [Unreleased]", c))
        # The same way in for a literal escape, ratcheted the same way: by
        # the line that holds it, so one already at the base is not new.
        base_esc = escape_lines(unreleased_body(show(base, changelog)))
        head_body = unreleased_body(show("HEAD", changelog))
        for (_, e), line in zip(
            literal_escapes(head_body), escape_lines(head_body)
        ):
            if line in base_esc:
                base_esc.remove(line)
            else:
                problems.append(_escape_error(f"{changelog} [Unreleased]", e))
        code = [p for _, p in changed if _under(p, code_paths)]
        if code and not added and not consumed:
            problems.append(
                f"{len(code)} code file(s) changed and no fragment added "
                f"under {frag} -- write one naming what changed:\n    "
                + "\n    ".join(code[:10])
            )
        if not problems:
            why = (
                "assembled"
                if consumed
                else f"{len(added)} fragment(s)"
                if added
                else "no code changes"
            )
            print(f"changelog-check: OK ({why})")

    if problems:
        print("changelog-check: FAIL")
        for p in problems:
            print(f"  - {p}")
        print(
            f"\n  A fragment: {frag_dir}/<{'|'.join(section_names)}>/<slug>.md,"
            "\n  the entry verbatim, starting with '- '. Why it is a file and"
            "\n  not a line: the header of scripts/changelog.py."
        )
        return 1
    return 0


# ── sections ─────────────────────────────────────────────────────────────────


def released_edits(
    base: str,
    head: str,
    shipped: Callable[[str], Optional[str]] = lambda label: None,
) -> List[Tuple[str, str]]:
    """Released sections of *base* that *head* changed, removed or duplicated.

    Returns ``(label, "changed" | "removed" | "duplicated")`` pairs.
    ``[Unreleased]`` is exempt, and so is a section *base* did not have: a
    new section is the branch's own, which is what lets a release branch
    rename ``[Unreleased]`` with no carve-out for its name. A changed section
    is also exempt when *head* restores it to ``shipped(label)`` -- the
    section as its release tag carried it, the one correction with no
    judgement in it.

    A heading *head* repeats and *base* did not is refused whatever it holds:
    one copy can match history while the other carries the edit (a
    hand-merge that duplicated ``## [0.87.1]`` passed a dict-keyed version
    of this check, just-makeit#1526).

    >>> old = "## [Unreleased]\\n\\n## [1.0]\\n\\n- one\\n"
    >>> released_edits(old, old + "- new\\n")
    [('1.0', 'changed')]
    >>> released_edits(
    ...     old, old.replace("## [Unreleased]\\n", "## [Unreleased]\\n\\n## [1.1]\\n")
    ... )
    []
    >>> released_edits(old, old.replace("## [1.0]\\n", "## [1.0]\\n\\n## [1.0]\\n"))
    [('1.0', 'duplicated')]
    >>> released_edits(old + "- new\\n", old, {"1.0": "## [1.0]\\n\\n- one\\n"}.get)
    []
    """
    before = sections(base)
    after = sections(head)
    before_labels = [s.label for s in before]
    after_map: Dict[str, List[str]] = {}
    for s in after:
        after_map.setdefault(s.label, []).append(s.text)
    out: List[Tuple[str, str]] = []
    for s in before:
        if s.label == UNRELEASED:
            continue
        texts = after_map.get(s.label)
        if not texts:
            out.append((s.label, "removed"))
        elif len(texts) > 1 and before_labels.count(s.label) == 1:
            out.append((s.label, "duplicated"))
        elif texts[0] != s.text and texts[0] != shipped(s.label):
            out.append((s.label, "changed"))
    for label, texts in after_map.items():
        if (
            len(texts) > 1
            and label not in before_labels
            and (label, "duplicated") not in out
        ):
            out.append((label, "duplicated"))
    return out


def sections_check(base_ref: str, changelog: str) -> int:
    base = merge_base(base_ref)
    edits = released_edits(
        show(base, changelog),
        show("HEAD", changelog),
        lambda label: next(
            (
                s.text
                for s in sections(show(f"v{label}", changelog))
                if s.label == label
            ),
            None,
        ),
    )
    if not edits:
        print(
            "changelog-sections-check: no released section edited since "
            f"{base[:12]}"
        )
        return 0
    print(f"changelog-sections-check: {changelog} sections that shipped:")
    for label, how in edits:
        print(f"  ## [{label}]  ({how})")
    print(
        "\n  A released section is history. Put the entry in a fragment so"
        " the next\n  release carries it. The one edit allowed is restoring a"
        " section to what\n  its v<version> tag shipped."
    )
    return 1


# ── version ──────────────────────────────────────────────────────────────────
#
# Which number a release may take. skills://release-process settles it, and
# until this nothing enforced it: just-makeit proposed the wrong kind three
# times in ten days -- 0.93.0 over twelve fixes, 0.97.0 over fixes, 0.98.4
# over two additions -- each caught by hand before the tag. Its v* tags are
# immutable, so the one that slips through is permanent
# (just-buildit.github.io#125).
#
# Measured against the highest vX.Y.Z TAG, never the highest CHANGELOG
# section: a version tagged and never published burned its number
# (just-makeit 0.90.0), and the next release is the one after it.
#
#   * a fragment under added/, or an entry [Unreleased] already holds under
#     ### Added (a plain `changelog-assemble` promotes without a version),
#     makes the next MINOR: 0.y.z -> 0.(y+1).0;
#   * anything else makes the next PATCH, breaking/ included: pre-1.0 a
#     breaking change is said under ### Breaking and does not move the
#     number;
#   * a MAJOR is never read from fragments. It is a decision, passed as
#     --major (`MAJOR=1` to make), and 1.0.0 is one;
#   * exactly one number passes: one that skips (0.98.3 -> 0.98.5), or that
#     is not above the tag, is refused.
#
# With no vX.Y.Z tag at all the repo is cutting its first release and there
# is nothing to measure against, so only the MAJOR rule applies.

#: The section whose fragments make a release a MINOR.
MINOR_SECTION = "added"

Version = Tuple[int, int, int]


def parse_version(text: str) -> Optional[Version]:
    """*text* as ``(X, Y, Z)`` when it is ``X.Y.Z``, else None.

    >>> parse_version("0.100.0"), parse_version("1.0.0rc1")
    ((0, 100, 0), None)
    """
    if not VERSION_RE.match(text):
        return None
    x, y, z = (int(n) for n in text.split("."))
    return (x, y, z)


def show_version(v: Version) -> str:
    """``(0, 99, 0)`` as ``0.99.0``."""
    return ".".join(str(n) for n in v)


def last_release(tags: Iterable[str]) -> Optional[str]:
    """The highest ``vX.Y.Z`` among *tags*, compared as numbers, or None.

    Nothing else is a release: a build tag (just-bashit's
    ``v0.1.9-100190b``), a pre-release, a tag without the ``v``
    (just-makeit's ``0.9.0``).

    >>> last_release(["v0.9.0", "v0.10.0", "v0.1.9-100190b", "0.11.0", "v1.0.0rc1"])
    'v0.10.0'
    >>> last_release(["0.9.0"]) is None
    True
    """
    found = [(parse_version(t[1:]), t) for t in tags if t.startswith("v")]
    released = [(v, t) for v, t in found if v is not None]
    return max(released)[1] if released else None


def next_version(v: Version, kind: str) -> Version:
    """The release after *v* of *kind*: ``MAJOR``, ``MINOR`` or ``PATCH``.

    >>> [next_version((0, 98, 3), k) for k in ("MAJOR", "MINOR", "PATCH")]
    [(1, 0, 0), (0, 99, 0), (0, 98, 4)]
    """
    x, y, z = v
    if kind == "MAJOR":
        return (x + 1, 0, 0)
    if kind == "MINOR":
        return (x, y + 1, 0)
    return (x, y, z + 1)


def bump_kind(old: Version, new: Version) -> Optional[str]:
    """The component *new* raises over *old* first; None if not above it.

    >>> bump_kind((0, 98, 3), (0, 98, 5)), bump_kind((0, 98, 3), (0, 99, 1))
    ('PATCH', 'MINOR')
    >>> bump_kind((0, 98, 3), (1, 0, 0)), bump_kind((0, 98, 3), (0, 98, 3))
    ('MAJOR', None)
    """
    if new <= old:
        return None
    if new[0] != old[0]:
        return "MAJOR"
    return "MINOR" if new[1] != old[1] else "PATCH"


def _count(n: int, one: str, many: str) -> str:
    return f"{n} {one if n == 1 else many}"


class Evidence(NamedTuple):
    """What decides a release's kind, kept as the refusal names it."""

    frag_dir: str
    #: Fragment file names, by section, in ``by_section`` order.
    found: Dict[str, List[str]]
    #: Entries ``[Unreleased]`` already holds under ``### Added``.
    unreleased_added: int

    def kind(self) -> str:
        """``MINOR`` when anything is added, else ``PATCH``."""
        added = self.found.get(MINOR_SECTION) or self.unreleased_added
        return "MINOR" if added else "PATCH"

    def why(self) -> str:
        """The fragments that decide ``kind``, as one clause.

        >>> Evidence("d", {"added": ["a.md", "b.md"]}, 0).why()
        'd/added/ holds 2 fragments (a.md, b.md)'
        >>> Evidence("d/", {"fixed": ["x.md"], "docs": ["y.md"]}, 0).why()
        'd/added/ holds none (fixed/: 1, docs/: 1)'
        >>> Evidence("d", {}, 1).why()
        '[Unreleased] already holds 1 ### Added entry'
        """
        d = f"{posixpath.normpath(self.frag_dir)}/{MINOR_SECTION}/"
        added = self.found.get(MINOR_SECTION, [])
        clauses: List[str] = []
        if added:
            names = ", ".join(added[:3])
            if len(added) > 3:
                names += f", +{len(added) - 3} more"
            n = _count(len(added), "fragment", "fragments")
            clauses.append(f"{d} holds {n} ({names})")
        if self.unreleased_added:
            n = _count(
                self.unreleased_added, "### Added entry", "### Added entries"
            )
            clauses.append(f"[Unreleased] already holds {n}")
        if clauses:
            return " and ".join(clauses)
        rest = ", ".join(f"{s}/: {len(f)}" for s, f in self.found.items())
        return f"{d} holds none ({rest or 'no fragment is outstanding'})"


def evidence(
    frag_dir: str,
    found: Mapping[str, Sequence[Union[str, pathlib.Path]]],
    changelog_text: str,
) -> Evidence:
    """The ``Evidence`` in *found* (``by_section``) and the CHANGELOG."""
    return Evidence(
        frag_dir,
        {s: [pathlib.PurePath(f).name for f in fs] for s, fs in found.items()},
        count_entries(
            subsection(unreleased_body(changelog_text), MINOR_SECTION)
        ),
    )


def judge(
    version: str, tags: Iterable[str], ev: Evidence, major: bool = False
) -> Tuple[bool, str]:
    """Is *version* the one number *ev* calls for after the last release?

    Returns ``(ok, line)``. The line says why either way; a refusal names
    the number that would pass and the fragments that decide it.

    >>> ev = Evidence("changelog.d", {"added": ["a.md", "b.md"]}, 0)
    >>> ok, line = judge("0.99.0", ["v0.98.3"], ev)
    >>> ok, line  # doctest: +NORMALIZE_WHITESPACE
    (True, '0.99.0 is the next MINOR over v0.98.3:
            changelog.d/added/ holds 2 fragments (a.md, b.md)')
    >>> print(judge("0.98.4", ["v0.98.3"], ev)[1])
    ... # doctest: +NORMALIZE_WHITESPACE
    0.98.4 is a PATCH over v0.98.3, but changelog.d/added/ holds 2 fragments
    (a.md, b.md), so this is a MINOR: 0.99.0
    >>> print(judge("0.100.0", ["v0.98.3"], ev)[1])
    ... # doctest: +NORMALIZE_WHITESPACE
    0.100.0 skips a number over v0.98.3: changelog.d/added/ holds 2
    fragments (a.md, b.md), so this is a MINOR: 0.99.0
    """
    new = parse_version(version)
    if new is None:
        raise SystemExit(f"changelog: {version!r} is not X.Y.Z")
    tag = last_release(tags)
    if tag is None:
        if new[0] >= 1 and not major:
            return False, (
                f"{version} is a MAJOR, which fragments never call for: "
                "cutting one is a decision -- pass MAJOR=1 (--major)"
            )
        return True, (
            f"{version}: no vX.Y.Z tag yet, so a first release, with nothing "
            "to measure it against"
        )
    old = parse_version(tag[1:])
    assert old is not None  # last_release returns only vX.Y.Z
    kind = ev.kind()
    want = next_version(old, kind)
    decided = f"{ev.why()}, so this is a {kind}: {show_version(want)}"
    got = bump_kind(old, new)
    if got is None:
        return False, (
            f"{version} is not above {tag}, the last release: {decided}"
        )
    if got == "MAJOR":
        if not major:
            return False, (
                f"{version} is a MAJOR over {tag}, which fragments never call "
                f"for: {decided}. Cutting a MAJOR is a decision -- pass "
                "MAJOR=1 (--major)"
            )
        if new != next_version(old, "MAJOR"):
            return False, (
                f"{version} skips a number over {tag}: the next MAJOR is "
                f"{show_version(next_version(old, 'MAJOR'))}"
            )
        return True, f"{version} is the next MAJOR over {tag}, by --major"
    if got != kind:
        return False, f"{version} is a {got} over {tag}, but {decided}"
    if new != want:
        return False, f"{version} skips a number over {tag}: {decided}"
    return True, f"{version} is the next {kind} over {tag}: {ev.why()}"


def release_tags() -> List[str]:
    """Every local ``v*`` tag; ``make changelog-version-check`` fetches."""
    return git("tag", "--list", "v*").stdout.split()


def version_check(
    version: str,
    changelog: str,
    frag_dir: str,
    section_names: List[str],
    rev: str = "",
    major: bool = False,
) -> int:
    """``make changelog-version-check``: the version rule, writing nothing.

    With *rev*, the fragments and the CHANGELOG are read from that commit,
    so ``release-branch`` can ask about the tree it is about to branch from
    before it has branched, bumped or assembled anything -- a refusal after
    the bump would leave a half-made branch.
    """
    if rev:
        r = git("ls-tree", "-r", "-z", "--name-only", rev, "--", frag_dir)
        if r.returncode != 0:
            raise SystemExit(f"changelog: cannot read {rev} -- fetch it first")
        found: Dict[str, Sequence[Union[str, pathlib.Path]]] = dict(
            by_section(r.stdout.split("\0"), frag_dir, section_names)
        )
        text = show(rev, changelog)
    else:
        found = dict(fragments(pathlib.Path("."), frag_dir, section_names))
        path = pathlib.Path(changelog)
        text = path.read_text(encoding="utf-8") if path.is_file() else ""
    ok, line = judge(
        version, release_tags(), evidence(frag_dir, found, text), major
    )
    print(f"changelog-version-check: {line}")
    return 0 if ok else 1


# ── assemble ─────────────────────────────────────────────────────────────────


def assemble(
    changelog: str,
    frag_dir: str,
    section_names: List[str],
    version: str = "",
    check_only: bool = False,
    today: Optional[str] = None,
    major: bool = False,
) -> int:
    root = pathlib.Path(".")
    errs = fragment_errors(root, frag_dir, section_names)
    if errs:
        print("changelog-assemble: refusing -- malformed fragment(s):")
        for e in errs:
            print(f"  - {e}")
        return 1
    found = fragments(root, frag_dir, section_names)
    total = sum(len(v) for v in found.values())

    if check_only:
        if not total:
            print("changelog-assembled-check: no fragments outstanding")
            return 0
        print(
            f"changelog-assembled-check: {total} fragment(s) not yet in "
            f"{changelog} -- `make changelog-assemble` first:"
        )
        for files in found.values():
            for f in files:
                print(f"  {f.as_posix()}")
        return 1

    path = root / changelog
    text = path.read_text(encoding="utf-8")
    # The fragments are checked above; what [Unreleased] already holds is
    # promoted with them, and `check` lets an escape that was there at the
    # base stand (its ratchet). A release is what gets published, so here
    # there is no ratchet: every line it will ship is clean, or none is
    # written (just-makeit gh-2963).
    held = literal_escapes(unreleased_body(text))
    if held:
        print("changelog-assemble: refusing -- [Unreleased] holds:")
        for n, e in held:
            where = f"{changelog} [Unreleased], its line {n}"
            print(f"  - {_escape_error(where, e)}")
        return 1
    if version:
        # Before anything is written: the fragments still hold the answer.
        ok, line = judge(
            version, release_tags(), evidence(frag_dir, found, text), major
        )
        if not ok:
            print(f"changelog-assemble: {line}")
            return 1
    if total:
        m = re.search(r"^## \[Unreleased\][^\n]*\n?", text, re.M)
        if not m:
            raise SystemExit(f"changelog: no '## [Unreleased]' in {changelog}")
        nxt = re.compile(r"^## ", re.M).search(text, m.end())
        start, end = m.end(), (nxt.start() if nxt else len(text))
        body = text[start:end]
        for name, files in found.items():
            chunk = "\n\n".join(
                f.read_text(encoding="utf-8").strip("\n") for f in files
            )
            body = insert(body, name, chunk, section_names)
        # One blank line under the heading and one above the next section,
        # whatever the inserts left: an empty [Unreleased] is a lone "\n",
        # and an insert into it would otherwise open with two.
        body = "\n" + body.strip("\n") + ("\n\n" if nxt else "\n")
        text = text[:start] + body + text[end:]
    if version:
        text = retitle(
            text, version, today or datetime.date.today().isoformat()
        )
    path.write_text(text, encoding="utf-8")
    for files in found.values():
        for f in files:
            f.unlink()
    print(
        f"changelog-assemble: promoted {total} fragment(s)"
        + (f", [Unreleased] -> [{version}]" if version else "")
    )
    for name, files in found.items():
        print(f"  ### {title(name)}: {len(files)}")
    return 0


# ── cli ──────────────────────────────────────────────────────────────────────


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(
        prog="changelog.py", description=__doc__.split("\n\n")[0]
    )
    ap.add_argument("--file", default="CHANGELOG.md")
    ap.add_argument("--dir", default="changelog.d")
    ap.add_argument(
        "--sections",
        default=" ".join(DEFAULT_SECTIONS),
        help="section directories, in the order they are published",
    )
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("check", help="the branch gate")
    c.add_argument("base")
    c.add_argument("code_paths", nargs="+")
    s = sub.add_parser("sections", help="no released section is edited")
    s.add_argument("base")
    major = argparse.ArgumentParser(add_help=False)
    major.add_argument(
        "--major",
        action="store_true",
        help="allow a MAJOR (1.0.0 is one): a decision, never a fragment's",
    )
    a = sub.add_parser("assemble", help="promote fragments", parents=[major])
    a.add_argument("--version", default="", metavar="X.Y.Z")
    a.add_argument("--check", action="store_true")
    v = sub.add_parser(
        "version",
        help="is X.Y.Z the number the fragments call for?",
        parents=[major],
    )
    v.add_argument("version", metavar="X.Y.Z")
    v.add_argument(
        "--rev", default="", help="read this commit, not the working tree"
    )
    args = ap.parse_args(argv)
    names = args.sections.split()

    top = git("rev-parse", "--show-toplevel")
    if top.returncode == 0:
        os.chdir(top.stdout.strip())

    if args.cmd == "check":
        return check(args.base, args.code_paths, args.file, args.dir, names)
    if args.cmd == "sections":
        return sections_check(args.base, args.file)
    if args.version and not VERSION_RE.match(args.version):
        raise SystemExit(
            f"changelog: --version {args.version!r} is not X.Y.Z (a "
            "pre-release suffix is refused, as bump-version refuses it)"
        )
    if args.cmd == "version":
        return version_check(
            args.version, args.file, args.dir, names, args.rev, args.major
        )
    if args.check and args.version:
        raise SystemExit(
            "changelog: --check and --version are opposites; --check mutates "
            "nothing."
        )
    return assemble(
        args.file, args.dir, names, args.version, args.check, major=args.major
    )


if __name__ == "__main__":
    raise SystemExit(main())
