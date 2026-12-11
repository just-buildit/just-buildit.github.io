"""`make setup` is safe to run twice at once, and in any make context (#269).

The companion of ``test_setup_worktree_hook``: same scratch repository and
fake pre-commit, aimed at what that file's single-setup cases cannot reach.

* one lock per hooks directory: six setups at once keep an author's hook,
  a killed holder's lock is replaced, a live holder's is never broken;
* an author's `.legacy` is never overwritten, even by an installer that
  does not take the lock (it is the last line of defense, tested alone);
* a generated `.legacy` is moved aside whether or not `<type>` exists, by
  `setup` and by the install `lint` runs;
* `make -f other.mk setup`, a target-specific variable and command-line
  variables reach the installer, and what an inherited MAKEFLAGS or
  MAKEFILES could use to skip a check does not reach the hook;
* a hooks path git cannot run is refused before anything is touched.

Every guard has a sabotage here that must turn its test red. Stdlib only.
"""

from __future__ import annotations

import os
import pathlib
import shutil
import signal
import subprocess
import sys
import time
import unittest

from tests.test_setup_worktree_hook import (
    FIXED,
    MAKEFILE,
    _Displaced,
    _git,
    _line,
    _tree,
)

#: Sabotages of the lock and of the no-overwrite link, each of which must be
#: caught by the test named beside it.
SABOTAGES = {
    "keeps_makefiles": (
        "unset MFLAGS GNUMAKEFLAGS MAKEOVERRIDES MAKEFILES\n",
        "unset MFLAGS GNUMAKEFLAGS MAKEOVERRIDES\n",
    ),
    "no_lock": (
        'if ln "$$tmpd/rec" "$$lock" 2>/dev/null; then\n',
        'if true; then\n            break\n',
    ),
    "breaks_a_live_lock": (
        '        if live "$$cur"; then\n            waited=',
        '        if false; then\n            waited=',
    ),
    "trusts_the_pid_alone": (
        '[ -z "$$ls" ] || [ "$$(started "$$lp")" = "$$ls" ]', "true",
    ),
    "overwrites_legacy": (
        'if [ -L "$$1" ]; then ln -s "$$(readlink "$$1")" "$$2"; '
        'else ln "$$1" "$$2"; fi',
        'cp -RpP "$$1" "$$2"',
    ),
    "removes_any_lock": (
        '    if [ "$$(cat "$$lock" 2>/dev/null)" = "$$rec" ]; then\n'
        '        rm -f "$$lock"',
        '    if true; then\n        rm -f "$$lock"',
    ),
    "stale_top": (
        '[ "$$top" -eq "$$gen" ] && break', "break",
    ),
    "keeps_dead_records": (
        'live "$$(cat "$$f" 2>/dev/null)" || rm -f "$$f"', "true",
    ),
    "keeps_dead_scratch": (
        '    clear_scratch "$$d"\ndone', '    true\ndone',
    ),
    "clears_live_scratch": (
        '[ -n "$$p" ] && ! alive "$$p" || continue',
        '[ -n "$$p" ] || continue',
    ),
    "no_owns_before_moves": (
        'owns || fail "$$lock is no longer this setup\'s; nothing was '
        'changed after this point"', "true",
    ),
    "no_owns_before_install": (
        'owns || fail "$$lock is no longer this setup\'s; $$h is unchanged"',
        "true",
    ),
    "any_type_only_with_its_hook": (
        'present "$$f" && generated "$$f" || continue',
        '[ -e "$${f%.legacy}" ] && present "$$f" && generated "$$f" '
        '|| continue',
    ),
    "unwritable_unchecked": (
        'fail "cannot use $$dir as the hooks directory: it cannot be made '
        'or written (core.hooksPath?)"',
        "true",
    ),
    "no_exec_probe": (
        '    "$$tmpd/probe" 2>/dev/null ||', "    true ||",
    ),
}


class _Locked(_Displaced):
    """Helpers: setups in parallel, a hand-made lock, a shim on PATH."""

    def lock(self) -> pathlib.Path:
        return self.hook(".std-setup.lock.1")

    def start(self, env=None, path=None) -> subprocess.Popen:
        e = dict(env or self.env)
        if path:
            e["PATH"] = path + os.pathsep + e["PATH"]
        return subprocess.Popen(
            ["make", "-s", "--no-print-directory", "-C", str(self.main),
             "setup"],
            env=e, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, stdin=subprocess.DEVNULL,
        )

    def leftovers(self) -> "list[str]":
        """Scratch directories and locks a finished setup left behind."""
        return sorted(
            n for n in os.listdir(self.hook("x").parent)
            if n.startswith(".std-setup")
        )

    def dead_pid(self) -> int:
        p = subprocess.Popen(["true"])
        p.wait()
        return p.pid

    def instant_sleep(self) -> str:
        """A `sleep` that returns at once, so a wait loop spins quickly."""
        d = self.tmp / "instant"
        d.mkdir(exist_ok=True)
        s = d / "sleep"
        s.write_text("#!/bin/sh\nexit 0\n")
        s.chmod(0o755)
        return str(d)

    def race_on_keep(self, other: str) -> str:
        """A `cp` that, as setup copies the author's hook aside, lets
        another installer win: it creates `pre-commit.legacy` first."""
        d = self.tmp / "racer"
        d.mkdir(exist_ok=True)
        c = d / "cp"
        c.write_text(
            '#!/bin/sh\ncase "$*" in\n*/keep.*) printf "%s" \'' + other
            + "' > \"" + str(self.hook("pre-commit.legacy")) + '"; chmod +x "'
            + str(self.hook("pre-commit.legacy")) + '" ;;\nesac\nexec '
            + shutil.which("cp") + ' "$@"\n'
        )
        c.chmod(0o755)
        return str(d)


class SetupTakesTurns(_Locked):
    """Item 1: one lock, a dead holder's replaced, a live one's kept."""

    def test_six_setups_at_once_keep_the_authors_hook(self):
        for rnd in range(12):
            h = self.put("pre-commit", self.AUTHOR)
            for leftover in self.hook("x").parent.glob("pre-commit.*"):
                leftover.unlink()
            procs = [self.start() for _ in range(6)]
            out = [(p.wait(timeout=120), p.stderr.read()) for p in procs]
            self.assertEqual([rc for rc, _ in out], [0] * 6, (rnd, out))
            self.assertEqual(
                self.hook("pre-commit.legacy").read_text(), self.AUTHOR, rnd)
            self.assertEqual(self.leftovers(), [], rnd)
            self.assertTrue(self.checked(self.main) == [], rnd)
            self.assertTrue(h.exists())

    def test_a_killed_holders_lock_is_replaced(self):
        self.setup_in(self.main)
        self.lock().write_text(f"{self.dead_pid()} 123\n")
        r = self.run_setup()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(self.lock().exists())

    def test_a_setup_killed_mid_run_needs_no_cleanup(self):
        # Pause a setup inside its critical section, kill it, run another.
        shim = self.tmp / "pause"
        shim.mkdir()
        cp = shim / "cp"
        cp.write_text(
            '#!/bin/sh\ncase "$*" in */keep.*) : > "$PAUSED"; sleep 600 ;;'
            ' esac\nexec ' + shutil.which("cp") + ' "$@"\n')
        cp.chmod(0o755)
        self.put("pre-commit", self.AUTHOR)
        env = dict(self.env, PAUSED=str(self.tmp / "paused"))
        p = subprocess.Popen(
            ["make", "-s", "--no-print-directory", "-C", str(self.main),
             "setup"],
            env=dict(env, PATH=str(shim) + os.pathsep + env["PATH"]),
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        for _ in range(100):
            if (self.tmp / "paused").exists():
                break
            time.sleep(0.1)
        self.assertTrue((self.tmp / "paused").exists())
        self.assertTrue(self.lock().exists())
        os.killpg(p.pid, signal.SIGKILL)
        p.wait()
        r = self.run_setup()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(
            self.hook("pre-commit.legacy").read_text(), self.AUTHOR)
        self.assertEqual(self.leftovers(), [])

    def test_a_live_holders_lock_is_never_broken(self):
        self.setup_in(self.main)
        holder = subprocess.Popen(["sleep", "600"])
        self.addCleanup(holder.kill)
        record = f"{holder.pid}\n"
        self.lock().write_text(record)
        # waits, so after a while it is still waiting; the lock is intact
        p = self.start()
        time.sleep(2)
        self.assertIsNone(p.poll(), "setup did not wait for a live holder")
        self.assertEqual(self.lock().read_text(), record)
        p.kill()
        p.wait()
        # and a wait that runs out fails, naming the holder, lock intact
        r = self.run_setup(path=self.instant_sleep())
        self.assertNotEqual(r.returncode, 0)
        self.assertIn(str(holder.pid), r.stderr)
        self.assertEqual(self.lock().read_text(), record)

    def test_a_recycled_pid_is_not_a_live_holder(self):
        self.setup_in(self.main)
        holder = subprocess.Popen(["sleep", "600"])
        self.addCleanup(holder.kill)
        self.lock().write_text(f"{holder.pid} 1\n")
        r = self.run_setup(path=self.instant_sleep())
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_a_stale_lock_taken_over_by_six_at_once(self):
        for rnd in range(6):
            self.put("pre-commit", self.AUTHOR)
            for leftover in self.hook("x").parent.glob("pre-commit.*"):
                leftover.unlink()
            self.lock().write_text(f"{self.dead_pid()} 123\n")
            procs = [self.start() for _ in range(6)]
            rcs = [p.wait(timeout=120) for p in procs]
            self.assertEqual(rcs, [0] * 6, rnd)
            self.assertEqual(
                self.hook("pre-commit.legacy").read_text(), self.AUTHOR, rnd)
            self.assertEqual(self.leftovers(), [], rnd)

    def swapped_lock(self):
        """Run setup while another setup's takeover replaces its lock."""
        shim = self.tmp / "swap"
        shim.mkdir()
        theirs = self.hook(".std-setup.lock.1")
        cp = shim / "cp"
        cp.write_text(
            '#!/bin/sh\ncase "$*" in */keep.*) rm -f "' + str(theirs)
            + '"; echo "99999999 7" > "' + str(theirs) + '" ;; esac\nexec '
            + shutil.which("cp") + ' "$@"\n')
        cp.chmod(0o755)
        self.put("pre-commit", self.AUTHOR)
        return self.run_setup(path=str(shim)), theirs

    def test_a_lock_that_is_not_ours_is_not_removed(self):
        # The lock replaced under a running setup: it says so, changes
        # nothing more, and the new owner's record is left in place.
        r, theirs = self.swapped_lock()
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("no longer this setup's", r.stderr)
        self.assertEqual(theirs.read_text(), "99999999 7\n")

    def shim_dir(self, name: str, body: str) -> str:
        d = self.tmp / name
        d.mkdir(exist_ok=True)
        f = d / name
        f.write_text("#!/bin/sh\n" + body)
        f.chmod(0o755)
        return str(d)

    def lock_swapping_git(self) -> str:
        """A `git` that, once setup holds the lock, replaces its record
        with a dead setup's, as a takeover that judged it dead would."""
        lock = self.hook(".std-setup.lock.1")
        return self.shim_dir(
            "git",
            f'L="{lock}"\nif [ -f "$L" ] && [ "$(cat "$L")" != '
            f'"99999999 7" ]; then rm -f "$L"; echo "99999999 7" > "$L"; '
            f'fi\nexec {shutil.which("git")} "$@"\n')

    def test_owns_is_checked_before_the_moves(self):
        stock = "#!/bin/sh\n" + self.STOCK + "exit 1\n"
        self.put("pre-commit.legacy", stock)
        r = self.run_setup(path=self.lock_swapping_git())
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("nothing was changed", r.stderr)
        self.assertEqual(self.aside("pre-commit.legacy"), [])

    def test_owns_is_checked_before_each_install(self):
        r = self.run_setup(path=self.lock_swapping_git())
        self.assertNotEqual(r.returncode, 0)
        self.assertFalse(self.hook("pre-commit").exists())

    def test_no_owns_before_the_moves_is_caught(self):
        self.use(_line(*SABOTAGES["no_owns_before_moves"]))
        stock = "#!/bin/sh\n" + self.STOCK + "exit 1\n"
        self.put("pre-commit.legacy", stock)
        self.run_setup(path=self.lock_swapping_git())
        self.assertNotEqual(self.aside("pre-commit.legacy"), [])

    def test_no_owns_before_an_install_is_caught(self):
        self.use(_line(*SABOTAGES["no_owns_before_install"]))
        self.run_setup(path=self.lock_swapping_git())
        self.assertTrue(self.hook("pre-commit").exists())

    def higher_after_link(self):
        """A live holder at number 2 appears just as setup links number 1:
        its scan was stale. Returns (holder, shim path with instant sleep)."""
        holder = subprocess.Popen(["sleep", "600"])
        self.addCleanup(holder.kill)
        two = self.hook(".std-setup.lock.2")
        ln = self.shim_dir(
            "ln",
            f'case "$*" in *.std-setup.lock.1) echo {holder.pid} > "{two}" '
            f';; esac\nexec {shutil.which("ln")} "$@"\n')
        return holder, ln + os.pathsep + self.instant_sleep()

    def test_a_higher_number_after_the_link_wins(self):
        holder, path = self.higher_after_link()
        r = self.run_setup(path=path)
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn(str(holder.pid), r.stderr)
        self.assertFalse(self.lock().exists(), "our own record was kept")
        self.assertFalse(self.hook("pre-commit").exists())

    def test_a_stale_top_is_caught(self):
        self.use(_line(*SABOTAGES["stale_top"]))
        _, path = self.higher_after_link()
        r = self.run_setup(path=path)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_dead_records_and_scratch_are_cleared_live_ones_kept(self):
        self.setup_in(self.main)
        hooks = self.hook("x").parent
        dead = self.dead_pid()
        (hooks / ".std-setup.lock.1").write_text(f"{dead} 1\n")
        gone = hooks / f".std-setup.{dead}"
        gone.mkdir()
        (gone / "pid").write_text(f"{dead}\n")
        (gone / "rec").write_text("x\n")
        holder = subprocess.Popen(["sleep", "600"])
        self.addCleanup(holder.kill)
        kept = hooks / f".std-setup.{holder.pid}"
        kept.mkdir()
        (kept / "pid").write_text(f"{holder.pid}\n")
        r = self.run_setup()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.leftovers(), [kept.name])

    def liveness_cleanup(self):
        self.setup_in(self.main)
        hooks = self.hook("x").parent
        dead = self.dead_pid()
        (hooks / ".std-setup.lock.1").write_text(f"{dead} 1\n")
        gone = hooks / f".std-setup.{dead}"
        gone.mkdir()
        (gone / "pid").write_text(f"{dead}\n")
        holder = subprocess.Popen(["sleep", "600"])
        self.addCleanup(holder.kill)
        kept = hooks / f".std-setup.{holder.pid}"
        kept.mkdir()
        (kept / "pid").write_text(f"{holder.pid}\n")
        self.run_setup()
        return hooks, gone, kept

    def test_keeping_dead_records_is_caught(self):
        self.use(_line(*SABOTAGES["keeps_dead_records"]))
        hooks, _, _ = self.liveness_cleanup()
        self.assertTrue((hooks / ".std-setup.lock.1").exists())

    def test_keeping_dead_scratch_is_caught(self):
        self.use(_line(*SABOTAGES["keeps_dead_scratch"]))
        _, gone, _ = self.liveness_cleanup()
        self.assertTrue(gone.exists())

    def test_clearing_a_live_scratch_is_caught(self):
        self.use(_line(*SABOTAGES["clears_live_scratch"]))
        _, _, kept = self.liveness_cleanup()
        self.assertFalse(kept.exists())

    def test_a_second_installer_without_the_lock_cannot_take_legacy(self):
        """The link that never overwrites: the author's only copy survives
        an installer that did not take the lock (an older standard.mk)."""
        self.put("pre-commit", self.AUTHOR)
        r = self.run_setup(path=self.race_on_keep("# theirs\n"))
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertEqual(
            self.hook("pre-commit.legacy").read_text(), "# theirs\n")
        self.assertEqual(self.hook("pre-commit").read_text(), self.AUTHOR)

    def test_without_the_lock_a_second_setup_is_caught(self):
        self.use(_line(*SABOTAGES["no_lock"]))
        self.put("pre-commit", self.AUTHOR)
        procs = [self.start() for _ in range(6)]
        rcs = [p.wait(timeout=120) for p in procs]
        self.assertTrue(any(rcs), rcs)

    def test_a_live_lock_broken_is_caught(self):
        self.use(_line(*SABOTAGES["breaks_a_live_lock"]))
        self.setup_in(self.main)
        holder = subprocess.Popen(["sleep", "600"])
        self.addCleanup(holder.kill)
        self.lock().write_text(f"{holder.pid}\n")
        p = self.start()
        time.sleep(2)
        done = p.poll() is not None
        p.kill()
        p.wait()
        self.assertTrue(done, "a live holder's lock was not broken")

    def test_trusting_the_pid_alone_is_caught(self):
        self.use(_line(*SABOTAGES["trusts_the_pid_alone"]))
        self.setup_in(self.main)
        holder = subprocess.Popen(["sleep", "600"])
        self.addCleanup(holder.kill)
        self.lock().write_text(f"{holder.pid} 1\n")
        r = self.run_setup(path=self.instant_sleep())
        self.assertNotEqual(r.returncode, 0)

    def test_overwriting_legacy_is_caught(self):
        self.use(_line(*SABOTAGES["overwrites_legacy"]))
        self.put("pre-commit", self.AUTHOR)
        self.run_setup(path=self.race_on_keep("# theirs\n"))
        self.assertNotEqual(
            self.hook("pre-commit.legacy").read_text(), "# theirs\n")

    def test_removing_a_lock_that_is_not_ours_is_caught(self):
        self.use(_line(*SABOTAGES["removes_any_lock"]))
        _, theirs = self.swapped_lock()
        self.assertFalse(theirs.exists(), "setup removed their lock")


class GeneratedLegacyWithoutItsHook(_Locked):
    """Item 2: B3, through `setup` and through the install `lint` runs."""

    STOCK_HOOK = "#!/bin/sh\n" + _Displaced.STOCK + "exit 1\n"

    def test_setup_moves_it_aside_when_the_type_is_missing(self):
        self.put("pre-commit.legacy", self.STOCK_HOOK)
        r = self.run_setup()
        self.assertEqual(r.returncode, 0, r.stderr)
        kept = [f.read_text() for f in self.aside("pre-commit.legacy")]
        self.assertEqual(kept, [self.STOCK_HOOK])
        self.assertEqual(self.checked(self.main), [])

    def test_lint_runs_the_same_install(self):
        self.put("pre-commit.legacy", self.STOCK_HOOK)
        r = subprocess.run(
            ["make", "-s", "--no-print-directory", "-C", str(self.main),
             ".std-lint-hook"],
            env=self.env, capture_output=True, text=True, timeout=120,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(
            [f.read_text() for f in self.aside("pre-commit.legacy")],
            [self.STOCK_HOOK])
        self.assertEqual(self.checked(self.main), [])

    def test_lint_depends_on_it(self):
        r = subprocess.run(
            ["make", "-pqn", "-C", str(self.main), "lint"],
            env=self.env, capture_output=True, text=True, timeout=120,
        )
        lines = [ln for ln in r.stdout.splitlines()
                 if ln.startswith("lint:")]
        self.assertTrue(any(".std-lint-hook" in ln for ln in lines), lines)

    def test_a_type_needed_to_move_it_is_caught(self):
        self.use(_line(*SABOTAGES["any_type_only_with_its_hook"]))
        self.put("pre-commit.legacy", self.STOCK_HOOK)
        self.run_setup()
        self.assertEqual(self.aside("pre-commit.legacy"), [])


class HeaderRuleIsOneRule(_Locked):
    """Item 3: the hook's early exit reads the installer's header rule."""

    def hook_exits(self, beside: str) -> bool:
        """Is the checks' `.legacy` exit taken, with ``beside`` as the hook
        next to the `.legacy` copy?"""
        self.setup_in(self.main)
        legacy = self.put("pre-commit.legacy", self.hook("pre-commit")
                          .read_text())
        self.put("pre-commit", beside)
        env = dict(self.env, PRE_COMMIT_RUNNING_LEGACY="1")
        r = subprocess.run([str(legacy)], env=env, cwd=self.main,
                           capture_output=True, text=True, timeout=60)
        return r.returncode == 0

    def test_a_comment_that_mentions_the_header_is_not_pre_commit(self):
        self.assertFalse(self.hook_exits(
            "#!/bin/sh\n# see: # File generated by pre-commit: "
            "https://pre-commit.com\nexec true\n"))

    def test_the_real_header_is_pre_commit(self):
        self.assertTrue(self.hook_exits("#!/bin/sh\n" + self.STOCK))

    def test_a_crlf_header_is_pre_commit(self):
        self.assertTrue(self.hook_exits(
            "#!/bin/sh\r\n" + self.STOCK[:-1] + "\r\n"))

    def test_an_empty_hook_is_generated(self):
        self.assertTrue(self.hook_exits(""))


class MakeContext(_Locked):
    """Item 4: setup keeps working in every way make can be invoked."""

    def make(self, *args, env=None, makefile=None):
        cmd = ["make", "-s", "--no-print-directory", "-C", str(self.main)]
        if makefile:
            cmd += ["-f", makefile]
        return subprocess.run(
            cmd + list(args), env=env or self.env, capture_output=True,
            text=True, timeout=120, stdin=subprocess.DEVNULL,
        )

    def broken_python(self) -> None:
        """PRE_COMMIT_PYTHON `false` in the Makefile: types cannot be read
        unless something later says otherwise."""
        (self.main / "Makefile").write_text(
            MAKEFILE.replace(
                "PRE_COMMIT_PYTHON = PYTHONPATH=$(STUB_DIR) python3",
                "PRE_COMMIT_PYTHON = false"),
            "utf-8")

    def test_dash_f_another_makefile(self):
        shutil.copy(self.main / "Makefile", self.main / "other.mk")
        (self.main / "Makefile").write_text("all:\n\t@true\n")
        r = self.make("setup", makefile="other.mk")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("pre-commit", self.hooks())

    def test_a_target_specific_variable_reaches_the_installer(self):
        self.broken_python()
        (self.main / "Makefile").write_text(
            (self.main / "Makefile").read_text()
            + "setup: PRE_COMMIT_PYTHON = PYTHONPATH=$(STUB_DIR) python3\n",
            "utf-8")
        r = self.make("setup")
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_a_command_line_variable_reaches_the_installer(self):
        self.broken_python()
        r = self.make(
            "setup",
            f"PRE_COMMIT_PYTHON=PYTHONPATH={self.env['STUB_DIR']} python3")
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_makefiles_cannot_skip_a_check(self):
        self.setup_in(self.main)
        evil = self.tmp / "evil.mk"
        evil.write_text(".IGNORE:\n")
        env = dict(self.env, MAKEFILES=str(evil))
        self.env = env
        self.assertTrue(self.blocked(self.main))

    def test_keeping_makefiles_is_caught(self):
        self.use(_line(*SABOTAGES["keeps_makefiles"]))
        self.setup_in(self.main)
        evil = self.tmp / "evil.mk"
        evil.write_text(".IGNORE:\n")
        self.env["MAKEFILES"] = str(evil)
        self.assertFalse(self.blocked(self.main), "MAKEFILES skipped nothing")

    def test_a_variable_on_the_command_line_reaches_the_checks(self):
        self.setup_in(self.main)
        (self.main / "Makefile").write_text(
            (self.main / "Makefile").read_text()
            + "pre-commit-hook-impl: PRE_COMMIT_PYTHON ?= none\n", "utf-8")
        # the hook is run by git with MAKEFLAGS from the caller: a variable
        # there is kept, its flags are not
        env = dict(self.env, MAKEFLAGS="i -- FAIL_CHECKS=1")
        self.env = env
        rc, _, _ = self.commit(self.main)
        self.assertNotEqual(rc, 0, "i skipped the failing check")


class HooksPathGitCannotRun(_Locked):
    """Item 6: refused with a message, before anything is touched."""

    def refuse(self, path: str, needle: str) -> None:
        _git(self.main, "config", "core.hooksPath", path, env=self.env)
        before = _tree(self.main)
        try:
            r = subprocess.run(
                ["make", "-s", "--no-print-directory", "-C", str(self.main),
                 "setup"],
                env=self.env, capture_output=True, text=True, timeout=30,
                stdin=subprocess.DEVNULL)
        except subprocess.TimeoutExpired:
            self.fail(f"setup hung on core.hooksPath={path}")
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn(needle, r.stderr)
        self.assertEqual(_tree(self.main), before)

    def test_dev_null(self):
        self.refuse("/dev/null", "hooks directory")

    def test_a_regular_file(self):
        (self.main / "afile").write_text("x")
        self.refuse(str(self.main / "afile"), "hooks directory")

    def test_a_path_that_cannot_be_made(self):
        (self.main / "afile").write_text("x")
        self.refuse(str(self.main / "afile" / "hooks"), "hooks directory")

    def test_a_directory_that_cannot_be_written(self):
        d = self.tmp / "ro"
        d.mkdir()
        d.chmod(0o555)
        self.addCleanup(d.chmod, 0o755)
        self.refuse(str(d), "hooks directory")

    def test_a_relative_path_with_an_equals_sign_does_not_hang(self):
        _git(self.main, "config", "core.hooksPath", "x=y", env=self.env)
        r = self.run_setup()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue((self.main / "x=y" / "pre-commit").exists())

    def noexec(self, std: "str | None" = None):
        """setup run where the hooks directory cannot run a program.

        In a private mount namespace (no privilege needed) the directory is
        a noexec tmpfs, as it really is on such a mount. Where the namespace
        cannot be made (a locked-down CI runner), a `chmod` that leaves the
        probe unexecutable stands in: the exec fails the same way.
        """
        if std is not None:
            self.use(std)
        d = self.tmp / "noexec"
        d.mkdir(exist_ok=True)
        _git(self.main, "config", "core.hooksPath", str(d), env=self.env)
        r = subprocess.run(
            ["unshare", "-Urm", "sh", "-c",
             'mount -t tmpfs -o noexec tmpfs "$0" && exec make -s '
             '--no-print-directory -C "$1" setup', str(d), str(self.main)],
            env=self.env, capture_output=True, text=True, timeout=30,
            stdin=subprocess.DEVNULL)
        if not r.stderr.startswith("unshare:"):
            return r
        d = self.tmp / "nochmod"
        d.mkdir(exist_ok=True)
        c = d / "chmod"
        c.write_text('#!/bin/sh\ncase "$*" in */probe*) exit 0 ;; esac\n'
                     'exec ' + shutil.which("chmod") + ' "$@"\n')
        c.chmod(0o755)
        return self.run_setup(path=str(d))

    def test_a_mount_that_forbids_execution(self):
        r = self.noexec()
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn("forbids execution", r.stderr)

    def test_not_probing_execution_is_caught(self):
        r = self.noexec(_line(*SABOTAGES["no_exec_probe"]))
        self.assertNotIn("forbids execution", r.stderr)

    def test_not_checking_the_directory_is_caught(self):
        self.use(_line(*SABOTAGES["unwritable_unchecked"]))
        _git(self.main, "config", "core.hooksPath", "/dev/null",
             env=self.env)
        r = self.run_setup()
        self.assertNotIn("hooks directory", r.stderr)


class WhatCannotBeRunIsNotLost(_Locked):
    """Item 6: what actually blocks a commit when kept as `.legacy`."""

    def kept(self, body: bytes, mode: int = 0o755) -> "list[str]":
        h = self.hook("pre-commit")
        h.parent.mkdir(exist_ok=True)
        h.write_bytes(body)
        h.chmod(mode)
        r = self.run_setup()
        if r.returncode:
            return [f"setup failed: {r.stderr.strip()}"]
        names = sorted(n for n in os.listdir(h.parent)
                       if n.startswith("pre-commit.") and "sample" not in n)
        return names

    def test_no_shebang_is_kept_where_nothing_runs_it(self):
        names = self.kept(b"echo hi\n")
        self.assertNotIn("pre-commit.legacy", names)
        self.assertEqual(
            [self.hook(n).read_bytes() for n in names], [b"echo hi\n"])
        self.assertEqual(self.checked(self.main), [])

    def test_a_non_executable_hook_is_kept_and_does_not_block(self):
        names = self.kept(b"#!/bin/sh\nexit 1\n", 0o644)
        self.assertEqual(names, ["pre-commit.legacy"])
        self.assertEqual(self.checked(self.main), [])

    def test_a_crlf_shebang_hook_is_kept_and_reported(self):
        # git itself cannot run a CRLF shebang; it was failing before setup
        body = b"#!/bin/sh\r\nexit 0\r\n"
        names = self.kept(body)
        self.assertEqual(
            [self.hook(n).read_bytes() for n in names], [body])

    def test_a_binary_is_kept_byte_for_byte(self):
        body = b"\x7fELF\x02\x01\x01" + bytes(64)
        names = self.kept(body)
        self.assertEqual(
            [self.hook(n).read_bytes() for n in names], [body])

    def test_switching_between_setup_versions_piles_nothing_up(self):
        self.put("pre-commit", self.AUTHOR)
        self.setup_in(self.main)
        old = self.hook("pre-commit").read_text()
        for _ in range(4):
            self.put("pre-commit", old + "# edited\n")
            self.setup_in(self.main)
            self.put("pre-commit", old + "# edited\n")
            self.setup_in(self.main)
        self.assertLessEqual(len(self.aside("pre-commit")), 1)


if __name__ == "__main__":
    unittest.main()
