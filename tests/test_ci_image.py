"""The CI toolchain image standard (HAS_CI_IMAGE): its pin, Dockerfile, workflow.

The image is a snapshot: every input pinned, moved only by a commit. These
check the properties that claim rests on -- the pin is complete and round
trips; a new apt snapshot ALONE owes no repin while a moved fingerprint or
source does; the Dockerfile has no default for any input and installs
through a sha256-verified installer release; the workflow writes the pin
through the script alone and repins only when something moved. Stdlib only,
like the script: ``python3 -m unittest discover -s tests``.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
from unittest import mock
import os
import pathlib
import shutil
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "ci-image.py"
DOCKERFILE = ROOT / "docker" / "ci.Dockerfile"
WORKFLOW = ROOT / "github" / "workflows" / "ci-image.yml"
BASES = "ubuntu:24.04 ubuntu:22.04"

D = "sha256:" + "a" * 64
GOOD = {
    "CI_APT_SNAPSHOT": "20261002T000000Z",
    "CI_JB_VERSION": "v0.7.0",
    "CI_JB_SHA256": "b" * 64,
    "CI_BASE_2404": f"ubuntu:24.04@{D}",
    "CI_IMAGE_2404": f"ghcr.io/o/r-ci@{D}",
    "CI_IMAGE_FINGERPRINT_2404": "c" * 64,
    "CI_IMAGE_SOURCE_HASH_2404": "e" * 64,
    "CI_BASE_2204": f"ubuntu:22.04@{D}",
    "CI_IMAGE_2204": f"ghcr.io/o/r-ci@{D}",
    "CI_IMAGE_FINGERPRINT_2204": "d" * 64,
    "CI_IMAGE_SOURCE_HASH_2204": "e" * 64,
}


@contextlib.contextmanager
def _in_dir(path):
    """Run the body in ``path``. ``contextlib.chdir`` is 3.11+, and this
    suite runs on 3.9 too."""
    prev = os.getcwd()
    os.chdir(path)
    try:
        yield
    finally:
        os.chdir(prev)


class _Tree(unittest.TestCase):
    """A temporary adopter: the image sources, and the script run in it."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self._tmp.name)
        (self.root / "docker").mkdir()
        (self.root / ".github").mkdir()
        (self.root / "docker" / "ci.Dockerfile").write_text("FROM x\n")
        (self.root / "bootstrap.toml").write_text("[dev.apt]\n")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    #: Per-test overrides of the group declaration (CI_IMAGE_BASE_GROUPS).
    env_extra: "dict[str, str]" = {}

    def run_script(self, *args: str, stdin: str = "") -> subprocess.CompletedProcess:
        # The group declaration is set here, never inherited: the default is
        # the dev group for every base, as doppler's Makefile declares it.
        env = {**os.environ, "CI_IMAGE_BASES": BASES, "CI_IMAGE_GROUPS": "dev",
               "CI_IMAGE_BASE_GROUPS": ""}
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args],
            cwd=self.root, input=stdin, capture_output=True, text=True,
            env={**env, **self.env_extra},
        )

    def write_pin(self, values: "dict[str, str]", out: str = ".github/ci-images.env") -> subprocess.CompletedProcess:
        lines = "".join(f"{k}={v}\n" for k, v in values.items())
        return self.run_script("write-pin", "--out", out, stdin=lines)

    def source_hash(self, base: str = "ubuntu:24.04") -> str:
        r = self.run_script("source-hash", base)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout.strip()

    def source_hashes(self) -> "dict[str, str]":
        """The pin's per-base source hash keys, for each base in BASES."""
        return {f"CI_IMAGE_SOURCE_HASH_{k}": self.source_hash(b)
                for k, b in (("2404", "ubuntu:24.04"), ("2204", "ubuntu:22.04"))}


class TestThePin(_Tree):
    def test_a_complete_pin_round_trips_in_a_fixed_order(self):
        r = self.write_pin(GOOD)
        self.assertEqual(r.returncode, 0, r.stderr)
        text = (self.root / ".github/ci-images.env").read_text()
        body = [ln for ln in text.splitlines() if ln and not ln.startswith("#")]
        self.assertEqual(dict(ln.split("=", 1) for ln in body), GOOD)
        # Column 0 throughout: make `include`s it.
        self.assertFalse([ln for ln in text.splitlines() if ln[:1].isspace()])

    def test_a_pin_missing_or_misforming_a_key_is_refused(self):
        for k in ("CI_JB_SHA256", "CI_IMAGE_2204", "CI_APT_SNAPSHOT"):
            with self.subTest(missing=k):
                vals = {x: v for x, v in GOOD.items() if x != k}
                self.assertNotEqual(self.write_pin(vals).returncode, 0)
        with self.subTest(bad="unpinned base"):
            vals = {**GOOD, "CI_BASE_2404": "ubuntu:24.04"}
            self.assertNotEqual(self.write_pin(vals).returncode, 0)


class TestWhatOwesARepin(_Tree):
    def _changed(self, **moved: str) -> str:
        self.write_pin(GOOD)
        self.write_pin({**GOOD, **moved}, out="new.env")
        return self.run_script("changed", "--new", "new.env").stdout.strip()

    def test_a_new_snapshot_alone_owes_nothing(self):
        self.assertEqual(
            self._changed(CI_APT_SNAPSHOT="20261009T000000Z",
                          CI_IMAGE_2404=f"ghcr.io/o/r-ci@sha256:{'f' * 64}"),
            "changed=0",
        )

    def test_a_moved_fingerprint_owes_a_repin(self):
        self.assertEqual(
            self._changed(CI_IMAGE_FINGERPRINT_2204="9" * 64), "changed=1")

    def test_moved_sources_owe_a_repin(self):
        self.assertEqual(self._changed(CI_IMAGE_SOURCE_HASH_2204="9" * 64),
                         "changed=1")


class TestTheSourceHash(_Tree):
    def test_it_moves_with_each_input_and_with_the_extra_appearing(self):
        seen = {self.source_hash()}
        for path, text in (
            ("docker/ci.Dockerfile", "FROM y\n"),
            ("bootstrap.toml", "[dev.apt]\npackages = ['jq']\n"),
            ("docker/ci-extra.sh", "true\n"),
        ):
            with self.subTest(path=path):
                (self.root / path).write_text(text)
                h = self.source_hash()
                self.assertNotIn(h, seen)
                seen.add(h)

    def test_check_refuses_a_pin_from_other_sources(self):
        self.assertNotEqual(self.run_script("check").returncode, 0,
                            "no pin must fail, not pass")
        self.write_pin({**GOOD, **self.source_hashes()})
        self.assertEqual(self.run_script("check").returncode, 0)
        (self.root / "bootstrap.toml").write_text("[dev.apt]\n# moved\n")
        r = self.run_script("check")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("without a repin", r.stdout)


    # A bootstrap.toml as an adopter writes one: the release version in
    # [project], which no image layer reads, then the groups the image does.
    BOOT = (
        '[project]\nname = "p"\nversion = "{v}"\n\n'
        "[project.urls]\nhome = 'x'\n\n"
        "[dev.apt]\npackages = [\n  'jq',\n]{extra}\n"
    )

    def _boot(self, v: str = "0.1.0", extra: str = "") -> str:
        (self.root / "bootstrap.toml").write_text(
            self.BOOT.format(v=v, extra=extra))
        return self.source_hash()

    def test_a_version_bump_owes_no_repin(self):
        """doppler-dsp/doppler#1765: a release bumped the hash it never fed."""
        h = self._boot("0.1.0")
        self.assertEqual(self._boot("0.2.0"), h)
        self.write_pin({**GOOD, **self.source_hashes()})
        self.assertEqual(self.run_script("check").returncode, 0)

    def test_a_table_after_project_still_moves_it(self):
        """Leaving [project] ends at the next header, not the end of file."""
        h = self._boot()
        self.assertNotEqual(self._boot(extra="\n# moved"), h)
        moved = self.BOOT.format(v="0.1.0", extra="").replace("'jq'", "'yq'")
        (self.root / "bootstrap.toml").write_text(moved)
        self.assertNotEqual(self.source_hash(), h)


    def test_an_element_shaped_like_a_header_is_not_one(self):
        """``['project']`` alone on a line, inside an array, is a value."""
        boot = self.BOOT.format(v="0.1.0", extra="").replace(
            "  'jq',\n", "  ['project']\n")
        (self.root / "bootstrap.toml").write_text(boot)
        h = self.source_hash()
        (self.root / "bootstrap.toml").write_text(
            boot + "retries = 3\n")
        self.assertNotEqual(self.source_hash(), h,
                            "the key after the array went unhashed")


class TestKeysAndFingerprints(_Tree):
    def test_the_pin_key_is_the_tags_digits(self):
        self.assertEqual(self.run_script("key", "ubuntu:24.04").stdout.strip(),
                         "2404")
        self.assertEqual(
            self.run_script("key", f"ubuntu:22.04@{D}").stdout.strip(), "2204")

    def test_joining_arches_ignores_their_order(self):
        a = self.run_script("join-fingerprint", "amd64=a", "arm64=b").stdout
        b = self.run_script("join-fingerprint", "arm64=b", "amd64=a").stdout
        self.assertEqual(a, b)
        self.assertNotEqual(
            a, self.run_script("join-fingerprint", "amd64=a", "arm64=c").stdout)


D2 = "sha256:" + "b" * 64
PACKAGER_ON = {
    "PACKAGER_IMAGE_ENABLED": "1",
    "PACKAGER_GROUPS": "packager",
    "PACKAGER_BASE_AMD64": "quay.io/pypa/manylinux_2_28_x86_64",
    "PACKAGER_BASE_ARM64": "quay.io/pypa/manylinux_2_28_aarch64",
}
PACKAGER_GOOD = {
    **GOOD,
    "CI_PACKAGER_BASE_AMD64": f"quay.io/pypa/manylinux_2_28_x86_64@{D}",
    "CI_PACKAGER_BASE_ARM64": f"quay.io/pypa/manylinux_2_28_aarch64@{D}",
    "CI_PACKAGER_IMAGE": f"ghcr.io/o/r-packager@{D}",
    "CI_PACKAGER_FINGERPRINT": "e" * 64,
    "CI_PACKAGER_SOURCE_HASH": "f" * 64,
}


class _PackagerTree(_Tree):
    """An adopter with the packager on."""

    def setUp(self) -> None:
        super().setUp()
        (self.root / "docker" / "packager.Dockerfile").write_text("FROM x\n")

    def run_on(self, *args: str, stdin: str = "") -> subprocess.CompletedProcess:
        """The script with the packager on, as the workflow runs it."""
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args],
            cwd=self.root, input=stdin, capture_output=True, text=True,
            env={**os.environ, "CI_IMAGE_BASES": BASES, "CI_IMAGE_GROUPS": "dev",
                 "CI_IMAGE_BASE_GROUPS": "", **PACKAGER_ON},
        )

    def pin_on(self, values: "dict[str, str]", out: str = ".github/ci-images.env"):
        lines = "".join(f"{k}={v}\n" for k, v in values.items())
        return self.run_on("write-pin", "--out", out, stdin=lines)

    def packager_hash(self) -> str:
        return self.run_on("packager-source-hash").stdout.strip()

    def source_hash(self, base: str = "ubuntu:24.04") -> str:
        """The CI base's hash with the packager on: its groups are claimed,
        so the packager tables this class writes are claimed."""
        r = self.run_on("source-hash", base)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout.strip()


class TestThePackagerFamily(_PackagerTree):
    """HAS_PACKAGER_IMAGE: a second image in the same pin, off by default."""

    def test_a_dev_group_edit_owes_the_packager_nothing(self):
        """Only the packager's own groups feed its hash (one declaration)."""
        (self.root / "bootstrap.toml").write_text(
            "[dev.apt]\npackages = ['jq']\n\n[packager.dnf]\npackages = ['rpm-build']\n")
        before, ci_before = self.packager_hash(), self.source_hash()
        (self.root / "bootstrap.toml").write_text(
            "[dev.apt]\npackages = ['jq', 'yq']\n\n[packager.dnf]\npackages = ['rpm-build']\n")
        self.assertEqual(self.packager_hash(), before)
        # ...while the CI image, which installs dev, does owe a repin.
        self.assertNotEqual(self.source_hash(), ci_before)

    def test_naming_a_different_group_moves_it(self):
        before = self.packager_hash()
        r = subprocess.run(
            [sys.executable, str(SCRIPT), "packager-source-hash"],
            cwd=self.root, capture_output=True, text=True,
            env={**os.environ, "PACKAGER_IMAGE_ENABLED": "1",
                 "CI_IMAGE_BASES": BASES, "PACKAGER_GROUPS": "dev"})
        self.assertNotEqual(r.stdout.strip(), before)

    def test_with_no_groups_it_refuses_rather_than_hashing_nothing(self):
        r = subprocess.run(
            [sys.executable, str(SCRIPT), "packager-source-hash"],
            cwd=self.root, capture_output=True, text=True,
            env={**os.environ, "PACKAGER_IMAGE_ENABLED": "1",
                 "CI_IMAGE_BASES": BASES, "PACKAGER_GROUPS": ""})
        self.assertNotEqual(r.returncode, 0)

    def test_on_the_pin_appends_the_packager_block_after_the_ci_block(self):
        r = self.pin_on(PACKAGER_GOOD)
        self.assertEqual(r.returncode, 0, r.stderr)
        keys = [ln.split("=", 1)[0] for ln in
                (self.root / ".github/ci-images.env").read_text().splitlines()
                if ln and not ln.startswith("#")]
        self.assertEqual(keys[-5:], [
            "CI_PACKAGER_BASE_AMD64", "CI_PACKAGER_BASE_ARM64",
            "CI_PACKAGER_IMAGE", "CI_PACKAGER_FINGERPRINT",
            "CI_PACKAGER_SOURCE_HASH"])
        self.assertEqual(keys[: len(keys) - 5], list(GOOD)[: len(GOOD)])

    def test_off_a_pin_without_the_packager_keys_is_still_complete(self):
        """The flag off must not demand packager keys: an adopter is unchanged."""
        self.write_pin({**GOOD, **self.source_hashes()})
        self.assertEqual(self.run_script("check").returncode, 0)

    def test_on_a_pin_missing_a_packager_key_is_refused(self):
        for k in ("CI_PACKAGER_IMAGE", "CI_PACKAGER_SOURCE_HASH"):
            with self.subTest(missing=k):
                vals = {x: v for x, v in PACKAGER_GOOD.items() if x != k}
                self.assertNotEqual(self.pin_on(vals).returncode, 0)

    def test_on_an_unpinned_packager_base_is_refused(self):
        vals = {**PACKAGER_GOOD, "CI_PACKAGER_BASE_ARM64": "quay.io/x/y"}
        self.assertNotEqual(self.pin_on(vals).returncode, 0)

    def test_the_packager_dockerfile_is_not_an_input_to_the_ci_image(self):
        """Adding the packager must not move any adopter's CI source hash."""
        before = self.source_hash()
        (self.root / "docker" / "packager.Dockerfile").write_text("FROM y\n")
        self.assertEqual(self.source_hash(), before)

    def test_its_source_hash_moves_with_its_dockerfile_and_bootstrap(self):
        seen = {self.packager_hash()}
        for path, text in (
            ("docker/packager.Dockerfile", "FROM y\n"),
            ("bootstrap.toml", "[packager.dnf]\npackages = ['rpm-build']\n"),
        ):
            with self.subTest(path=path):
                (self.root / path).write_text(text)
                h = self.packager_hash()
                self.assertNotIn(h, seen)
                seen.add(h)

    def test_check_refuses_a_packager_pin_from_other_sources(self):
        self.pin_on({**PACKAGER_GOOD, **self.source_hashes()})
        r = self.run_on("check")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("packager's sources", r.stdout)
        self.pin_on({**PACKAGER_GOOD, **self.source_hashes(),
                     "CI_PACKAGER_SOURCE_HASH": self.packager_hash()})
        self.assertEqual(self.run_on("check").returncode, 0)

    def test_a_moved_packager_fingerprint_owes_a_repin_and_a_snapshot_alone_does_not(self):
        self.pin_on(PACKAGER_GOOD)
        self.pin_on({**PACKAGER_GOOD, "CI_APT_SNAPSHOT": "20261009T000000Z"},
                    out="new.env")
        self.assertEqual(self.run_on("changed", "--new", "new.env").stdout.strip(),
                         "changed=0")
        self.pin_on({**PACKAGER_GOOD, "CI_PACKAGER_FINGERPRINT": "9" * 64},
                    out="new.env")
        self.assertEqual(self.run_on("changed", "--new", "new.env").stdout.strip(),
                         "changed=1")


_FAKE_DOCKER = r"""#!/usr/bin/env python3
# A docker that answers `buildx imagetools inspect REF` from a script: the
# file named for REF (/ and : as _) holds one outcome per call, the last
# repeating. Every call is logged, so a test can see who was asked.
import json, os, pathlib, sys
d = pathlib.Path(os.environ["FAKE_DOCKER_DIR"])
ref = sys.argv[4]
with open(d / "calls.log", "a") as log:
    log.write(ref + "\n")
f = d / ref.replace("/", "_").replace(":", "_").replace("@", "_")
lines = f.read_text().split() if f.exists() else ["unknown"]
n = sum(1 for ln in (d / "calls.log").read_text().split() if ln == ref)
out = lines[min(n, len(lines)) - 1]
if out == "ok":
    print(json.dumps({"digest": "sha256:" + "f" * 64}))
    sys.exit(0)
sys.stderr.write({
    "429": "ERROR: toomanyrequests: Rate exceeded",
    "quota": "ERROR: toomanyrequests: Data limit exceeded",
    "unknown": "ERROR: " + ref + ": not found: manifest unknown",
}[out] + "\n")
sys.exit(1)
"""

REG = "public.ecr.aws/docker/library"
MIRROR = "mirror.gcr.io/library"
PINNED = f"ubuntu:24.04@{D}"


class TestTheBaseSource(_Tree):
    """`source`: where a pinned base is fetched from (#139).

    Docker Hub rate-limits anonymous pulls, and a buildx container build
    pulls its FROM where nothing retries it (doppler-dsp/doppler#1982). So
    the base's manifest is probed under retry, and the build is told which
    registry answered.
    """

    def setUp(self) -> None:
        super().setUp()
        self.fake = self.root / "fake"
        self.fake.mkdir()
        (self.fake / "docker").write_text(_FAKE_DOCKER)
        (self.fake / "docker").chmod(0o755)

    def answers(self, ref: str, *outcomes: str) -> None:
        name = ref.replace("/", "_").replace(":", "_").replace("@", "_")
        (self.fake / name).write_text("\n".join(outcomes) + "\n")

    def asked(self) -> "list[str]":
        log = self.fake / "calls.log"
        return log.read_text().split() if log.exists() else []

    def source(self, ref: str = PINNED, registry: str = REG,
               mirror: str = MIRROR, cmd: str = "source"):
        env = {**os.environ, "CI_IMAGE_BASES": BASES,
               "PATH": f"{self.fake}:{os.environ['PATH']}",
               "FAKE_DOCKER_DIR": str(self.fake),
               "CI_IMAGE_BASE_REGISTRY": registry,
               "CI_IMAGE_BASE_MIRROR": mirror,
               "CI_IMAGE_PULL_ATTEMPTS": "3", "CI_IMAGE_PULL_DELAY": "0"}
        args = [cmd, ref] if cmd == "source" else [cmd, "--refresh"]
        return subprocess.run([sys.executable, str(SCRIPT), *args],
                              cwd=self.root, env=env, capture_output=True,
                              text=True)

    def test_unset_names_the_base_and_asks_no_registry(self):
        """An adopter without the setting makes no new call at all."""
        r = self.source(registry="", mirror="")
        self.assertEqual((r.returncode, r.stdout.strip()), (0, PINNED))
        self.assertEqual(self.asked(), [])

    def test_a_registry_that_answers_is_the_source(self):
        self.answers(f"{REG}/{PINNED}", "ok")
        r = self.source()
        self.assertEqual(r.stdout.strip(), f"{REG}/{PINNED}", r.stderr)
        self.assertEqual(self.asked(), [f"{REG}/{PINNED}"])

    def test_a_rate_limit_is_retried_not_sent_to_the_mirror(self):
        self.answers(f"{REG}/{PINNED}", "429", "429", "ok")
        r = self.source()
        self.assertEqual(r.stdout.strip(), f"{REG}/{PINNED}", r.stderr)
        self.assertEqual(self.asked(), [f"{REG}/{PINNED}"] * 3)
        self.assertIn("retry 2/3", r.stderr)

    def test_a_quota_goes_to_the_mirror_at_once(self):
        """A volume quota outlasts any retry window (doppler#2256)."""
        self.answers(f"{REG}/{PINNED}", "quota")
        self.answers(f"{MIRROR}/{PINNED}", "ok")
        r = self.source()
        self.assertEqual(r.stdout.strip(), f"{MIRROR}/{PINNED}", r.stderr)
        self.assertEqual(self.asked(), [f"{REG}/{PINNED}", f"{MIRROR}/{PINNED}"])

    def test_retries_that_run_out_go_to_the_mirror(self):
        self.answers(f"{REG}/{PINNED}", "429")
        self.answers(f"{MIRROR}/{PINNED}", "ok")
        r = self.source()
        self.assertEqual(r.stdout.strip(), f"{MIRROR}/{PINNED}", r.stderr)
        self.assertEqual(self.asked().count(f"{REG}/{PINNED}"), 3)

    def test_a_missing_tag_fails_and_is_never_sent_to_the_mirror(self):
        """A tag the registry lacks is a typo, not an outage."""
        self.answers(f"{REG}/{PINNED}", "unknown")
        r = self.source()
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(r.stdout, "")
        self.assertIn("manifest unknown", r.stderr)
        self.assertEqual(self.asked(), [f"{REG}/{PINNED}"])

    def test_with_no_mirror_an_unreachable_registry_fails(self):
        self.answers(f"{REG}/{PINNED}", "quota")
        r = self.source(mirror="")
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(r.stdout, "")
        self.assertIn("CI_IMAGE_BASE_MIRROR is unset", r.stderr)

    def test_both_unreachable_fails(self):
        self.answers(f"{REG}/{PINNED}", "quota")
        self.answers(f"{MIRROR}/{PINNED}", "429")
        r = self.source()
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(r.stdout, "")

    def test_an_image_with_a_slash_is_fetched_as_named(self):
        """Only official images live on the mirrors' library paths."""
        ref = f"quay.io/pypa/manylinux_2_28_x86_64@{D}"
        self.answers(ref, "ok")
        r = self.source(ref)
        self.assertEqual(r.stdout.strip(), ref, r.stderr)
        self.assertEqual(self.asked(), [ref])

    def test_a_refresh_pins_the_digest_registry_free(self):
        """The pin names the image, not where it was fetched: changing the
        registry owes no repin."""
        for b in BASES.split():
            self.answers(f"{REG}/{b}", "ok")
        (self.root / ".github" / "ci-images.env").write_text(
            "CI_JB_VERSION=v0.7.0\nCI_JB_SHA256=" + "b" * 64 + "\n")
        spec = importlib.util.spec_from_file_location("ci_image", SCRIPT)
        self.assertIsNotNone(spec)
        assert spec is not None and spec.loader is not None
        ci_image = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(ci_image)
        read_pin = ci_image.read_pin
        env = {
            **os.environ,
            "CI_IMAGE_BASES": BASES,
            "PATH": f"{self.fake}:{os.environ['PATH']}",
            "FAKE_DOCKER_DIR": str(self.fake),
            "CI_IMAGE_BASE_REGISTRY": REG,
            "CI_IMAGE_BASE_MIRROR": MIRROR,
            "CI_IMAGE_PULL_ATTEMPTS": "3",
            "CI_IMAGE_PULL_DELAY": "0",
        }
        with patch.object(
            ci_image, "read_pin",
            lambda: read_pin(self.root / ".github" / "ci-images.env"),
        ), patch.object(
            ci_image, "_latest_jb", return_value=("v0.7.0", "b" * 64)
        ), patch.dict(os.environ, env):
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                result = ci_image.main(["inputs", "--refresh"])
        self.assertEqual(result, 0)
        self.assertIn(
            "CI_BASE_2404=ubuntu:24.04@sha256:" + "f" * 64,
            output.getvalue().splitlines(),
        )
        self.assertEqual(sorted(self.asked()),
                         sorted(f"{REG}/{b}" for b in BASES.split()))


class TestTheInstallerMovedRepository(_Tree):
    """#346: the installer's releases moved from just-bashit to just-runit.

    An adopter's pin still names a just-bashit release (v0.9.0, v0.10.0) when
    the re-vendor lands, and that re-vendor makes every base owe a rebuild
    from the PINNED inputs. just-runit has no such release, so the rebuild
    would 404: an old pin must be replaced on an ordinary run, not only by
    the weekly refresh.
    """

    LATEST = ("v0.21.0", "c" * 64)

    def _inputs(self, version: str) -> "tuple[dict[str, str], int]":
        """``inputs`` with no refresh on a complete pin; and how many times
        it asked for the latest release."""
        pin = {
            "CI_APT_SNAPSHOT": "20261019T100052Z",
            "CI_JB_VERSION": version,
            "CI_JB_SHA256": "b" * 64,
            "CI_BASE_2404": f"ubuntu:24.04@{D}",
            "CI_BASE_2204": f"ubuntu:22.04@{D}",
        }
        spec = importlib.util.spec_from_file_location("ci_image_moved", SCRIPT)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        env = {"CI_IMAGE_BASES": BASES, "HAS_PACKAGER_IMAGE": ""}
        with patch.object(mod, "read_pin", return_value=dict(pin)), \
                patch.object(mod, "_latest_jb",
                             return_value=self.LATEST) as latest, \
                patch.dict(os.environ, env):
            out = mod.inputs(False)
        moved = {k for k, v in pin.items() if out[k] != v}
        self.assertLessEqual(moved, {"CI_JB_VERSION", "CI_JB_SHA256"},
                             "only the installer may move without a refresh")
        return out, latest.call_count

    def test_a_just_bashit_pin_is_replaced_without_a_refresh(self):
        for version in ("v0.9.0", "v0.10.0", "v0.18.0", "v0.19.0"):
            with self.subTest(version=version):
                out, asked = self._inputs(version)
                self.assertEqual(
                    (out["CI_JB_VERSION"], out["CI_JB_SHA256"]), self.LATEST)
                self.assertEqual(asked, 1)

    def test_a_just_runit_pin_is_kept(self):
        """Or every rebuild would move the installer, and pin nothing."""
        for version in ("v0.20.0", "v0.20.1", "v1.0.0"):
            with self.subTest(version=version):
                out, asked = self._inputs(version)
                self.assertEqual(
                    (out["CI_JB_VERSION"], out["CI_JB_SHA256"]),
                    (version, "b" * 64))
                self.assertEqual(asked, 0)

    def test_both_images_fetch_what_the_pin_hashed(self):
        """ci-image.py hashes JB_REPO's JB_ASSET; each Dockerfile spells the
        same download out again, and then runs a path inside it."""
        spec = importlib.util.spec_from_file_location("ci_image_urls", SCRIPT)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        url = (f"https://github.com/{mod.JB_REPO}/releases/download/"
               "${JB_VERSION}/" + mod.JB_ASSET)
        package = mod.JB_ASSET.replace(".tar.gz", "").replace("-", "_")
        packager = DOCKERFILE.parent / "packager.Dockerfile"
        for f in (DOCKERFILE, packager):
            with self.subTest(file=f.name):
                code = " ".join(_instructions(f.read_text(encoding="utf-8")))
                self.assertEqual(
                    re.findall(r"https://github\.com/[^\"]+", code), [url])
                self.assertEqual(
                    re.findall(r"/tmp/jb/(src/\S+)", code),
                    [f"src/{package}/install-deps.sh"])


class TestPerBaseSourceHash(_Tree):
    """#3712: each base's hash reads its own groups, through one declaration."""

    BOOT = "[dev.apt]\npackages = ['jq']\n\n[bench.apt]\npackages = ['gcc-16']\n"

    def _boot(self, bench: str = "gcc-16") -> None:
        (self.root / "bootstrap.toml").write_text(
            self.BOOT.replace("'gcc-16'", f"'{bench}'"))

    def test_a_group_one_base_installs_moves_only_that_base(self):
        """Adding bench to 26.10 owes 26.10 a repin and 22.04/24.04 nothing."""
        self._boot()
        self.env_extra = {"CI_IMAGE_BASE_GROUPS": "ubuntu:24.04=dev,bench"}
        h24, h22 = self.source_hash("ubuntu:24.04"), self.source_hash("ubuntu:22.04")
        self._boot("gcc-17")
        self.assertNotEqual(self.source_hash("ubuntu:24.04"), h24)
        self.assertEqual(self.source_hash("ubuntu:22.04"), h22,
                         "a group the base does not install moved its hash")

    #: doppler's real shape: [tools.*] tables no image installs, the [project]
    #: table no layer reads, and the groups the images do. Keep this shape:
    #: it is the fixture that showed the orphan rule refusing doppler.
    DOPPLER = (
        "# the release preamble, above the first table\n"
        "retries = 3\n\n"
        '[project]\nname = "doppler"\nversion = "0.89.0"\n\n'
        '[tools.install-deps]\nsource = "just-bashit:install-deps"\n'
        "groups = ['runtime', 'dev']\n\n"
        '[tools.installer]\nsource = "just-bashit:installer"\n'
        'config = "tools.toml"\n\n'
        "[dev.apt]\npackages = ['jq']\n"
    )

    def _doppler(self, text: str = None) -> None:
        (self.root / "bootstrap.toml").write_text(text or self.DOPPLER)

    def test_an_unclaimed_tools_table_moves_every_base(self):
        """doppler's [tools.*] is no image's group, yet the old single hash
        covered it, so it still owes every base a repin. Sabotage: drop the
        unclaimed arm of ``_base_bytes`` and this goes red for 22.04."""
        self._doppler()
        h = {b: self.source_hash(b) for b in ("ubuntu:24.04", "ubuntu:22.04")}
        self._doppler(self.DOPPLER.replace("tools.toml", "lint.toml"))
        for b, before in h.items():
            with self.subTest(base=b):
                self.assertNotEqual(self.source_hash(b), before)

    def test_a_table_one_base_claims_moves_only_that_base(self):
        """bench is claimed by 24.04 alone, so its edit moves 24.04 and leaves
        22.04 byte-for-byte. Sabotage: keep every non-[project] table in every
        base and 22.04 moves, so this goes red."""
        self.env_extra = {"CI_IMAGE_BASE_GROUPS": "ubuntu:24.04=dev,bench"}
        bench = "\n[bench.apt]\npackages = ['gcc-16']\n"
        self._doppler(self.DOPPLER + bench)
        h24, h22 = self.source_hash("ubuntu:24.04"), self.source_hash("ubuntu:22.04")
        self._doppler(self.DOPPLER + bench.replace("gcc-16", "gcc-17"))
        self.assertNotEqual(self.source_hash("ubuntu:24.04"), h24)
        self.assertEqual(self.source_hash("ubuntu:22.04"), h22,
                         "a group only 24.04 claims moved 22.04's hash")

    def test_the_preamble_moves_every_base(self):
        """Top-level keys above the first table are no table, so they are no
        group's; they still move every hash. Sabotage: start=False in
        ``_base_bytes`` drops them, and both bases stop moving."""
        self._doppler()
        h = {b: self.source_hash(b) for b in ("ubuntu:24.04", "ubuntu:22.04")}
        self._doppler(self.DOPPLER.replace("retries = 3", "retries = 4"))
        for b, before in h.items():
            with self.subTest(base=b):
                self.assertNotEqual(self.source_hash(b), before)

    def test_migrate_moves_the_pin_with_no_rebuild(self):
        """The old global hash matches this tree, so the per-base values are
        written beside the same digests and fingerprints, and check passes."""
        (self.root / "bootstrap.toml").write_text("[dev.apt]\npackages = ['jq']\n")
        import importlib.util
        cwd = os.getcwd()
        try:
            os.chdir(self.root)
            spec = importlib.util.spec_from_file_location("_t_ci_image", SCRIPT)
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            legacy = mod._legacy_source_hash()
        finally:
            os.chdir(cwd)
        self.env_extra = {"CI_IMAGE_BASE_GROUPS": ""}
        # A legacy pin is the file the old script wrote, so it is written as
        # text: write-pin keeps only the keys the per-base schema lists.
        legacy_pin = "".join(f"{k}={v}\n" for k, v in GOOD.items()) + \
            f"CI_IMAGE_SOURCE_HASH={legacy}\n"
        legacy_pin = "".join(
            ln + "\n" for ln in legacy_pin.splitlines()
            if not ln.startswith(("CI_IMAGE_SOURCE_HASH_",)))
        (self.root / ".github").mkdir(exist_ok=True)
        (self.root / ".github/ci-images.env").write_text(legacy_pin)
        r = self.run_script("migrate", "--out", ".github/ci-images.env")
        self.assertEqual(r.returncode, 0, r.stderr)
        pin = (self.root / ".github/ci-images.env").read_text()
        self.assertNotIn("CI_IMAGE_SOURCE_HASH=", pin)
        for k in ("CI_IMAGE_2404", "CI_IMAGE_FINGERPRINT_2404",
                  "CI_IMAGE_2204", "CI_IMAGE_FINGERPRINT_2204", "CI_BASE_2404"):
            self.assertIn(f"{k}={GOOD[k]}\n", pin, k)
        self.assertEqual(self.run_script("check").returncode, 0)

    def test_migrate_refuses_a_pin_the_tree_does_not_match(self):
        """A pin not built from these sources owes a repin, which builds."""
        self._boot()
        self.env_extra = {"CI_IMAGE_BASE_GROUPS": ""}
        (self.root / ".github").mkdir(exist_ok=True)
        (self.root / ".github/ci-images.env").write_text(
            "".join(f"{k}={v}\n" for k, v in GOOD.items()
                    if not k.startswith("CI_IMAGE_SOURCE_HASH_"))
            + f"CI_IMAGE_SOURCE_HASH={'9' * 64}\n")
        before = (self.root / ".github/ci-images.env").read_text()
        r = self.run_script("migrate", "--out", ".github/ci-images.env")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("Repin", r.stderr)
        self.assertEqual((self.root / ".github/ci-images.env").read_text(), before)


#: Two image groups with tables between them that neither reads, after a
#: [project] table, whose last line is the comment about dev when it is read
#: the old way. The packager's is followed by another group's, so that a
#: comment about the next table would land in it under the old reading.
BOOT_330 = (
    "# the file's own note\n\n"
    "# about project\n[project]\nversion = '1'\n\n"
    "# about dev\n[dev.apt]\npackages = ['jq']\n\n"
    "# about windows\n[dev.winget]\npackages = ['Git.Git']\n\n"
    '[dev.winget."Git.Git"]\nvs_requires = ["A.B"]\n\n'
    "# about the packager\n[packager.dnf]\npackages = ['rpm-build']\n\n"
    "# about brew\n[dev.brew]\npackages = ['rust']\n"
)


class TestWhatATableIs(_PackagerTree):
    """#330: a Windows-only edit moves no image's hash. Two rules: a winget
    table is in no hash, and the comment block directly above a header is
    that table's, not the one before it."""

    def _moved(self, *edit: str, boot: "str | None" = None) -> "tuple[bool, bool]":
        """Replace edit[0] by edit[1]; did the base's and the packager's
        hash move?"""
        boot = BOOT_330 if boot is None else boot
        self.assertEqual(boot.count(edit[0]), 1, edit[0])
        path = self.root / "bootstrap.toml"
        path.write_text(boot)
        before = self.source_hash(), self.packager_hash()
        path.write_text(boot.replace(*edit))
        after = self.source_hash(), self.packager_hash()
        return before[0] != after[0], before[1] != after[1]

    def test_a_winget_edit_moves_nothing(self):
        for edit in (("'Git.Git'", "'Git.Git', 'ezwinports.make'"),
                     ('"A.B"', '"A.C"'),
                     ("# about windows", "# more\n# about windows")):
            with self.subTest(edit=edit):
                self.assertEqual(self._moved(*edit), (False, False))

    def test_the_packager_does_not_read_winget_either(self):
        boot = BOOT_330 + "\n[packager.winget]\npackages = ['x.y']\n"
        self.assertEqual(self._moved("'x.y'", "'x.z'", boot=boot),
                         (False, False))

    def test_a_linux_edit_still_moves_its_own_image(self):
        self.assertEqual(self._moved("'jq'", "'yq'"), (True, False))
        self.assertEqual(self._moved("# about dev", "# on dev"), (True, False))
        self.assertEqual(self._moved("'rpm-build'", "'rpm'"), (False, True))
        self.assertEqual(self._moved("# about the", "# on the"), (False, True))

    def test_a_comment_belongs_to_the_table_below_it(self):
        self.assertEqual(self._moved("# about brew", "# on brew"),
                         (True, False))

    def test_a_blank_line_leaves_a_comment_with_the_table_above(self):
        """After a table: that table's. The packager's comment is followed by
        a blank line here, so it is the winget table's, in no hash."""
        boot = BOOT_330.replace("# about the packager\n",
                                 "# about the packager\n\n")
        self.assertEqual(self._moved("# about the", "# on the", boot=boot),
                         (False, False))
        boot = BOOT_330.replace("# about brew\n", "# about brew\n\n")
        self.assertEqual(self._moved("# about brew", "# on brew", boot=boot),
                         (False, True))

    def test_above_the_first_table_a_blank_line_makes_the_preamble(self):
        """The preamble is every hash's; a comment directly above the first
        table is that table's, here one that no hash reads."""
        self.assertEqual(self._moved("the file's own", "a"), (True, True))
        self.assertEqual(self._moved("# about project", "# mine"),
                         (False, False))

    def test_a_comment_that_ends_the_file_is_the_last_tables(self):
        boot = BOOT_330 + "# the end\n"
        self.assertEqual(self._moved("# the end", "# fin", boot=boot),
                         (True, False))

    def test_a_comment_inside_an_array_stays_in_it(self):
        boot = BOOT_330.replace("['rpm-build']", "[\n# why\n'rpm-build']")
        self.assertEqual(self._moved("# why", "# how", boot=boot),
                         (False, True))


class TestMigrateTheOldReading(_PackagerTree):
    """A pin the script wrote before #330 is carried over without a rebuild,
    and only while this tree is what it was built from."""

    #: What the script at a0b3ac4 printed for BOOT_330 and the two Dockerfiles
    #: above: recorded, so that this does not test the old reading by itself.
    OLD = {
        "CI_IMAGE_SOURCE_HASH_2404": (
            "1a07e91c57b6510a397f21852b5a91d045e0d20d2aec43228ab373907795b1e7"),
        "CI_IMAGE_SOURCE_HASH_2204": (
            "1a07e91c57b6510a397f21852b5a91d045e0d20d2aec43228ab373907795b1e7"),
        "CI_PACKAGER_SOURCE_HASH": (
            "b1ca9e18ee1e030a4613b285078822d0fd8d1ec393931b316729b3d80866bbd8"),
    }
    LEGACY = "c74648d08c9c478fc0ad4c189501a6cc2731ba62e06662fd67a17dba66c31d19"

    def setUp(self) -> None:
        super().setUp()
        (self.root / "bootstrap.toml").write_text(BOOT_330)
        self.pin = self.root / ".github/ci-images.env"

    def _pin(self, **moved: str) -> "dict[str, str]":
        values = {**PACKAGER_GOOD, **self.OLD, **moved}
        r = self.pin_on(values)
        self.assertEqual(r.returncode, 0, r.stderr)
        return values

    def _migrated(self) -> "dict[str, str]":
        r = self.run_on("migrate", "--out", ".github/ci-images.env")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.run_on("check").returncode, 0)
        return dict(ln.split("=", 1) for ln in self.pin.read_text().splitlines()
                    if not ln.startswith("#"))

    def test_an_old_pin_owes_nothing_and_check_names_the_step(self):
        self._pin()
        self.assertEqual(self.run_on("owing").stdout.strip(), "")
        self.assertEqual(self.run_on("packager-owes").stdout.strip(), "0")
        r = self.run_on("check")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("make ci-image-migrate", r.stdout)

    def test_migrate_rewrites_the_hashes_and_nothing_else(self):
        old = self._pin()
        new = self._migrated()
        self.assertEqual({k for k in old if old[k] != new[k]}, set(self.OLD))
        self.assertEqual(self._migrated(), new, "a second run changed it")

    def test_one_old_hash_alone_is_still_stale(self):
        """Each hash is looked at: a pin with one old one is not current."""
        new = {"CI_IMAGE_SOURCE_HASH_2404": self.source_hash("ubuntu:24.04"),
               "CI_IMAGE_SOURCE_HASH_2204": self.source_hash("ubuntu:22.04"),
               "CI_PACKAGER_SOURCE_HASH": self.packager_hash()}
        for k in self.OLD:
            with self.subTest(old=k):
                self._pin(**{**new, k: self.OLD[k]})
                self.assertNotEqual(self.run_on("check").returncode, 0)
                self._migrated()

    def test_migrate_refuses_a_hash_neither_reading_gives(self):
        for k in self.OLD:
            with self.subTest(moved=k):
                self._pin(**{k: "9" * 64})
                before = self.pin.read_text()
                r = self.run_on("migrate", "--out", ".github/ci-images.env")
                self.assertNotEqual(r.returncode, 0)
                self.assertIn(k, r.stderr)
                self.assertEqual(self.pin.read_text(), before)

    def test_an_edited_tree_owes_the_rebuild(self):
        self._pin()
        (self.root / "bootstrap.toml").write_text(
            BOOT_330.replace("'jq'", "'yq'"))
        self.assertEqual(self.run_on("owing").stdout.split(), BASES.split())
        self.assertNotEqual(self.run_on("migrate", "--out", "x").returncode, 0)

    def test_the_one_global_hash_still_migrates(self):
        """The pin before the per-base hashes, under the old reading too."""
        values = {k: v for k, v in {**PACKAGER_GOOD, **self.OLD}.items()
                  if not k.startswith("CI_IMAGE_SOURCE_HASH_")}
        self.pin.write_text("".join(
            f"{k}={v}\n" for k, v in
            {**values, "CI_IMAGE_SOURCE_HASH": self.LEGACY}.items()))
        new = self._migrated()
        self.assertNotIn("CI_IMAGE_SOURCE_HASH", new)
        self.assertEqual({k for k in values if values[k] != new[k]},
                         {"CI_PACKAGER_SOURCE_HASH"})


class TestTheReVendorMigrates(_PackagerTree):
    """#330: the re-vendor PR migrates an adopter's pin, so the newer script
    does not turn it red. The shell function is read out of
    notify-adopters.yml and run against real make in an adopter shaped like
    doppler, holding a pin the script at a0b3ac4 wrote. Sabotage: drop the
    migrate call, and the old pin stays and check refuses it here."""

    FANOUT = ROOT / ".github" / "workflows" / "notify-adopters.yml"
    MAKEFILE = (
        "HAS_CI_IMAGE := 1\n"
        "HAS_PACKAGER_IMAGE := 1\n"
        "CI_IMAGE_REPO := ghcr.io/example/ci\n"
        f"CI_IMAGE_BASES := {BASES}\n"
        "CI_IMAGE_GROUPS := dev\n"
        "PACKAGER_IMAGE_REPO := ghcr.io/example/pkg\n"
        f"PACKAGER_IMAGE_BASE_AMD64 := {PACKAGER_ON['PACKAGER_BASE_AMD64']}\n"
        f"PACKAGER_IMAGE_BASE_ARM64 := {PACKAGER_ON['PACKAGER_BASE_ARM64']}\n"
        "PACKAGER_GROUPS := packager\n"
        "TEST_CMD := true\n"
        "TEST_FAST_CMD := true\n"
        "CLEAN_CMD := true\n"
        "include standard.mk\n"
    )

    def setUp(self) -> None:
        super().setUp()
        (self.root / "scripts").mkdir()
        shutil.copy(SCRIPT, self.root / "scripts" / "ci-image.py")
        shutil.copy(ROOT / "standard.mk", self.root / "standard.mk")
        (self.root / "Makefile").write_text(self.MAKEFILE)
        (self.root / "bootstrap.toml").write_text(BOOT_330)
        self.pin = self.root / ".github" / "ci-images.env"
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith(("CI_IMAGE_", "PACKAGER_"))}

    def function(self) -> str:
        m = re.search(r"(?ms)^( *)migrate_pin\(\) \{\n.*?^\1\}$",
                      self.FANOUT.read_text())
        self.assertIsNotNone(m, "notify-adopters.yml defines no migrate_pin")
        assert m is not None
        return m.group(0)

    def migrate_pin(self) -> subprocess.CompletedProcess:
        """The function as the fan-out calls it, from the clone's parent."""
        return subprocess.run(
            ["bash", "-c", f"set -euo pipefail\n{self.function()}\n"
                           'migrate_pin "$1"', "-", self.root.name],
            cwd=self.root.parent, capture_output=True, text=True,
            env=self.env)

    def make(self, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run(["make", "-s", *args], cwd=self.root,
                              capture_output=True, text=True, env=self.env)

    def old_pin(self, **moved: str) -> None:
        r = self.pin_on({**PACKAGER_GOOD, **TestMigrateTheOldReading.OLD,
                         **moved})
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_the_fan_out_commits_what_it_migrated(self):
        text = self.FANOUT.read_text()
        call = text.index('vfiles="$vfiles $(migrate_pin work)"')
        self.assertLess(text.index("vfiles=$(cd work && make -s"), call)
        self.assertLess(call, text.index("git status --porcelain -- $vfiles"))

    def test_an_old_pin_is_migrated_and_passes(self):
        self.old_pin()
        self.assertNotEqual(self.make("ci-image-check").returncode, 0,
                            "the fixture's pin is not an old one")
        r = self.migrate_pin()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip(), ".github/ci-images.env")
        self.assertEqual(r.stderr, "")
        c = self.make("ci-image-check")
        self.assertEqual(c.returncode, 0, c.stdout + c.stderr)

    def test_a_pin_that_owes_a_rebuild_is_left_and_named(self):
        self.old_pin(CI_IMAGE_SOURCE_HASH_2404="9" * 64)
        before = self.pin.read_text()
        r = self.migrate_pin()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip(), ".github/ci-images.env")
        self.assertIn("::warning::ci-image-migrate refused", r.stderr)
        self.assertEqual(self.pin.read_text(), before)

    def test_an_adopter_without_images_adds_nothing(self):
        (self.root / "Makefile").write_text(
            "TEST_CMD := true\nTEST_FAST_CMD := true\nCLEAN_CMD := true\n"
            "include standard.mk\n")
        r = self.migrate_pin()
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "", ""))


class TestThePackagerDockerfile(unittest.TestCase):
    """The real vendored file: every input is a build ARG with no default."""

    def test_no_arg_has_a_default(self):
        text = (ROOT / "docker" / "packager.Dockerfile").read_text()
        args = [ln for ln in text.splitlines()
                if re.match(r"^\s*ARG\s", ln)]
        self.assertTrue(args, "the packager Dockerfile declares no ARGs")
        for ln in args:
            with self.subTest(arg=ln):
                self.assertNotIn("=", ln)

    def test_the_base_is_an_arg_never_a_literal_image(self):
        """The glibc floor is the base's: the Dockerfile must not pick one."""
        text = (ROOT / "docker" / "packager.Dockerfile").read_text()
        self.assertRegex(text, r"(?m)^FROM \$\{BASE\}$")
        self.assertNotRegex(text, r"(?m)^FROM (?!\$\{BASE\}$)")


def _instructions(text: str) -> "list[str]":
    joined = re.sub(r"\\\n", " ", text)
    return [ln.strip() for ln in joined.splitlines()
            if ln.strip() and not ln.lstrip().startswith("#")]


class TestTheDockerfile(unittest.TestCase):
    text = DOCKERFILE.read_text(encoding="utf-8")

    def test_no_input_has_a_default(self):
        """A default would be a second copy of the pin, and the stale one."""
        args = [i for i in _instructions(self.text) if i.startswith("ARG ")]
        names = {a.split()[1].split("=")[0] for a in args}
        self.assertTrue({"BASE", "APT_SNAPSHOT", "JB_VERSION", "JB_SHA256",
                         "CI_IMAGE_GROUPS"} <= names, names)
        self.assertEqual([a for a in args if "=" in a], [])

    def test_the_installer_is_a_verified_release_not_jbx(self):
        code = " ".join(_instructions(self.text))
        self.assertIn("sha256sum -c", code)
        self.assertIn("releases/download/${JB_VERSION}/", code)
        for banned in ("get-jb.sh", "jrx install-deps", "jbx install-deps"):
            self.assertNotIn(banned, code,
                             "jrx resolves install-deps at run time: pinning "
                             "it pins nothing")

    def test_every_apt_get_is_bounded(self):
        calls = [c for i in _instructions(self.text) if i.startswith("RUN ")
                 for c in re.split(r"&&|;", i) if re.search(r"\bapt-get\b", c)]
        self.assertGreaterEqual(len(calls), 2, calls)
        self.assertEqual(
            [c for c in calls if "Timeout=" not in c or "Retries=" not in c], [])

    def test_no_syntax_directive(self):
        """`# syntax=` makes BuildKit fetch a frontend image from Docker Hub
        before it builds, anonymously and unretried (#139). Nothing here
        needs more than the built-in frontend."""
        self.assertNotRegex(self.text, r"(?im)^#\s*syntax\s*=")

    def test_the_optional_extra_cannot_fail_the_copy(self):
        """A COPY wildcard matching nothing fails; a file always present
        rides along, and the directory is a wildcard too."""
        self.assertRegex(self.text, r"(?m)^COPY bootstrap\.toml docke\[r\]/ci-extra\.s\[h\] ")


class TestTheWorkflow(unittest.TestCase):
    text = WORKFLOW.read_text(encoding="utf-8")

    def test_the_pin_is_written_only_by_the_script(self):
        self.assertIn("scripts/ci-image.py assemble", self.text)
        self.assertEqual(self.text.count("> .github/ci-images.env"), 0)

    def test_it_repins_only_when_something_moved(self):
        self.assertIn("steps.pin.outputs.changed == '1'", self.text)

    def test_a_branch_push_builds_only_what_owes(self):
        """A push builds the bases the pin says owe, and the packager when it
        owes; a schedule, a dispatch or a refresh builds every base. The
        decision is make's (ci-image-owing), so the YAML names no base.
        Sabotage: the push test is dropped, and a push builds every base."""
        self.assertRegex(
            self.text,
            r'(?s)all=\s+if \[ "\$REFRESH" = true \]; then all=1',
        )
        self.assertIn('make -s ci-image-owing CI_IMAGE_OWING_ALL="$all"', self.text)
        build = self.text[self.text.index("\n  build:"):]
        build = build[:build.index("\n  packager:")]
        self.assertIn("if: needs.resolve.outputs.owing != ''", build)
        packager = self.text[self.text.index("\n  packager:"):]
        packager = packager[:packager.index("\n  publish:")]
        self.assertIn("needs.resolve.outputs.packager_owes == '1'", packager)

    def test_an_unlanded_branch_repin_keeps_the_run_red(self):
        """Branch landing has no PR to be the signal, and a green run
        notifies nobody (doppler#1737): every default-branch run must fail
        while ci/repin-image's pin differs from the default branch's."""
        i = self.text.index("An unlanded repin keeps this run red")
        step = self.text[i:]
        self.assertIn("needs.resolve.outputs.landing == 'branch'", step)
        self.assertIn("-- .github/ci-images.env", step)
        self.assertIn("exit 1", step)
        # It is the LAST step: nothing after it can be skipped by its red.
        self.assertNotIn("\n      - name:", step[1:])

    def _run_unlanded_step(self, ls_rc: int, differs: bool) -> int:
        """Execute the step's real run: text with a stubbed git."""
        i = self.text.index("An unlanded repin keeps this run red")
        body = self.text[self.text.index("run: |", i) + len("run: |"):]
        lines = [ln[10:] if ln.startswith(" " * 10) else ln.strip()
                 for ln in body.splitlines()[1:]]
        script = "\n".join(lines)
        with tempfile.TemporaryDirectory() as tmp:
            stub = pathlib.Path(tmp) / "git"
            stub.write_text(
                "#!/bin/sh\n"
                'case "$1" in\n'
                f"  ls-remote) exit {ls_rc} ;;\n"
                f"  diff) exit {1 if differs else 0} ;;\n"
                "esac\nexit 0\n"
            )
            stub.chmod(0o755)
            env = {**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}",
                   "DEFAULT": "main",
                   "GITHUB_STEP_SUMMARY": str(pathlib.Path(tmp) / "s")}
            return subprocess.run(["bash", "-c", script], env=env,
                                  capture_output=True).returncode

    def test_the_unlanded_step_reads_every_ls_remote_answer(self):
        cases = [
            (2, False, 0),    # no branch: nothing owed
            (0, False, 0),    # branch matches the default branch
            (0, True, 1),     # an unlanded repin: red
            (128, False, 1),  # cannot tell (network, auth): red, not green
        ]
        for rc, differs, want in cases:
            with self.subTest(ls_remote=rc, differs=differs):
                self.assertEqual(self._run_unlanded_step(rc, differs), want)

    # ── Land the repin (#324) ─────────────────────────────────────────────
    SHA = "a" * 40
    TIP = "b" * 40
    PIN = "CI_IMAGE_2404=x"

    def _land_script(self) -> str:
        """The Land step's real `run:` text, cut where the step ends."""
        i = self.text.index("- name: Land the repin")
        body = self.text[self.text.index("run: |", i) + len("run: |"):]
        lines = []
        for ln in body.splitlines()[1:]:
            if ln.strip() and not ln.startswith(" " * 10):
                break
            lines.append(ln[10:])
        return "\n".join(lines)

    def _land(self, *, ref: str = "feat/x", tip: str = "", via_app: bool,
              landing: str = "pr", diff_rc: int = 0, check_rc: int = 0,
              push_rc: int = 0):
        """Run the Land step with stubbed git, gh, make and python3.

        Returns (exit code, calls, stdout). ``calls`` is every git, gh and
        make call in order, with its arguments; a dispatch also logs the
        token it ran under, and ci-image-check logs the pin file it saw.
        ``tip`` is the branch tip the fetch finds; empty means unmoved.
        """
        with tempfile.TemporaryDirectory() as tmp:
            t = pathlib.Path(tmp)
            log = t / "calls"
            stubs = {
                "git": 'echo "git $*" >> "$LOG"\n'
                       'case "$1" in\n'
                       '  rev-parse) echo "$TIP" ;;\n'
                       '  diff) exit "$DIFF_RC" ;;\n'
                       '  push) exit "$PUSH_RC" ;;\n'
                       "esac\n",
                "gh": 'echo "gh $*" >> "$LOG"\n'
                      'case "$1" in\n'
                      "  api) echo 4242 ;;\n"
                      '  pr) [ "$2" = view ] && exit 1 ;;\n'
                      '  workflow) echo "dispatch token $GH_TOKEN" >> "$LOG" ;;\n'
                      "esac\nexit 0\n",
                "make": 'if [ "$2" = ci-image-check ]; then\n'
                        '  echo "make check pin=$(cat .github/ci-images.env)"'
                        ' >> "$LOG"\n'
                        '  exit "$CHECK_RC"\n'
                        "fi\nexit 0\n",
                # `ci-image.py key ubuntu:24.04` -> 2404
                "python3": 'echo "${3//[^0-9]/}"\n',
            }
            bindir = t / "bin"
            bindir.mkdir()
            for name, body in stubs.items():
                p = bindir / name
                p.write_text("#!/usr/bin/env bash\n" + body)
                p.chmod(0o755)
            work = t / "work"
            (work / ".github").mkdir(parents=True)
            (work / ".github" / "ci-images.env").write_text("OLD=pin\n")
            (work / "new-pin.env").write_text(self.PIN + "\n")
            env = {
                **os.environ,
                "PATH": f"{bindir}:{os.environ['PATH']}",
                "LOG": str(log), "TIP": tip or self.SHA,
                "DIFF_RC": str(diff_rc), "CHECK_RC": str(check_rc),
                "PUSH_RC": str(push_rc),
                "GITHUB_SHA": self.SHA, "GITHUB_REF_NAME": ref,
                "GITHUB_RUN_ID": "1", "DEFAULT": "main",
                "GITHUB_STEP_SUMMARY": str(t / "summary"),
                "GH_TOKEN": "app-token" if via_app else "actions-token",
                "DISPATCH_TOKEN": "actions-token",
                "VIA_APP": "true" if via_app else "false",
                "APP_SLUG": "jb-re-vendor" if via_app else "",
                "OWING": "ubuntu:24.04 ubuntu:22.04", "PACKAGER_OWES": "0",
                "LANDING": landing, "CI_WORKFLOW": "ci.yml",
            }
            r = subprocess.run(["bash", "-c", self._land_script()], env=env,
                               cwd=work, capture_output=True, text=True)
            calls = log.read_text().splitlines() if log.exists() else []
        return r.returncode, calls, r.stdout + r.stderr

    @staticmethod
    def _verb(calls, tool, verb):
        return [c for c in calls
                if c.startswith(tool + " ") and c.split()[1] == verb]

    def test_the_app_lands_on_the_branch_without_force_or_dispatch(self):
        """Sabotage: restore `push -f`, or the dispatch under the App."""
        rc, calls, out = self._land(via_app=True)
        self.assertEqual(rc, 0, out)
        self.assertEqual(self._verb(calls, "git", "push"),
                         ["git push origin HEAD:feat/x"])
        self.assertEqual(self._verb(calls, "gh", "workflow"), [])
        self.assertIn("git config user.name jb-re-vendor[bot]", calls)
        self.assertIn(
            "git config user.email 4242+jb-re-vendor[bot]@users.noreply.github.com",
            calls)

    def test_the_subject_names_the_rebuilt_bases(self):
        rc, calls, out = self._land(via_app=True)
        self.assertEqual(rc, 0, out)
        self.assertIn(
            "git commit -m chore(ci): repin the CI image (2404, 2204)", calls)

    def test_the_fallback_pushes_unforced_then_dispatches(self):
        """No secrets: GITHUB_TOKEN's identity, an unforced push, and the
        dispatch after it, under GITHUB_TOKEN."""
        rc, calls, out = self._land(via_app=False)
        self.assertEqual(rc, 0, out)
        self.assertIn("git config user.name github-actions[bot]", calls)
        push = calls.index("git push origin HEAD:feat/x")
        run = calls.index("gh workflow run ci.yml --ref feat/x")
        self.assertLess(push, run)
        self.assertEqual(calls[run + 1], "dispatch token actions-token")

    def test_a_moved_tip_with_the_same_pin_lands_on_the_tip(self):
        """Sabotage: compare other paths or other commits; check before the
        new pin is in place."""
        rc, calls, out = self._land(via_app=True, tip=self.TIP)
        self.assertEqual(rc, 0, out)
        self.assertIn(
            f"git diff --quiet {self.SHA} {self.TIP} -- .github/ci-images.env",
            calls)
        checkout = calls.index(f"git checkout -q --detach {self.TIP}")
        check = calls.index(f"make check pin={self.PIN}")
        self.assertLess(checkout, check)
        self.assertLess(check, calls.index("git push origin HEAD:feat/x"))

    def test_a_moved_pin_stops_green_and_pushes_nothing(self):
        rc, calls, out = self._land(via_app=True, tip=self.TIP, diff_rc=1)
        self.assertEqual(rc, 0, out)
        self.assertIn("repin not landed", out)
        self.assertEqual(self._verb(calls, "git", "commit")
                         + self._verb(calls, "git", "push"), [])

    def test_a_tip_that_fails_the_check_is_red(self):
        """No newer image run is coming for a tip moved by a push that
        touched no input, so a quiet stop would leave a stale pin."""
        rc, calls, out = self._land(via_app=True, tip=self.TIP, check_rc=1)
        self.assertNotEqual(rc, 0, out)
        self.assertIn("::error::", out)
        self.assertEqual(self._verb(calls, "git", "push"), [])

    def test_a_failed_compare_is_red_not_a_quiet_stop(self):
        rc, calls, out = self._land(via_app=True, tip=self.TIP, diff_rc=128)
        self.assertNotEqual(rc, 0, out)
        self.assertEqual(self._verb(calls, "git", "push"), [])

    def test_a_rejected_push_is_red_and_dispatches_nothing(self):
        """The tip moved again between fetch and push: non-fast-forward."""
        for via_app in (True, False):
            with self.subTest(via_app=via_app):
                rc, calls, out = self._land(via_app=via_app, push_rc=1)
                self.assertNotEqual(rc, 0, out)
                self.assertEqual(self._verb(calls, "gh", "workflow"), [])

    def test_the_default_branch_forces_only_its_own_branch(self):
        """Under the App, only branch landing dispatches, and as
        GITHUB_TOKEN: the App has no Actions permission. Sabotage:
        dispatch with GH_TOKEN."""
        for landing, dispatched in (("pr", False), ("branch", True)):
            with self.subTest(landing=landing):
                rc, calls, out = self._land(ref="main", via_app=True,
                                            landing=landing)
                self.assertEqual(rc, 0, out)
                self.assertIn("git push -f origin HEAD:ci/repin-image", calls)
                runs = self._verb(calls, "gh", "workflow")
                self.assertEqual(
                    runs,
                    ["gh workflow run ci.yml --ref ci/repin-image"]
                    if dispatched else [])
                if dispatched:
                    self.assertIn("dispatch token actions-token", calls)
                    self.assertNotIn("dispatch token app-token", calls)

    def test_the_default_branch_lands_on_its_current_tip(self):
        """A pin commit on the built sha carries that sha's workflow files,
        and GitHub refuses the push once the default branch has changed one
        (#379). Sabotage: build ci/repin-image from the checked-out sha."""
        for landing in ("pr", "branch"):
            with self.subTest(landing=landing):
                rc, calls, out = self._land(ref="main", via_app=True,
                                            landing=landing, tip=self.TIP)
                self.assertEqual(rc, 0, out)
                order = [calls.index(c) for c in (
                    "git fetch -q --depth=1 origin refs/heads/main",
                    f"git checkout -q --detach {self.TIP}",
                    f"make check pin={self.PIN}",
                    "git switch -C ci/repin-image",
                    "git push -f origin HEAD:ci/repin-image")]
                self.assertEqual(order, sorted(order), calls)

    def test_the_default_branch_is_judged_as_any_other(self):
        """A pin that moved stops green; a failed compare or a tip the image
        was not built from is red. None of them pushes."""
        for kw, red in (({"diff_rc": 1}, False), ({"diff_rc": 128}, True),
                        ({"check_rc": 1}, True)):
            with self.subTest(**kw):
                rc, calls, out = self._land(ref="main", via_app=True,
                                            tip=self.TIP, **kw)
                self.assertEqual(rc != 0, red, out)
                self.assertEqual(self._verb(calls, "git", "push"), [])

    def test_pr_landing_opens_the_repin_pr(self):
        rc, calls, out = self._land(ref="main", via_app=True, landing="pr")
        self.assertEqual(rc, 0, out)
        create = [c for c in calls if c.startswith("gh pr create ")]
        self.assertEqual(len(create), 1, calls)
        self.assertIn("--base main --head ci/repin-image", create[0])
        self.assertIn(
            "--title chore(ci): repin the CI image (2404, 2204)", create[0])

    def test_the_app_token_is_minted_before_checkout_and_checks_out(self):
        """checkout writes its token into the remote, and git push uses it:
        checked out with GITHUB_TOKEN, the App's push is GITHUB_TOKEN's.
        Sabotage: drop `token:` from the publish job's checkout."""
        pub = self.text[self.text.index("\n  publish:"):]
        mint = pub.index("uses: actions/create-github-app-token@")
        checkout = pub.index("uses: actions/checkout@")
        self.assertLess(mint, checkout)
        self.assertRegex(
            pub[checkout:checkout + 200],
            r"with:\s+token: \$\{\{ steps\.app\.outputs\.token \|\| github\.token \}\}")
        self.assertIn(
            "GH_TOKEN: ${{ steps.app.outputs.token || github.token }}", pub)
        self.assertIn("DISPATCH_TOKEN: ${{ github.token }}", pub)

    def test_the_app_token_is_this_repo_and_two_permissions(self):
        """`owner` with an empty `repositories` widens the token to the
        whole installation; neither, and it is this repository. Only the
        permissions the step uses: the tip's Makefile runs with it."""
        pub = self.text[self.text.index("\n  publish:"):]
        mint = pub[pub.index("uses: actions/create-github-app-token@"):]
        mint = mint[:mint.index("\n\n")]
        self.assertNotRegex(mint, r"(?m)^\s+(owner|repositories):")
        perms = re.findall(r"(?m)^\s+(permission-[a-z-]+): (\w+)$", mint)
        self.assertEqual(sorted(perms), [("permission-contents", "write"),
                                         ("permission-pull-requests", "write")])

    def test_the_pin_is_not_an_image_input(self):
        """Listed, an App-pushed repin started a run whose concurrency group
        cancelled the run still landing it."""
        on = self.text[self.text.index("\non:"):self.text.index("\npermissions:")]
        paths = on[on.index("paths:"):]
        self.assertNotIn(".github/ci-images.env", paths)
        self.assertIn("docker/ci.Dockerfile", paths)

    def test_both_arches_build_natively(self):
        self.assertIn("ubuntu-24.04-arm", self.text)
        self.assertNotIn("setup-qemu", self.text)

    def test_no_env_var_shadows_a_bash_special(self):
        """`GROUPS: ...` in a step's env read as bash's builtin GROUPS array
        (the user's gids): `$GROUPS` expanded to a gid and every image was
        built installing no bootstrap group, with no error anywhere."""
        special = {"GROUPS", "UID", "EUID", "PPID", "RANDOM", "SECONDS",
                   "LINENO", "BASHPID", "BASH_VERSINFO", "SHELLOPTS",
                   "BASHOPTS", "FUNCNAME", "HOSTNAME", "HOSTTYPE", "OSTYPE"}
        keys = set(re.findall(r"(?m)^\s+([A-Z][A-Z0-9_]*):", self.text))
        self.assertTrue(keys, "the scan must find the env keys")
        self.assertEqual(sorted(keys & special), [])

    def test_settings_come_from_the_makefile(self):
        self.assertIn("make -s ci-image-config", self.text)
        self.assertIn("make ci-image-smoke", self.text)

    def test_the_build_fetches_its_base_from_the_probed_registry(self):
        """The FROM is pulled inside BuildKit, where nothing retries it, so
        the build's BASE is what `ci-image-base` answered (#139)."""
        build = self.text[self.text.index("\n  build:"):]
        build = build[:build.index("\n  packager:")]
        self.assertIn('base_ref=$(make -s ci-image-base REF=', build)
        self.assertIn('--build-arg BASE="$base_ref"', build)

    def test_every_script_call_takes_make_s_environment(self):
        """The workflow's steps that call the script eval `make -s
        ci-image-env`, the one environment make's recipes use, so the two
        cannot disagree about the packager or the base groups. Sabotage: the
        eval is dropped from the pin step, and the count falls short."""
        self.assertGreaterEqual(
            self.text.count('eval "$(make -s ci-image-env)"'), 3)


class TestTheRecipes(unittest.TestCase):
    """The real make recipes, driven in a scratch consumer shaped like doppler:
    the image and the packager on, and a `[packager.dnf]` table that the
    packager claims. Each recipe reads the same environment, so the checks
    pass on the migrated pin, and the packager block survives a migrate
    byte for byte. Sabotage: drop a variable from `_std_ci_env` and the
    packager's lines, or its check, go red here."""

    DOCK = (
        "[dev.apt]\npackages = ['jq']\n\n"
        "[packager.dnf]\npackages = ['gcc']\n"
    )
    MAKEFILE = (
        "HAS_CI_IMAGE := 1\n"
        "HAS_PACKAGER_IMAGE := 1\n"
        "CI_IMAGE_REPO := ghcr.io/example/ci\n"
        "CI_IMAGE_BASES := ubuntu:22.04 ubuntu:24.04\n"
        "CI_IMAGE_GROUPS := dev\n"
        "PACKAGER_IMAGE_REPO := ghcr.io/example/pkg\n"
        "PACKAGER_IMAGE_BASE_AMD64 := quay.io/pypa/manylinux_2_28_x86_64\n"
        "PACKAGER_IMAGE_BASE_ARM64 := quay.io/pypa/manylinux_2_28_aarch64\n"
        "PACKAGER_GROUPS := packager\n"
        "TEST_CMD := true\n"
        "TEST_FAST_CMD := true\n"
        "CLEAN_CMD := true\n"
        "include standard.mk\n"
    )

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self._tmp.name)
        (self.root / "scripts").mkdir()
        (self.root / "docker").mkdir()
        (self.root / ".github").mkdir()
        shutil.copy(SCRIPT, self.root / "scripts" / "ci-image.py")
        shutil.copy(ROOT / "standard.mk", self.root / "standard.mk")
        (self.root / "Makefile").write_text(self.MAKEFILE)
        (self.root / "docker" / "ci.Dockerfile").write_text("FROM x\n")
        (self.root / "docker" / "packager.Dockerfile").write_text("FROM y\n")
        (self.root / "bootstrap.toml").write_text(self.DOCK)
        self.env = {**os.environ, "GITHUB_SHA": "abcdef1234567890"}
        for k in ("CI_IMAGE_BASES", "CI_IMAGE_GROUPS", "CI_IMAGE_BASE_GROUPS",
                  "PACKAGER_IMAGE_ENABLED", "PACKAGER_GROUPS"):
            self.env.pop(k, None)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def make(self, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run(["make", "-s", *args], cwd=self.root,
                              capture_output=True, text=True, env=self.env)

    def workflow(self, cmd: str) -> subprocess.CompletedProcess:
        """Run ``cmd`` the way the workflow's steps do: the environment
        evaled from ``make -s ci-image-env``, then the command."""
        return subprocess.run(
            ["bash", "-c", 'set -e; eval "$(make -s ci-image-env)"; ' + cmd],
            cwd=self.root, capture_output=True, text=True, env=self.env)

    def _pin_values(self) -> "dict[str, str]":
        """A legacy pin built from this tree, as a pre-per-base adopter has
        it: the packager's hash is the one make computes, under its env."""
        spec = importlib.util.spec_from_file_location("ci_recipes", SCRIPT)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        with _in_dir(self.root):
            legacy = mod._legacy_source_hash()
        pk = self.workflow("python3 scripts/ci-image.py packager-source-hash")
        self.assertEqual(pk.returncode, 0, pk.stderr)
        values = {
            "CI_APT_SNAPSHOT": "20261002T000000Z",
            "CI_JB_VERSION": "v0.9.0",
            "CI_JB_SHA256": "a" * 64,
            "CI_IMAGE_SOURCE_HASH": legacy,
            "CI_PACKAGER_BASE_AMD64": "quay.io/pypa/manylinux_2_28_x86_64@sha256:" + "1" * 64,
            "CI_PACKAGER_BASE_ARM64": "quay.io/pypa/manylinux_2_28_aarch64@sha256:" + "2" * 64,
            "CI_PACKAGER_IMAGE": "ghcr.io/example/pkg@sha256:" + "3" * 64,
            "CI_PACKAGER_FINGERPRINT": "4" * 64,
            "CI_PACKAGER_SOURCE_HASH": pk.stdout.strip(),
        }
        for d, k in (("c", "2204"), ("d", "2404")):
            values[f"CI_BASE_{k}"] = (
                f"ubuntu:{k[:2]}.{k[2:]}@sha256:" + d * 64)
            values[f"CI_IMAGE_{k}"] = "ghcr.io/example/ci@sha256:" + d * 64
            values[f"CI_IMAGE_FINGERPRINT_{k}"] = "b" * 64
        return values

    def _write_pin(self, values: "dict[str, str]") -> None:
        (self.root / ".github" / "ci-images.env").write_text(
            "".join(f"{k}={v}\n" for k, v in values.items()))

    def test_migrate_keeps_the_packager_block_and_every_check_passes(self):
        """The recipes, in order, on a legacy pin: check names the migrate
        step; migrate writes the per-base hashes and keeps the five packager
        lines byte-identical; then ci-image-check, packager-image-check and
        ci-image-owing all agree that nothing owes."""
        values = self._pin_values()
        self._write_pin(values)
        before = self.make("ci-image-check")
        self.assertNotEqual(before.returncode, 0)
        self.assertIn("ci-image-migrate", before.stdout)

        migrate = self.make("ci-image-migrate")
        self.assertEqual(migrate.returncode, 0, migrate.stderr)
        pin = (self.root / ".github" / "ci-images.env").read_text()
        for k in ("CI_PACKAGER_BASE_AMD64", "CI_PACKAGER_BASE_ARM64",
                  "CI_PACKAGER_IMAGE", "CI_PACKAGER_FINGERPRINT",
                  "CI_PACKAGER_SOURCE_HASH"):
            self.assertIn(f"{k}={values[k]}\n", pin, k)
        for k in ("2204", "2404"):
            self.assertIn(f"CI_IMAGE_SOURCE_HASH_{k}=", pin)

        check = self.make("ci-image-check")
        self.assertEqual(check.returncode, 0, check.stdout + check.stderr)
        packager = self.make("packager-image-check")
        self.assertEqual(packager.returncode, 0,
                         packager.stdout + packager.stderr)
        owing = self.make("ci-image-owing")
        self.assertEqual(owing.returncode, 0, owing.stderr)
        self.assertEqual(owing.stdout.splitlines(),
                         ["owing=", "packager_owes=0"])

    def test_owing_that_fails_prints_no_owing_line(self):
        """When the script fails, `ci-image-owing` must exit nonzero and print
        no `owing=` line: the workflow reads that line, so an empty or partial
        answer would read as "nothing owes". The script is made to fail by
        clearing the base list, so it refuses ("CI_IMAGE_BASES is empty").
        Sabotage: the recipe's `|| exit 1` is replaced by the old printf form,
        and the recipe exits 0 with an empty `owing=`; this test goes red."""
        self._write_pin(self._pin_values())
        r = self.make("ci-image-owing", "CI_IMAGE_BASES=")
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertNotIn("owing=", r.stdout)
        self.assertNotIn("packager_owes=", r.stdout)


    def test_the_workflow_environment_gives_the_same_answers(self):
        """The steps that eval `make -s ci-image-env` compute the same source
        hashes make does: the check passes under the workflow's environment
        too, and each base's hash equals the pin's. Sabotage: the workflow
        environment drops the packager, and the packager's check goes red."""
        self._write_pin(self._pin_values())
        self.assertEqual(self.make("ci-image-migrate").returncode, 0)
        r = self.workflow("python3 scripts/ci-image.py check")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        pin = dict(
            line.split("=", 1)
            for line in (self.root / ".github" / "ci-images.env")
            .read_text().splitlines()
            if "=" in line
        )
        for base, k in (("ubuntu:22.04", "2204"), ("ubuntu:24.04", "2404")):
            h = self.workflow(f"python3 scripts/ci-image.py source-hash {base}")
            self.assertEqual(h.stdout.strip(), pin[f"CI_IMAGE_SOURCE_HASH_{k}"])

class TestADnfBase(_Tree):
    """A dnf base (almalinux:8) beside the Ubuntu ones: its own Dockerfile,
    groups, key and smoke, no apt snapshot, and no Ubuntu line moved."""

    DNF = "almalinux:8"
    KEY = "ALMALINUX_8"
    ALL = f"{BASES} {DNF}"

    def setUp(self) -> None:
        super().setUp()
        (self.root / "docker" / "dnf.Dockerfile").write_text("FROM y\n")
        (self.root / "docker" / "ci-extra.sh").write_text("true\n")
        self._boot("gcc")
        self.env_extra = {
            "CI_IMAGE_BASES": self.ALL,
            "CI_IMAGE_BASE_GROUPS": f"{self.DNF}=smoke",
            "CI_IMAGE_BASE_SMOKE": f"{self.DNF}=image-smoke",
        }

    def _boot(self, pkg: str, dev: str = "a") -> None:
        (self.root / "bootstrap.toml").write_text(
            f'[dev.apt]\npackages = ["{dev}"]\n'
            f'[smoke.dnf]\npackages = ["{pkg}"]\n'
        )

    def _out(self, *args: str, stdin: str = "") -> str:
        r = self.run_script(*args, stdin=stdin)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout.strip()

    def _hashes(self) -> "dict[str, str]":
        return {b: self._out("source-hash", b) for b in self.ALL.split()}

    def _pin(self) -> "dict[str, str]":
        h = self._hashes()
        return {
            **GOOD,
            "CI_IMAGE_SOURCE_HASH_2404": h["ubuntu:24.04"],
            "CI_IMAGE_SOURCE_HASH_2204": h["ubuntu:22.04"],
            f"CI_BASE_{self.KEY}": f"almalinux:8@{D}",
            f"CI_IMAGE_{self.KEY}": f"ghcr.io/o/r-ci@{D}",
            f"CI_IMAGE_FINGERPRINT_{self.KEY}": "f" * 64,
            f"CI_IMAGE_SOURCE_HASH_{self.KEY}": h[self.DNF],
        }

    def _lines(self, values: "dict[str, str]") -> str:
        return "".join(f"{k}={v}\n" for k, v in values.items())

    def test_adding_it_moves_no_ubuntu_hash(self):
        """Sabotage: hash DNF_DOCKERFILE into every base, and this is red."""
        with_it = self._hashes()
        self.env_extra = {}
        (self.root / "docker" / "dnf.Dockerfile").unlink()
        (self.root / "bootstrap.toml").write_text(
            '[dev.apt]\npackages = ["a"]\n'
        )
        for base in BASES.split():
            self.assertEqual(self._out("source-hash", base), with_it[base])

    def test_only_its_own_inputs_move_it(self):
        before = self._hashes()

        def moved() -> "list[str]":
            now = self._hashes()
            return [b for b in before if now[b] != before[b]]

        self._boot("gcc-c++")
        self.assertEqual(moved(), [self.DNF])
        self._boot("gcc", dev="b")
        self.assertEqual(moved(), BASES.split())
        self._boot("gcc")
        (self.root / "docker" / "dnf.Dockerfile").write_text("FROM z\n")
        self.assertEqual(moved(), [self.DNF])
        (self.root / "docker" / "dnf.Dockerfile").write_text("FROM y\n")
        (self.root / "docker" / "ci-extra.sh").write_text("false\n")
        self.assertEqual(moved(), BASES.split())

    def test_its_key_names_the_distro_and_ubuntu_keys_stand(self):
        self.assertEqual(self._out("key", self.DNF), self.KEY)
        self.assertEqual(self._out("key", "rockylinux:8"), "ROCKYLINUX_8")
        self.assertEqual(self._out("key", "ubuntu:24.04"), "2404")

    def test_the_build_and_the_matrix_name_its_dockerfile(self):
        self.assertEqual(
            self._out("dockerfile", self.DNF), "docker/dnf.Dockerfile"
        )
        self.env_extra = {
            **self.env_extra,
            "GITHUB_SHA": "0123456789",
            "CI_APT_SNAPSHOT": GOOD["CI_APT_SNAPSHOT"],
        }
        rows = json.loads(self._out("matrix", "--owing", self.ALL))["include"]
        self.assertEqual(
            {(r["key"], r["dockerfile"], r["groups"]) for r in rows},
            {
                ("2404", "docker/ci.Dockerfile", "dev"),
                ("2204", "docker/ci.Dockerfile", "dev"),
                (self.KEY, "docker/dnf.Dockerfile", "smoke"),
            },
        )

    def test_a_first_build_owes_alone_and_picks_no_snapshot(self):
        """Sabotage: drop snapshot_plan's is_dnf skip, and the override
        appears."""
        full = self._pin()
        pin = {k: v for k, v in full.items() if self.KEY not in k}
        (self.root / ".github" / "ci-images.env").write_text(self._lines(pin))
        self.assertEqual(self._out("owing"), self.DNF)
        spec = importlib.util.spec_from_file_location("ci_image_d", SCRIPT)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        with mock.patch.dict(os.environ, {"CI_IMAGE_BASES": self.ALL}):
            plan = mod.snapshot_plan(pin, False, "20261212T120000Z")
        self.assertEqual(plan, {"CI_APT_SNAPSHOT": GOOD["CI_APT_SNAPSHOT"]})

    def test_the_pin_is_written_read_and_checked(self):
        pin = self.root / ".github" / "ci-images.env"
        self._out("write-pin", "--out", str(pin), stdin=self._lines(self._pin()))
        self.assertIn(f"\nCI_IMAGE_{self.KEY}=ghcr.io/", pin.read_text())
        self._out("check")
        self._boot("clang")
        self.assertNotEqual(self.run_script("check").returncode, 0)
        self.assertEqual(self._out("owing"), self.DNF)

    def test_an_apt_snapshot_for_it_is_refused(self):
        bad = {**self._pin(), f"CI_APT_SNAPSHOT_{self.KEY}": "20261212T120000Z"}
        r = self.run_script("write-pin", "--out", "x", stdin=self._lines(bad))
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("no listed base has key", r.stderr)

    def test_without_a_smoke_it_is_refused(self):
        """An image nothing smoked must not be pinned. Sabotage: drop
        smoke_for's refusal, and both calls pass."""
        pin = self.root / ".github" / "ci-images.env"
        pin.write_text(self._lines(self._pin()))
        self.assertEqual(self._out("smoke", self.DNF), "image-smoke")
        self.assertEqual(self._out("smoke", "ubuntu:24.04"), "")
        self.env_extra = {**self.env_extra, "CI_IMAGE_BASE_SMOKE": ""}
        for args in (("smoke", self.DNF), ("check",)):
            r = self.run_script(*args)
            self.assertNotEqual(r.returncode, 0, args)
            self.assertIn("CI_IMAGE_BASE_SMOKE", r.stderr)

    def test_make_smokes_it_with_its_own_target_on_the_host(self):
        """`make ci-image-smoke BASE=` runs the named target with IMAGE, and
        docker for a base with none. Sabotage: drop the dispatch, and docker
        runs for both."""
        shutil.copy(ROOT / "standard.mk", self.root)
        (self.root / "scripts").mkdir()
        shutil.copy(SCRIPT, self.root / "scripts")
        (self.root / "bin").mkdir()
        docker = self.root / "bin" / "docker"
        docker.write_text("#!/bin/sh\necho DOCKER \"$@\"\n")
        docker.chmod(0o755)
        (self.root / "Makefile").write_text(
            "TEST_CMD = true\nTEST_FAST_CMD = true\nCLEAN_PATHS = d/\n"
            "HAS_CI_IMAGE = 1\nCI_IMAGE_REPO = ghcr.io/o/r-ci\n"
            f"CI_IMAGE_BASES = {self.ALL}\n"
            f"CI_IMAGE_BASE_GROUPS = {self.DNF}=smoke\n"
            f"CI_IMAGE_BASE_SMOKE = {self.DNF}=image-smoke\n"
            "include standard.mk\n"
            "image-smoke:\n\t@echo OWN $(IMAGE)\n"
        )
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("MAKE", "MFLAGS", "CI_IMAGE_"))}
        env["PATH"] = f"{self.root / 'bin'}:{env['PATH']}"

        def smoke(base: str) -> str:
            r = subprocess.run(
                ["make", "-s", "ci-image-smoke", "IMAGE=i:1", f"BASE={base}"],
                cwd=self.root, env=env, capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            return r.stdout

        own = smoke(self.DNF)
        self.assertIn("OWN i:1", own)
        self.assertNotIn("DOCKER", own)
        self.assertIn("DOCKER run", smoke("ubuntu:24.04"))

    def test_the_dockerfile_holds_the_shared_rules(self):
        """Stock plus the groups: no default input, a verified installer, no
        extras, and the fingerprint under the name the workflow reads."""
        text = (ROOT / "docker" / "dnf.Dockerfile").read_text()
        code = "\n".join(
            ln for ln in text.splitlines() if not ln.startswith("#")
        )
        args = re.findall(r"^ARG (.+)$", code, re.M)
        self.assertEqual(
            args, ["BASE", "JB_VERSION", "JB_SHA256", "CI_IMAGE_GROUPS"]
        )
        self.assertIn("sha256sum -c", code)
        self.assertIn("/etc/ci-image-fingerprint", code)
        for absent in ("ci-extra", "useradd", "dnf install", "apt"):
            self.assertNotIn(absent, code)


class TestOptIn(unittest.TestCase):
    def test_the_files_are_vendored_only_under_has_ci_image(self):
        mk = (ROOT / "standard.mk").read_text(encoding="utf-8")
        block = mk[mk.index("ifeq ($(HAS_CI_IMAGE),1)"):]
        block = block[: block.index("\nendif")]
        for f in ("scripts/ci-image.py", "docker/ci.Dockerfile",
                  "docker/dnf.Dockerfile",
                  ".github/workflows/ci-image.yml"):
            self.assertIn(f, block)
            self.assertNotIn(f"VENDORED_FILES += {f}",
                             mk.replace(block, ""))
        # `.github/` is served from `github/`: the source must exist there.
        self.assertTrue(WORKFLOW.exists())


class TestTheAptSnapshots(_Tree):
    """Per-base apt snapshots (#315): a new base picks its own, the existing
    bases keep the pinned global one, refresh converges, and a stray, malformed
    or redundant override is refused."""

    G = "20261002T000000Z"
    NOW = "20261212T120000Z"
    OLD_OVERRIDE = "20261115T000000Z"
    ALL = "ubuntu:24.04 ubuntu:22.04 ubuntu:26.10"

    def _ci_image(self):
        spec = importlib.util.spec_from_file_location("ci_image_t", SCRIPT)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def _plan(self, pin, refresh=False, bases=ALL):
        mod = self._ci_image()
        with mock.patch.dict(os.environ, {"CI_IMAGE_BASES": bases}):
            return mod.snapshot_plan(pin, refresh, self.NOW)

    def test_adding_a_base_leaves_existing_lines_byte_identical(self):
        """The new base gets its own snapshot line, placed above its digest;
        removing its lines from the pin leaves the old pin's bytes intact.
        Sabotage: plan ignores the pin for existing bases, and they get
        overrides, so the plan assertion below goes red."""
        self.write_pin(GOOD)
        before = (self.root / ".github/ci-images.env").read_text()
        plan = self._plan(GOOD)
        self.assertEqual(plan["CI_APT_SNAPSHOT"], self.G)
        self.assertEqual(plan["CI_APT_SNAPSHOT_2610"], self.NOW)
        self.assertNotIn("CI_APT_SNAPSHOT_2404", plan)
        self.assertNotIn("CI_APT_SNAPSHOT_2204", plan)
        new = {
            **GOOD, **plan,
            "CI_BASE_2610": f"ubuntu:26.10@{D}",
            "CI_IMAGE_2610": f"ghcr.io/o/r-ci@{D}",
            "CI_IMAGE_FINGERPRINT_2610": "a" * 64,
            "CI_IMAGE_SOURCE_HASH_2610": "e" * 64,
        }
        self.env_extra = {"CI_IMAGE_BASES": self.ALL}
        try:
            r = self.run_script(
                "write-pin", "--out", "new.env",
                stdin="".join(f"{k}={v}\n" for k, v in new.items()))
        finally:
            self.env_extra = {}
        self.assertEqual(r.returncode, 0, r.stderr)
        after = (self.root / "new.env").read_text().splitlines()
        added = [ln for ln in after if "2610" in ln.split("=")[0]]
        self.assertEqual(
            [ln for ln in after if "2610" not in ln.split("=")[0]],
            before.splitlines(),
            "adding a base changed an existing pin line")
        i = after.index(f"CI_APT_SNAPSHOT_2610={self.NOW}")
        self.assertEqual(after[i + 1].split("=")[0], "CI_BASE_2610",
                         "the override is not above its base's digest")
        self.assertEqual(len(added), 5)

    def test_a_first_build_shares_one_snapshot(self):
        """No pinned global: every base takes the one fresh date, so no
        override is needed and none is written."""
        plan = self._plan({})
        self.assertEqual(plan, {"CI_APT_SNAPSHOT": self.NOW})

    def test_the_local_build_reads_its_override(self):
        """`snapshot` reads the environment the inputs were sourced into:
        the new base gets its override, the others the global.
        Sabotage: snapshot_for ignores the override, and the 26.10 assertion
        goes red."""
        self.env_extra = {
            "CI_IMAGE_BASES": self.ALL,
            "CI_APT_SNAPSHOT": self.G,
            "CI_APT_SNAPSHOT_2610": self.NOW,
        }
        try:
            r = self.run_script("snapshot", "ubuntu:26.10")
            self.assertEqual(r.stdout.strip(), self.NOW, r.stderr)
            r = self.run_script("snapshot", "ubuntu:24.04")
            self.assertEqual(r.stdout.strip(), self.G, r.stderr)
        finally:
            self.env_extra = {}

    def test_refresh_converges_and_drops_overrides(self):
        """A refresh moves the global key and drops every override, so every
        base converges on one date. Sabotage: refresh keeps the pinned
        override, and the plan keeps it."""
        pin = {
            **GOOD,
            "CI_BASE_2610": f"ubuntu:26.10@{D}",
            "CI_APT_SNAPSHOT_2610": self.OLD_OVERRIDE,
        }
        plan = self._plan(pin, refresh=True)
        self.assertEqual(plan, {"CI_APT_SNAPSHOT": self.NOW})

    def test_a_stray_malformed_or_equal_override_is_refused(self):
        """write-pin refuses an override for no listed base, a value that is
        not a timestamp, and one equal to the global snapshot. Sabotage:
        _overrides does nothing, and the refusals below go red."""
        cases = {
            "stray key": {**GOOD, "CI_APT_SNAPSHOT_9999": self.NOW},
            "malformed": {**GOOD, "CI_APT_SNAPSHOT_2404": "2026-11-15"},
            "equal to global": {**GOOD, "CI_APT_SNAPSHOT_2404": self.G},
        }
        for name, values in cases.items():
            with self.subTest(case=name):
                r = self.write_pin(values)
                self.assertNotEqual(r.returncode, 0, "accepted")
                self.assertIn("refusing to write CI_APT_SNAPSHOT_", r.stderr)


class TestWhatOwes(_Tree):
    """The per-base predicate (#315): each base owes by its own keys and its
    own groups; the workflow builds only what owes and carries the rest."""

    ALL = "ubuntu:24.04 ubuntu:22.04 ubuntu:26.10"
    BOOT = "[dev.apt]\npackages = ['jq']\n\n[bench.apt]\npackages = ['gcc-16']\n"

    def _ci_image(self):
        spec = importlib.util.spec_from_file_location("ci_image_owes", SCRIPT)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def _owing(self, pin, refresh=False, bases=ALL):
        mod = self._ci_image()
        env = {"CI_IMAGE_BASES": bases, "CI_IMAGE_GROUPS": "dev",
               "CI_IMAGE_BASE_GROUPS": "ubuntu:24.04=dev,bench"}
        with mock.patch.dict(os.environ, env), _in_dir(self.root):
            return mod.owing(pin, refresh)

    def _pinned(self, bases="ubuntu:24.04 ubuntu:22.04"):
        """A pin whose 24.04 and 22.04 source hashes match this tree."""
        prev = self.env_extra
        self.env_extra = {"CI_IMAGE_BASE_GROUPS": "ubuntu:24.04=dev,bench"}
        try:
            return {**GOOD, **self.source_hashes()}
        finally:
            self.env_extra = prev

    def _arrange(self, packager: bool = False) -> None:
        """The tree the assemble tests share: bench on 24.04 only, and the
        packager on when asked, with its Dockerfile and its arch bases."""
        self._boot_bench()
        self.env_extra = {
            "CI_IMAGE_BASES": "ubuntu:22.04 ubuntu:24.04 ubuntu:26.10",
            "CI_IMAGE_BASE_GROUPS": "ubuntu:24.04=dev,bench",
        }
        if packager:
            (self.root / "docker" / "packager.Dockerfile").write_text("FROM x\n")
            self.env_extra |= {
                "PACKAGER_IMAGE_ENABLED": "1",
                "PACKAGER_GROUPS": "packager",
                "PACKAGER_BASE_AMD64": "quay.io/pypa/manylinux_2_28_x86_64",
                "PACKAGER_BASE_ARM64": "quay.io/pypa/manylinux_2_28_aarch64",
            }

    def test_a_new_base_owes_alone(self):
        """26.10 has no pinned keys, so it owes; the pinned bases do not.
        Sabotage: owing returns every base, and the assertion goes red."""
        self._boot_bench()
        pin = self._pinned()
        self.assertEqual(self._owing(pin), ["ubuntu:26.10"])

    def test_a_moved_bench_table_owes_only_its_claimant(self):
        """bench is claimed by 24.04 alone: editing it owes 24.04 and not
        22.04. Sabotage: the predicate ignores the source hash, and nothing
        owes, so the assertion goes red."""
        self._boot_bench()
        pin = self._pinned()
        self._boot_bench(gcc="gcc-17")
        self.env_extra = {"CI_IMAGE_BASE_GROUPS": "ubuntu:24.04=dev,bench"}
        try:
            self.assertEqual(self._owing(pin, bases="ubuntu:24.04 ubuntu:22.04"),
                             ["ubuntu:24.04"])
        finally:
            self.env_extra = {}

    def test_an_unclaimed_table_or_a_refresh_owes_every_base(self):
        """A [tools.*] table no base claims is in every base's hash, so it
        owes all of them; so does a refresh. Sabotage: the unclaimed arm is
        dropped from the hash, and the first assertion goes red."""
        self._boot_bench()
        pin = self._pinned()
        (self.root / "bootstrap.toml").write_text(
            self.BOOT + "\n[tools.x]\nsource = 'a'\n")
        self.env_extra = {"CI_IMAGE_BASE_GROUPS": "ubuntu:24.04=dev,bench"}
        try:
            self.assertEqual(
                self._owing(pin, bases="ubuntu:24.04 ubuntu:22.04"),
                ["ubuntu:24.04", "ubuntu:22.04"])
        finally:
            self.env_extra = {}
        # A refresh owes every base even when every pinned hash matches the
        # tree: the pin below is built from the tree as it now stands, so
        # only the refresh flag can make a base owe.
        pin = self._pinned()
        bases = "ubuntu:24.04 ubuntu:22.04"
        self.assertEqual(self._owing(pin, bases=bases), [])
        self.assertEqual(self._owing(pin, refresh=True, bases=bases),
                         ["ubuntu:24.04", "ubuntu:22.04"])

    def _committed(self, pin):
        """Write ``pin`` as the committed pin, for assemble to read."""
        (self.root / ".github").mkdir(exist_ok=True)
        (self.root / ".github/ci-images.env").write_text(
            "".join(f"{k}={v}\n" for k, v in pin.items()))

    def _fresh_2610(self):
        return {"CI_BASE_2610": "ubuntu:26.10@sha256:" + "b" * 64,
                "CI_IMAGE_2610": "ghcr.io/x/ci@sha256:" + "c" * 64,
                "CI_IMAGE_FINGERPRINT_2610": "e" * 64,
                "CI_IMAGE_SOURCE_HASH_2610": "d" * 64}

    def test_a_non_owing_base_keeps_its_pinned_lines_byte_identical(self):
        """22.04 and 24.04 do not owe, so assemble writes the committed lines
        for them even though the fresh inputs disagree. Sabotage: assemble
        takes the fresh value for every base, and the comparison goes red."""
        self._arrange()
        committed = {**self._pinned(), **self._fresh_2610()}
        committed.pop("CI_BASE_2610")
        committed.pop("CI_IMAGE_2610")
        committed.pop("CI_IMAGE_FINGERPRINT_2610")
        committed.pop("CI_IMAGE_SOURCE_HASH_2610")
        self._committed(committed)
        before = (self.root / ".github/ci-images.env").read_text()
        # Everything the workflow's inputs carry, plus stale 22.04 and 24.04
        # lines that assemble must replace with the committed ones.
        stale = {k: "stale-" + v for k, v in self._pinned().items()
                 if "2204" in k or "2404" in k}
        fresh_in = "".join(f"{k}={v}\n" for k, v in {
            **self._pinned(), **stale, **self._fresh_2610()}.items())
        self._boot_bench()
        r = self.run_script("assemble", "--owing", "ubuntu:26.10",
                            "--out", ".github/new.env", stdin=fresh_in)
        self.assertEqual(r.returncode, 0, r.stderr)
        new = (self.root / ".github/new.env").read_text()
        for line in before.splitlines(True):
            if line.split("=", 1)[0] in (
                "CI_BASE_2204", "CI_IMAGE_2204",
                "CI_IMAGE_FINGERPRINT_2204", "CI_IMAGE_SOURCE_HASH_2204",
                "CI_BASE_2404", "CI_IMAGE_2404",
                "CI_IMAGE_FINGERPRINT_2404", "CI_IMAGE_SOURCE_HASH_2404",
            ):
                self.assertIn(line, new)
        self.assertIn("CI_IMAGE_2610=ghcr.io/x/ci@sha256:", new)

    def test_an_owing_base_left_out_of_the_built_list_is_refused(self):
        """26.10 owes by its missing keys, so a run that did not build it
        must be refused: its old lines would be kept. Sabotage: the subset
        check is removed, and assemble writes a pin that lacks 26.10."""
        self._arrange()
        self._committed(self._pinned())
        r = self.run_script("assemble", "--owing", "",
                            "--out", ".github/new.env", stdin="")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("ubuntu:26.10 owes a rebuild", r.stderr)

    def test_a_built_base_with_missing_fresh_lines_is_refused(self):
        """A base in the built list must bring all four fresh keys; one
        missing is refused, not silently carried. Sabotage: the fresh-key
        check is removed, and assemble writes an incomplete pin."""
        self._arrange()
        self._committed(self._pinned())
        fresh = {**self._fresh_2610()}
        fresh.pop("CI_IMAGE_FINGERPRINT_2610")
        r = self.run_script("assemble", "--owing", "ubuntu:26.10",
                            "--out", ".github/new.env",
                            stdin="".join(f"{k}={v}\n" for k, v in fresh.items()))
        self.assertNotEqual(r.returncode, 0)
        # assemble's own refusal, not write-pin's shape check behind it.
        self.assertIn("was built but lacks", r.stderr)
        self.assertIn("CI_IMAGE_FINGERPRINT_2610", r.stderr)

    def test_an_owing_packager_left_unbuilt_is_refused(self):
        """A packager that owes by its own keys or sources is refused when
        the workflow says it was not built. Sabotage: packager_owes is
        ignored in assemble, and the refusal does not happen."""
        self._arrange(packager=True)
        self._committed(self._pinned())
        r = self.run_script("assemble", "--owing", "ubuntu:26.10",
                            "--packager-owes", "0",
                            "--out", ".github/new.env",
                            stdin="".join(f"{k}={v}\n" for k, v in
                                          self._fresh_2610().items()))
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("packager owes", r.stderr)

    def test_a_ci_base_owing_does_not_make_the_packager_owe(self):
        """The packager owes by its own keys and sources, never because a CI
        base does. Sabotage: packager_owes returns owing for any base, and the
        packager assertion goes red."""
        (self.root / "docker" / "packager.Dockerfile").write_text("FROM x\n")
        env = {"PACKAGER_IMAGE_ENABLED": "1", "PACKAGER_GROUPS": "packager",
               "PACKAGER_BASE_AMD64": "quay.io/pypa/manylinux_2_28_x86_64",
               "PACKAGER_BASE_ARM64": "quay.io/pypa/manylinux_2_28_aarch64"}
        pk = subprocess.run(
            [sys.executable, str(SCRIPT), "packager-source-hash"],
            cwd=self.root, capture_output=True, text=True,
            env={**os.environ, "CI_IMAGE_BASES": self.ALL, **env})
        self.assertEqual(pk.returncode, 0, pk.stderr)
        pin = {
            **{k: v for k, v in PACKAGER_GOOD.items()
               if k.startswith("CI_PACKAGER") or k.startswith("CI_JB")
               or k == "CI_APT_SNAPSHOT"},
            "CI_PACKAGER_SOURCE_HASH": pk.stdout.strip(),
        }
        (self.root / ".github").mkdir(exist_ok=True)
        (self.root / ".github/ci-images.env").write_text(
            "".join(f"{k}={v}\n" for k, v in pin.items()))
        r = subprocess.run(
            [sys.executable, str(SCRIPT), "packager-owes"], cwd=self.root,
            capture_output=True, text=True,
            env={**os.environ, "CI_IMAGE_BASES": self.ALL, **env})
        self.assertEqual(r.stdout.strip(), "0", r.stderr)

    def test_a_stray_override_in_the_pin_fails_check(self):
        """check validates the overrides a committed pin carries, not only
        write-pin. Sabotage: check skips _overrides, and check passes."""
        text = "".join(f"{k}={v}\n" for k, v in self._pinned().items())
        (self.root / ".github").mkdir(exist_ok=True)
        (self.root / ".github/ci-images.env").write_text(
            text + "CI_APT_SNAPSHOT_9999=20261212T000000Z\n")
        r = self.run_script("check")
        self.assertNotEqual(r.returncode, 0, "check passed a stray override")
        self.assertIn("no listed base has key", r.stderr)

    def test_the_tag_is_the_bases_own_snapshot(self):
        """A 26.10 image is tagged with the snapshot it was built from, which
        is its override, not the global one. Sabotage: tag reads the global
        key, and the 26.10 assertion goes red."""
        self.env_extra = {
            "CI_IMAGE_BASES": self.ALL,
            "CI_APT_SNAPSHOT": "20261002T000000Z",
            "CI_APT_SNAPSHOT_2610": "20261212T120000Z",
            "GITHUB_SHA": "abcdef1234567890",
        }
        try:
            r = self.run_script("tag", "ubuntu:26.10")
            self.assertEqual(r.stdout.strip(), "20261212T120000Z-abcdef1",
                             r.stderr)
            r = self.run_script("tag", "ubuntu:24.04")
            self.assertEqual(r.stdout.strip(), "20261002T000000Z-abcdef1",
                             r.stderr)
        finally:
            self.env_extra = {}

    def _legacy(self) -> str:
        """The legacy global hash of the tree as it now stands."""
        mod = self._ci_image()
        with _in_dir(self.root):
            return mod._legacy_source_hash()

    def _legacy_pin(self, legacy_hash: str) -> "dict[str, str]":
        """The pin as a pre-per-base adopter has it: one global hash."""
        pin = self._pinned()
        for k in ("2204", "2404"):
            pin.pop(f"CI_IMAGE_SOURCE_HASH_{k}")
        pin["CI_IMAGE_SOURCE_HASH"] = legacy_hash
        return pin

    def test_a_legacy_pin_this_tree_matches_owes_nothing(self):
        """A legacy pin the tree still matches was built from these bytes, so
        no base owes: the re-vendor push builds nothing, and `migrate` writes
        the per-base hashes later. Sabotage: the legacy arm is dropped, and
        both bases owe."""
        self._arrange()
        pin = self._legacy_pin(self._legacy())
        self.assertEqual(
            self._owing(pin, bases="ubuntu:24.04 ubuntu:22.04"), [])

    def test_a_legacy_pin_whose_hash_moved_owes_every_base(self):
        """A legacy pin the tree no longer matches owes as it did before.
        Sabotage: any legacy pin is treated as current, and nothing owes."""
        self._arrange()
        pin = self._legacy_pin("0" * 64)
        self.assertEqual(
            self._owing(pin, bases="ubuntu:24.04 ubuntu:22.04"),
            ["ubuntu:24.04", "ubuntu:22.04"])

    def test_check_names_migrate_for_a_legacy_pin(self):
        """check fails on a legacy pin, and says to run the migrate step
        rather than a rebuild. Sabotage: the hint is dropped."""
        self._arrange()
        (self.root / ".github").mkdir(exist_ok=True)
        pin = self._legacy_pin(self._legacy())
        (self.root / ".github/ci-images.env").write_text(
            "".join(f"{k}={v}\n" for k, v in pin.items()))
        r = self.run_script("check")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("make ci-image-migrate", r.stdout)

    def test_check_says_what_moved(self):
        """A base whose sources moved is named as moved, with both hashes.
        Sabotage: the message reverts to one that reads as the opposite."""
        self._arrange()
        self.env_extra = {**self.env_extra,
                          "CI_IMAGE_BASES": "ubuntu:22.04 ubuntu:24.04"}
        self._committed({**self._pinned(),
                         "CI_IMAGE_SOURCE_HASH_2404": "f" * 64})
        r = self.run_script("check")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("its sources moved without a repin", r.stdout)
        self.assertIn("pinned hash: " + "f" * 64, r.stdout)

    def test_the_matrix_gives_each_owing_base_its_own_tag(self):
        """The build matrix is the script's: one entry per owing base and arch,
        tagged from that base's own snapshot. Sabotage: the tag reads the
        global snapshot, and the 26.10 entries' tag goes wrong."""
        self.env_extra = {
            "CI_IMAGE_BASES": "ubuntu:24.04 ubuntu:26.10",
            "CI_APT_SNAPSHOT": "20261002T000000Z",
            "CI_APT_SNAPSHOT_2610": "20261212T120000Z",
            "GITHUB_SHA": "abcdef1234567890",
        }
        r = self.run_script("matrix", "--owing", "ubuntu:26.10")
        self.assertEqual(r.returncode, 0, r.stderr)
        entries = json.loads(r.stdout)["include"]
        self.assertEqual([(e["base"], e["arch"]) for e in entries],
                         [("ubuntu:26.10", "amd64"),
                          ("ubuntu:26.10", "arm64")])
        self.assertEqual({e["tag"] for e in entries},
                         {"20261212T120000Z-abcdef1"})

    def test_the_matrix_refuses_an_unlisted_base(self):
        """A base the pin does not list cannot be built, so the call fails and
        the workflow's step with it. Sabotage: the check is dropped, and the
        call prints entries for a base nobody listed."""
        self.env_extra = {"GITHUB_SHA": "abcdef1234567890"}
        r = self.run_script("matrix", "--owing", "ubuntu:9.99")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("is not a listed base", r.stderr)

    def test_env_prints_exports_that_survive_an_eval(self):
        """The workflow evals `env`, so a base list with spaces must come out
        quoted. Sabotage: the value is printed unquoted, and the eval splits
        it into words."""
        self.env_extra = {"CI_IMAGE_BASES": "ubuntu:24.04 ubuntu:26.10"}
        r = self.run_script("env")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("export CI_IMAGE_BASES='ubuntu:24.04 ubuntu:26.10'\n",
                      r.stdout)
        out = subprocess.run(
            ["bash", "-c", 'eval "$1"; printf "%s" "$CI_IMAGE_BASES"', "_",
             r.stdout], capture_output=True, text=True)
        self.assertEqual(out.stdout, "ubuntu:24.04 ubuntu:26.10")

    def _boot_bench(self, gcc: str = "gcc-16") -> None:
        (self.root / "bootstrap.toml").write_text(
            self.BOOT.replace("'gcc-16'", f"'{gcc}'"))


if __name__ == "__main__":
    unittest.main()
