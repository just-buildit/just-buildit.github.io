# just-buildit.github.io

Org-pages root for [github.com/just-buildit](https://github.com/just-buildit).

Serves the small static resources the toolchain depends on:

- `get-jrx.sh` — installs `jrx` (the universal entrypoint) on Linux, macOS and
    WSL
- `get-jrx.ps1` — installs the native PowerShell `jrx` on Windows: no bash, Git
    for Windows or MSYS2
- `get-jb.sh`, `get-jb.ps1` — the installers' old names, serving the same
    files so existing one-liners keep working
- `aliases.toml` — default-namespace alias manifest read by `jrx`
- `standard.mk` — the cross-org Makefile standard, vendored by every repo in
    `just-buildit` and `doppler-dsp`
- (eventually) `get-just-makeit.sh`, `get-just-buildit.sh`
- `index.html` — minimal landing page

## Using `standard.mk`

The shared Makefile every repo in `just-buildit` and `doppler-dsp` vendors.
Design: doppler-dsp/doppler#555. Scope and success criteria: the
just-buildit/.github README.

### Getting started (once)

```sh
curl -fsSL -o standard.mk https://just-buildit.github.io/standard.mk
```

- In `Makefile`: set the `HAS_*` flags and command variables, then
    `include standard.mk`. Nothing shared goes in this file.
- Repo-only targets go **below the `include`** in your `Makefile`, or in an
    optional `local.mk`. Either is fine; what matters is naming them in
    `LOCAL_TARGETS`, which is what puts them in `.PHONY`, in `help`, and under
    the same gates as the standard ones. (doppler keeps all 26 of its own
    targets in the `Makefile`; just-makeit has one, in `local.mk`.)
- Run `make lint`. Vendoring the file is what arms the drift gate — there is
    no second line to remember, and no way to forget it.

**Always fetch canonical; never copy another repo's `standard.mk`.** A sibling
may be behind, and an old enough copy has a drift gate that is switched off
while everything still reports green.

### Every day

| command                                |                                                               |
| -------------------------------------- | ------------------------------------------------------------- |
| `make help`                            | the real target list, generated from `##`, never hand-written |
| `make format`                          | fix formatting                                                |
| `make lint`                            | the gate CI runs — exactly this, nothing else                 |
| `make test` / `test-fast` / `test-all` | the suites                                                    |
| `make gates`                           | everything that guards a merge; run before pushing            |

### Changing something

- **Repo-specific** → change a variable in your `Makefile`.
- **Shared** → edit canonical here, then re-vendor in every adopter.
- **Never edit `standard.mk` in place.** It is vendored verbatim; a local edit
    is the fork this exists to prevent, and `make lint` fails on it.
- **A new linter** → add it to `LINT_TOOLS` and define `LINT_<tool>`; the
    pre-commit hook dispatches to the `make -s lint-<tool>` that results.

### Changelog fragments (`HAS_CHANGELOG = 1`)

An entry is a **file**, `changelog.d/<section>/<slug>.md`, never a line in
`CHANGELOG.md`: every PR appending to `[Unreleased]` made each merge conflict
every other open PR. The directory is the `### Section`; the content is the
entry verbatim, starting with `- `.

- Set `CHANGELOG_CODE_PATHS` (the paths whose change needs an entry), then
    `make standard-update` fetches `scripts/changelog.py`.
- `make lint` runs `changelog-check` (code changed → a fragment added; a
    hand-written `[Unreleased]` entry is refused; so is a code span holding
    a run of whitespace, which mdformat makes from a span wrapped across a
    line break) and `changelog-sections-check` (a released section is never
    edited).
- `make release-branch VERSION=x.y.z` promotes the fragments into the new
    section itself, and `tag-release` refuses while any is left.
- `release-branch` first refuses a number the fragments do not call for,
    before it branches or bumps: anything under `added/` makes the next
    MINOR, anything else the next PATCH, over the highest `vX.Y.Z` tag, and
    a skipped number is refused. A MAJOR (`1.0.0` is one) is a decision:
    `MAJOR=1` on the command line. To ask the same question alone:
    `make changelog-version-check VERSION=x.y.z`.
- `make release-branch VERSION=x.y.z RELEASE_BASE=bench/x.y.z` starts from
    that branch instead of origin/main, so a release carries its data and its
    bump in one PR. A base that does not contain origin/main is refused, and
    so is an empty one, before any branch is made.
- CI must pass the PR's base as `CHANGELOG_BASE`, with `fetch-depth: 0`.

### A dnf base in `CI_IMAGE_BASES` (`almalinux:8`)

For a CI leg that stands in for a user's machine, so it needs no distro mirror
at test time. The image is the stock distro plus one `bootstrap.toml` group,
built for amd64 and arm64 from `docker/dnf.Dockerfile`. It has no git, no extra
user and no `docker/ci-extra.sh`.

```make
CI_IMAGE_BASES       = ubuntu:24.04 almalinux:8
CI_IMAGE_BASE_GROUPS = almalinux:8=pkg-smoke
CI_IMAGE_BASE_SMOKE  = almalinux:8=pkg-smoke-image
```

- Name its group in `CI_IMAGE_BASE_GROUPS` (`[pkg-smoke.dnf]` here). Without
    that it installs `CI_IMAGE_GROUPS`, the full toolchain.
- `CI_IMAGE_BASE_SMOKE` is required: a make target of yours, run on the host
    with `IMAGE=<ref>` before the image is pushed.
- The pin is `CI_IMAGE_ALMALINUX_8`, with the same three lines beside it as an
    Ubuntu base. Adding it moves no Ubuntu line, so only the new base is built.
- dnf reads live mirrors, with no snapshot. The digest holds the packages, and
    the weekly run repins when the fingerprint (`rpm -qa`) moves.

### Packager image (`HAS_PACKAGER_IMAGE = 1`, needs `HAS_CI_IMAGE`)

A distro package build (rpm, from a `manylinux_2_28` base, so the glibc 2.28
floor its packages claim holds) needs its tools baked into an image. This
flag builds that image beside the CI image, from the vendored
`docker/packager.Dockerfile`, and pins it by digest in the same
`.github/ci-images.env` (`CI_PACKAGER_*`). CI pulls the digest, so no package
manager runs at CI time; only the weekly refresh reaches a mirror.

- Set `PACKAGER_IMAGE_REPO`, and `PACKAGER_GROUPS` if the package list is not
    the `packager` group of `bootstrap.toml` (`[packager.dnf]`).
- dnf reads the distro's **live** mirrors, at the refresh that builds the
    image. There is no snapshot to pin, unlike the CI image's apt snapshot.
    What holds the packages is the fingerprint (`rpm -qa`): a package that
    moved owes a repin, and the pin then records what was built.
- The source hash covers the packager's Dockerfile and only its own groups'
    tables of `bootstrap.toml`. A dev-group edit owes the packager nothing.
- Off by default. An adopter that never sets the flag keeps every pin, source
    hash and `ci-image-config` line it had; `make packager-image-check` exists
    only when the flag is on.

### What will stop you, and what it means

| message                                    | meaning                                              |
| ------------------------------------------ | ---------------------------------------------------- |
| `standard.mk differs from …`               | your copy drifted — re-fetch canonical               |
| `cannot fetch …`                           | the gate could not reach its reference, so it failed |
| `'X' has no '## description'`              | undocumented target, or a rule `help` omits          |
| `.PHONY targets with no recipe`            | a target that exits 0 having done nothing            |
| `HAS_X is on, but X_CMD is empty`          | flag enabled, its command never set                  |
| `… so this is a MINOR: 0.99.0`             | the fragments call for another number — cut that one |
| `would close issue(s) it does not declare` | a closing keyword before an issue it does not close  |

### One job per file

| file                      | owns                                                   |
| ------------------------- | ------------------------------------------------------ |
| `pyproject.toml`          | **which** tools, at **what** versions (`uv.lock` pins) |
| `Makefile`                | **how** they run — the only place a tool is named      |
| `.pre-commit-config.yaml` | **when** they run; dispatches to `make -s lint-*`      |
| `.github/workflows`       | calls `make <target>`; anything else is plumbing       |

`make lint` needs network, by design: it compares your vendored copy against
this file every time, with no cache. A gate that cannot reach its reference has
not passed — it has not run, and it says so by failing.

## How the mirror works

`jrx` runs just-runit's scripts from this site, so the site serves what
just-runit released and nothing else:

| Path                                               | Holds                                                |
| -------------------------------------------------- | ---------------------------------------------------- |
| `jbs/v<version>/`                                  | one release's scripts, from 0.24.0 on; never changed |
| `jbs/`, `get-jrx.*`, `get-jb.*`, `install-deps.sh` | the latest release's                                 |

`.github/workflows/mirror.yml` copies the latest release with
`scripts/served-scripts.py`: when just-runit releases, daily, and by hand. It
opens a pull request that merges itself once CI passes.

CI compares every one of these files with just-runit's tags, on every pull
request. To change a script, change it in just-runit and release it.

## Other projects' scripts

An alias in `aliases.toml` may name another project's script, such as
`get-doppler`. The site serves a copy, because raw.githubusercontent.com
refuses shared addresses with 403. The copy's path names its source:
`tools/<owner>/<repo>/<commit>/<path>`.

To move an alias to another commit of its project:

```sh
python3 scripts/served-tools.py repin get-doppler <full commit id>
```

CI compares every copy with the project's file at that commit, requires the
commit to be on the project's default branch, and requires the alias to carry
the copy's hash.

## Local edits

`aliases.toml`, `index.html` and `standard.mk` are hand-edited in this
repo. The mirror workflow does not touch them.

`standard.mk` is **canonical here**, and this repo is deliberately not one
of its adopters — it has no `Makefile`, so it consumes nothing it also
defines. Every adopter vendors a byte-identical copy and gates on the
difference (`make lint` runs a `standard-check` that fetches this file and
fails on any edit; when it can reach neither this file nor this repo's git
history, it fails rather than skips).

Publishing here does not turn an adopter red. A repo whose vendored files are,
together, exactly what canonical held at an earlier commit is *behind*:
`standard-check` passes and names the commit, so a release already under way
can finish. The automatic re-vendor PR brings it up to date. Design RFC: doppler-dsp/doppler#555; plan and success criteria:
the just-buildit/.github README.

## Pages settings

GitHub auto-enables Pages for repos named `<org>.github.io`; no
configuration needed. The `.nojekyll` file disables Jekyll processing
so raw files (including `.sh` and `.toml`) are served as-is.

## Authors

Matthew T. Hunter, Ph.D. and Claude Code et al. (AI Assistance)
