#!/bin/bash
# ############################################################################
# EXECUTABLE: setup-system.sh                                                #
# PACKAGE: just-runit                                                       #
# ############################################################################
# One command to take a freshly installed machine to a working one: system   #
# packages, shell configuration, ssh, git defaults, and dev tooling. Every   #
# step is idempotent — re-running it is how you upgrade, not a mistake.      #
# ############################################################################
set -euo pipefail
IFS=$'\n\t'

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Pages CDN mirror of src/just_runit/ — used only when a sibling asset is
# missing, i.e. when this script was fetched standalone by jrx.
_JBS_BASE="${JRX_JBS_BASE:-${JB_JBS_BASE:-https://just-buildit.github.io/jbs}}"

# Order matters: packages first (later steps want git, curl and ssh), shell
# before ssh (the agent lives in the shell config), tools and pwsh before
# claude. pwsh comes after deps because it downloads with curl and unpacks
# with tar, both of which the deps step is what puts on a bare machine.
# The array is the one declaration. The string is derived from it, for
# messages only: matching a step against a space-joined string accepts
# 'sshd git' as one step, because the two are adjacent in it (#196).
_STEPS_ALL=(deps gh certs folders shell ssh sshd git tools pwsh claude)
_STEPS_ALL_STR="$(
	IFS=' '
	printf '%s' "${_STEPS_ALL[*]}"
)"

# Steps that run only when named with -s or in bootstrap.toml. sshd opens a
# listening port on the machine, and certs widens what the machine trusts,
# with sudo: neither is something a default run gets to decide on the
# user's behalf. Except sshd on native Windows (#190), where reachability
# from boot is the reason the box is being set up: there it is a default
# step (key-only, the firewall scoped by --sshd-allow). The step list is
# resolved under Main, which drops it from this list there.
_STEPS_OPT_IN_STR="certs sshd"

# A machine file is a bootstrap.toml (just-runit#2): setup-system's settings
# under [tools.setup-system], the table a repo's bootstrap.toml already uses
# for steps, and packages as ordinary [GROUP.PM] groups that install-deps
# installs. What setup-system's own tables may hold, "TABLE KEY KIND" with
# KIND string or array, is THE declaration: the loader validates against it,
# --init writes from it, and setup-system.ps1 holds the same rows, compared
# by a test. `*` as a KEY is any key. A key not matched is refused by name,
# and so is a table bootstrap.toml has no place for: a typo must never
# quietly mean "the default".
_MACHINE_KEYS=(
	"tools.setup-system source string"
	"tools.setup-system steps array"
	"tools.setup-system skip array"
	"tools.setup-system key_name string"
	"tools.setup-system github_user string"
	"tools.setup-system sshd_allow string"
	"tools.setup-system.git * string"
)

# The git step's defaults, "KEY|VALUE": set only where the user has none.
# A machine file's [git] replaces a value here or adds a key. core.editor is
# resolved when the step runs, from $EDITOR.
_GIT_DEFAULTS=(
	"init.defaultBranch|main"
	"pull.rebase|true"
	"rebase.autoStash|true"
	"push.default|simple"
	"push.autoSetupRemote|true"
	"fetch.prune|true"
	"diff.colorMoved|zebra"
	"color.ui|auto"
	"core.editor|"
)

DRY_RUN=0
VERBOSE=0
ASSUME_YES=0
STEPS_STR=""
STEPS_EXPLICIT=0
SKIP_STR=""
PREFIX="${JRX_CONFIG_DIR:-${JB_CONFIG_DIR:-${XDG_CONFIG_HOME:-${HOME}/.config}/just-runit}}"
# The default PREFIX up to 0.25; step_shell moves it over (_old_config_copy).
_OLD_PREFIX="${XDG_CONFIG_HOME:-${HOME}/.config}/just-bashit"
KEY_NAME=""
SSHD_GITHUB_USER=""
SSHD_ALLOW=""
TEMPLATE=""
TEMPLATE_PATH="-"
OS_UPGRADE_NOPASS=0
# The machine file named on the command line (a path or a URL), and what
# --init writes ("-" for stdout).
MACHINE_FILE=""
INIT_PATH=""
# What a machine file set; the M_*_SET flags tell an empty value from none.
# M_GROUPS is 1 when it declares package groups for install-deps.
M_STEPS="" M_STEPS_SET=0 M_SKIP="" M_SKIP_SET=0
M_GIT=()
M_GROUPS=0

read -r -d '' HELP <<-'EOF' || true
	Usage: setup-system.sh [OPTIONS] [MACHINE.toml]

	  Configure a fresh machine. Runs every step below unless told otherwise,
	  and every step is safe to re-run — nothing is duplicated or clobbered.

	Steps:
	  deps    Install a baseline toolchain (C compiler, make, cmake,
	          pkg-config, git, curl, ssh, and gpg and age for
	          just-runit secret), then the packages of any
	          bootstrap.toml in the current directory (delegates to
	          install-deps).
	  gh      Install the GitHub CLI from its release on GitHub, pinned and
	          SHA-256-verified against a digest pinned in this script, into
	          ~/.local/bin, when no gh is on PATH.
	          Native Windows is setup-system.ps1, which has no gh step: gh
	          is in its baseline winget list.
	  certs   WSL only, and only when asked for (-s certs): install
	          Windows' trusted root certificates into the distro trust
	          store beside its Mozilla bundle, one file per root, and
	          remove any Windows no longer trusts.
	  folders Native Windows: move Documents, Desktop, Pictures, Music
	          and Videos back from OneDrive to the local profile, and
	          point Windows there (HKCU, no UAC). Online-only files stay
	          on OneDrive. While OneDrive runs or a policy would redirect
	          them again, nothing moves; PowerShell gets jrx from the
	          local profile instead. -x folders leaves them alone.
	  shell  Install the opinionated bash configuration to
	          ~/.config/just-runit/{bashrc,profile}.sh and add one source
	          line to ~/.bashrc and ~/.profile. Your files stay yours.
	  ssh     Ensure ~/.ssh permissions and an ed25519 key named after this
	          host; print the public key to register with GitHub.
	  sshd    On macOS (only when asked for, -s sshd): turn on Remote
	          Login, add github.com/<user>.keys to ~/.ssh/authorized_keys
	          and turn password login off, when a key is there to log in
	          with. From WSL (only when asked for, -s sshd): run Windows'
	          OpenSSH server as a boot-time service -- key-only, keys
	          from github.com/<user>.keys (re-read every 4 h by a task),
	          pwsh.exe as the login shell -- so the machine is reachable
	          over ssh even when WSL is not running. A task as the user
	          keeps the WSL distro running from boot. Raises one UAC
	          prompt on the Windows desktop. Native Windows is
	          setup-system.ps1 (PowerShell, no bash).
	  git     Set global git defaults that are not already set. An unset
	          user.name / user.email comes from GIT_AUTHOR_NAME /
	          GIT_AUTHOR_EMAIL, else is asked for at a terminal.
	  tools   Install uv if missing; install pre-commit hooks when the
	          current directory is a repo with .pre-commit-config.yaml.
	  pwsh    Install PowerShell 7 and the PSScriptAnalyzer module, so
	          .ps1 files can be linted here. Linux and macOS only.
	  claude  Install Claude Code if the claude command is missing.

	Options:
	  -h / --help                Show this message and exit.
	  -n / --dry-run             Print what would happen; change nothing.
	  -v / --verbose             Print extra detail.
	  -y / --yes                 Never prompt. Generates the ssh key with an
	                             EMPTY passphrase — see the docs first. On
	                             Windows, never raises a UAC prompt: a step
	                             that needs admin runs in an admin shell or
	                             over the admin ssh channel, else is skipped.
	  -s / --steps STEPS         Comma-separated steps to run (overrides the
	                             default set), e.g. -s shell,ssh
	  -x / --skip STEPS          Comma-separated steps to leave out.
	       --prefix DIR          Config directory to install into
	                             (default: ~/.config/just-runit).
	       --key-name NAME       ssh key filename (default: this hostname).
	       --github-user NAME    sshd: authorize github.com/NAME.keys
	                             (default: the account gh is signed in to).
	       --sshd-allow ADDRS    sshd: comma-separated addresses the
	                             firewall admits to port 22, e.g.
	                             100.64.0.0/10,fd7a:115c:a1e0::/48 for a
	                             Tailscale tailnet only, or any. Omitted,
	                             an existing rule keeps its addresses and
	                             a new one admits any. Windows only.
	       --os-upgrade-no-pass  Also let this user upgrade the OS packages
	                             with no password, and nothing else: writes
	                             a root-owned /usr/local/sbin/jrx-os-upgrade
	                             (no arguments, never reboots) and a sudoers
	                             rule for exactly that. For unattended
	                             upgrades (sudo -n jrx-os-upgrade). Linux.
	       --template [PATH]     Write the bashrc template to PATH (or stdout).
	       --template-profile [PATH]
	                             Write the profile template to PATH (or stdout).
	                             A .ps1 PATH, or stdout when called from
	                             PowerShell, gets profile-template.ps1.

	       --init [PATH]         Write a machine file holding today's
	                             defaults to PATH (or stdout), to edit.

	Machine file: MACHINE.toml (a path or a URL), else
	${XDG_CONFIG_HOME:-~/.config}/just-runit/setup.toml when it exists.
	It is a bootstrap.toml: settings under [tools.setup-system] (steps,
	skip, key_name, github_user, sshd_allow), git defaults under
	[tools.setup-system.git], and package groups the deps step installs.
	A flag beats the file, and the file beats the defaults. An empty file
	changes nothing; an unknown table or key is refused.

	Default steps: all of them except certs and sshd; on native Windows,
	all but certs. A repo can also restrict the default set: steps = [...]
	under [tools.setup-system] in its bootstrap.toml (the machine file and
	-s both win over it).

	Examples:
	  setup-system.sh --dry-run           # see the whole plan, touch nothing
	  setup-system.sh -s shell            # just the bash configuration
	  setup-system.sh -x claude,deps      # everything except those two
EOF

# ---------------------------------------------------------------------------
# Argument parsing — manual loop to support both short and long options.
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
	case "$1" in
	-h | --help)
		echo "${HELP}"
		exit 0
		;;
	-n | --dry-run)
		DRY_RUN=1
		shift
		;;
	-v | --verbose)
		VERBOSE=1
		shift
		;;
	-y | --yes)
		ASSUME_YES=1
		shift
		;;
	-s | --steps)
		STEPS_STR="${2:?Option $1 requires an argument.}"
		STEPS_EXPLICIT=1
		shift 2
		;;
	-x | --skip)
		SKIP_STR="${2:?Option $1 requires an argument.}"
		shift 2
		;;
	--prefix)
		PREFIX="${2:?Option $1 requires an argument.}"
		shift 2
		;;
	--key-name)
		KEY_NAME="${2:?Option $1 requires an argument.}"
		shift 2
		;;
	--github-user)
		SSHD_GITHUB_USER="${2:?Option $1 requires an argument.}"
		shift 2
		;;
	--sshd-allow)
		SSHD_ALLOW="${2:?Option $1 requires an argument.}"
		shift 2
		;;
	--os-upgrade-no-pass)
		OS_UPGRADE_NOPASS=1
		shift
		;;
	--template | --template-profile)
		case "$1" in
		--template) TEMPLATE="bashrc-template.sh" ;;
		*) TEMPLATE="profile-template.sh" ;;
		esac
		if [[ $# -gt 1 && "${2}" != -* ]]; then
			TEMPLATE_PATH="${2}"
			shift 2
		else
			TEMPLATE_PATH="-"
			shift
		fi
		;;
	--init)
		if [[ $# -gt 1 && "${2}" != -* ]]; then
			INIT_PATH="${2}"
			shift 2
		else
			INIT_PATH="-"
			shift
		fi
		;;
	--)
		# End of options (gh-248): at most the machine file may follow.
		shift
		if [[ $# -gt 1 || (-n ${MACHINE_FILE} && $# -gt 0) ]]; then
			echo "Unexpected argument: ${!#}" >&2
			echo "${HELP}" >&2
			exit 1
		fi
		[[ $# -eq 1 ]] && MACHINE_FILE="$1" && shift
		;;
	-*)
		echo "Invalid option: $1" >&2
		echo "${HELP}" >&2
		exit 1
		;;
	*)
		if [[ -n ${MACHINE_FILE} ]]; then
			echo "Unexpected argument: $1 (one machine file only)" >&2
			exit 1
		fi
		MACHINE_FILE="$1"
		shift
		;;
	esac
done

# ---------------------------------------------------------------------------
# Output helpers. Progress goes to stdout; only trouble goes to stderr.
# ---------------------------------------------------------------------------
_say() { printf '%s\n' "$*"; }
_head() { printf '\n==> %s\n' "$*"; }
_info() { printf '    %s\n' "$*"; }
_warn() { printf '    warning: %s\n' "$*" >&2; }
_log() { [[ ${VERBOSE} -eq 1 ]] && printf '    %s\n' "$*" >&2 || true; }

# Records one "step: outcome" line per step for the closing summary.
_RESULTS=()
_result() { _RESULTS+=("$1"); }

# ---------------------------------------------------------------------------
# _run CMD... — execute, or print the command when --dry-run is set.
# ---------------------------------------------------------------------------
_run() {
	if [[ ${DRY_RUN} -eq 1 ]]; then
		(
			IFS=' '
			printf '    would run: %s\n' "$*"
		)
		return 0
	fi
	"$@"
}

# ---------------------------------------------------------------------------
# _have CMD — is CMD on PATH?
# ---------------------------------------------------------------------------
_have() { command -v "$1" >/dev/null 2>&1; }

# ---------------------------------------------------------------------------
# _sudo_init — the privilege prefix, derived the same way install-deps
# derives its own: nothing when already root, sudo when it exists, and bare
# otherwise so the failure comes from the command that actually needed root.
#
# An ARRAY, because IFS is newline+tab here: an empty string variable would
# expand to one empty argument rather than to nothing.
# ---------------------------------------------------------------------------
_SUDO=()
_sudo_init() {
	if [[ $(id -u) -ne 0 ]] && _have sudo; then
		_SUDO=(sudo)
	fi
}

# _priv CMD... — _run with that prefix in front, so --dry-run prints
# exactly the command a real run would execute, sudo included.
_priv() {
	_run "${_SUDO[@]+"${_SUDO[@]}"}" "$@"
}

# ---------------------------------------------------------------------------
# _asset NAME — path to a readable copy of a sibling file, fetching it from
# the Pages CDN when this script is running standalone from jrx's cache.
#
# The download lands next to this script whenever that directory is writable
# (it is, inside the cache) so the asset's own siblings resolve too.
# ---------------------------------------------------------------------------
# Retry flags the curl at hand understands. `--retry-all-errors` needs curl
# >= 7.71; RHEL/Oracle/Rocky/Alma 8 ship 7.61, where the unknown flag aborts
# the fetch. `--retry`/`--retry-connrefused` still ride out throttling there;
# the all-errors flag is added only where supported. Probed once. (Kept in sync
# with just-runit's copy — both fetch from the same Pages CDN.)
#
# Populated as an ARRAY, not a space-joined string: this file runs under the
# strict `IFS=$'\n\t'` set at the top, so an unquoted `$(...)` of a
# space-separated string would NOT word-split — curl would see the whole
# "--retry 3 --retry-connrefused ..." as one bogus option and abort every
# fetch. `"${_CURL_RETRY_OPTS[@]}"` expands to distinct args regardless of IFS.
_curl_retry_opts_init() {
	if [[ -z ${_CURL_RETRY_OPTS+x} ]]; then
		_CURL_RETRY_OPTS=(--retry 3 --retry-connrefused)
		if curl --retry-all-errors --help >/dev/null 2>&1; then
			_CURL_RETRY_OPTS+=(--retry-all-errors)
		fi
	fi
}

# _curl_tls_init -- the TLS options every curl fetch passes, in _CURL_TLS:
# --ssl-revoke-best-effort on a Schannel curl (Git for Windows), so an
# unreachable OCSP/CRL endpoint is not a failed install. A COPY of pkg.sh's,
# which is canonical and says why; _asset below fetches pkg.sh, so it runs
# before pkg.sh is sourced.
# test/curl-tls.bats holds this body byte-identical to it.
_curl_tls_init() {
	local v=''
	if [[ -n ${_CURL_TLS_SET-} ]]; then
		return 0
	fi
	_CURL_TLS_SET=1
	read -r v < <(curl -V 2>/dev/null) || :
	if [[ ${v} =~ Schannel ]]; then
		_CURL_TLS+=(--ssl-revoke-best-effort)
	fi
}

# _asset_stale NAME -- is the sibling NAME an out-of-date download?
#
# jrx refetches this script and the libraries on its list as their hour in
# the cache runs out, and writes a .meta beside each. A file _asset itself
# put there has no .meta, so nothing refreshed it: a box kept the
# windows-sshd.ps1 of its first run, and every later run said "ok" without
# the scheduled tasks added since. So, in jrx's cache (this script has a
# .meta), a file without one that is older than this script is fetched again.
# A checkout has no .meta files, and is never touched.
_asset_stale() {
	local file="${_SCRIPT_DIR}/$1"
	[[ -e "${_SCRIPT_DIR}/setup-system.meta" && ! -e "${file%.*}.meta" ]] &&
		[[ ${file} -ot "${_SCRIPT_DIR}/setup-system.sh" ]]
}

_asset() {
	local name="$1" dest
	if [[ -r "${_SCRIPT_DIR}/${name}" ]] && ! _asset_stale "${name}"; then
		printf '%s\n' "${_SCRIPT_DIR}/${name}"
		return 0
	fi
	if [[ -w ${_SCRIPT_DIR} ]]; then
		dest="${_SCRIPT_DIR}/${name}"
	else
		dest="$(mktemp "${TMPDIR:-/tmp}/jb-${name}.XXXXXX")"
	fi
	_log "fetching ${_JBS_BASE}/${name}"
	_curl_retry_opts_init
	_curl_tls_init
	if ! curl -sSL --max-redirs 0 --fail "${_CURL_RETRY_OPTS[@]}" --connect-timeout 30 \
		"${_CURL_TLS[@]+"${_CURL_TLS[@]}"}" -o "${dest}" "${_JBS_BASE}/${name}"; then
		rm -f "${dest}"
		echo "error: cannot obtain ${name} (no sibling copy, fetch failed)" >&2
		return 1
	fi
	printf '%s\n' "${dest}"
}

# The libraries this script sources, loaded through _asset: the sibling copy
# when there is one (a checkout, or jrx's co-fetch), else fetched from the
# mirror beside this script. A jrx install carries its own list of libraries
# to co-fetch and nothing updates it, so one older than a library -- windows.sh
# against a 0.4.1 jrx, measured on a Windows machine -- would otherwise die here on a
# missing file (#75).
for _lib in toml.sh file.sh windows.sh jbx-shell.sh pkg.sh; do
	_lib_path="$(_asset "${_lib}")" || exit 1
	# shellcheck source=/dev/null
	source "${_lib_path}"
done
unset _lib _lib_path

# ---------------------------------------------------------------------------
# _RELOAD — why the shell that ran this is out of date, if it is. The closing
# "open a new shell" hint is printed only with a reason: it used to be
# printed after every run, `-s ssh` included, which changes nothing a running
# shell reads. Set by the two helpers below when they change (or, dry run,
# would change) a file the shell sources at startup, and at the end when a
# tool landed in ~/.local/bin while that is not on the caller's PATH.
# ---------------------------------------------------------------------------
_RELOAD=()
_reload_because() {
	local why="$1" r
	for r in "${_RELOAD[@]+"${_RELOAD[@]}"}"; do
		[[ ${r} == "${why}" ]] && return 0
	done
	_RELOAD+=("${why}")
}

# ---------------------------------------------------------------------------
# _install_file SRC DEST — copy when the content differs, keeping a .bak of
# anything it replaces. Reports which of the three happened.
# ---------------------------------------------------------------------------
_install_file() {
	local src="$1" dest="$2"
	if [[ -r ${dest} ]] && cmp -s "${src}" "${dest}"; then
		_info "up to date: ${dest}"
		return 0
	fi
	if [[ -e ${dest} ]]; then
		_info "updating:   ${dest} (previous copy kept as ${dest##*/}.bak)"
		_run cp -p "${dest}" "${dest}.bak"
	else
		_info "creating:   ${dest}"
	fi
	_reload_because "${dest##*/} changed"
	_run cp "${src}" "${dest}"
	_run chmod 0644 "${dest}"
}

# _swap_line FILE OLD NEW — NEW once, where the first of the two was, and the
# comment _source_line put above it under its new name; every other line as
# it was. Written through FILE, not renamed over it, so a
# symlinked startup file stays a link and keeps its mode.
_swap_line() {
	local file="$1" old="$2" new="$3" l done=0 out=""
	while IFS= read -r l || [[ -n ${l} ]]; do
		if [[ ${l} == "${old}" || ${l} == "${new}" ]]; then
			[[ ${done} -eq 0 ]] || continue
			done=1
			l="${new}"
		elif [[ ${l} == '# just-bashit — configuration installed by setup-system' ]]; then
			l='# just-runit — configuration installed by setup-system'
		fi
		out+="${l}"$'\n'
	done <"${file}"
	printf '%s' "${out}" >"${file}"
}

# ---------------------------------------------------------------------------
# _source_line FILE LINE [OLD] — ensure FILE contains LINE exactly once.
#
# add-line (file.sh) does the idempotent append; this adds the dry-run path
# and a comment above the line on first write. When FILE holds OLD, LINE takes
# its place, so what the user put before and after it keeps its order.
# ---------------------------------------------------------------------------
_source_line() {
	local file="$1" line="$2" old="${3:-}"
	if [[ -n ${old} && -r ${file} ]] && grep -qxF "${old}" "${file}"; then
		_reload_because "${file##*/} now sources just-runit"
		if [[ ${DRY_RUN} -eq 1 ]]; then
			_info "would change in ${file}: ${old}"
			_info "    to: ${line}"
			return 0
		fi
		_swap_line "${file}" "${old}" "${line}"
		_info "source line updated in ${file}"
		return 0
	fi
	if [[ -r ${file} ]] && grep -qxF "${line}" "${file}"; then
		_info "already sourced from ${file}"
		return 0
	fi
	_reload_because "${file##*/} now sources just-runit"
	if [[ ${DRY_RUN} -eq 1 ]]; then
		_info "would append to ${file}: ${line}"
		return 0
	fi
	_info "appending source line to ${file}"
	add-line '' "${file}" >/dev/null
	add-line '# just-runit — configuration installed by setup-system' \
		"${file}" >/dev/null
	add-line "${line}" "${file}" >/dev/null
}

# ---------------------------------------------------------------------------
# Steps
# ---------------------------------------------------------------------------

# deps — hand the project's deps file to install-deps.
# Manifest discovery: prints `bootstrap.toml` when the current directory has
# one, and nothing when it does not.
#
# The legacy names `jb-deps.toml` and `jb.toml` are no longer read (#30), but
# one found without a bootstrap.toml is REFUSED rather than ignored: ignoring
# it would quietly install or report nothing for a project that plainly
# declares its packages. The refusal returns 1, so the caller writes
# `_found=$(_find_bootstrap_toml) || exit 1` to stop on it.
_find_bootstrap_toml() {
	local _n
	if [ -f bootstrap.toml ]; then
		printf '%s\n' bootstrap.toml
		return 0
	fi
	for _n in jb-deps.toml jb.toml; do
		if [ -f "${_n}" ]; then
			printf 'error: %s is no longer read, rename it: git mv %s bootstrap.toml\n' \
				"${_n}" "${_n}" >&2
			return 1
		fi
	done
	return 0
}

# The toolchain every machine gets, whatever directory this runs from: a C
# compiler, make, cmake, pkg-config, and the git/curl/ssh the later steps
# lean on. Before this existed, deps read only a bootstrap.toml in the
# current directory, so the documented fresh-machine run -- from $HOME --
# installed nothing, and the first C build on a new box failed with no
# compiler at all.
#
# It is a manifest in bootstrap.toml's own format and goes through the same
# install-deps call as a project's, so there is one installer and one
# per-manager naming scheme, not a second list with its own rules. It lives
# in this file rather than beside it because the jbs Pages mirror copies
# only *.sh: a sibling .toml would never reach a standalone jrx run.
#
# awk is in it because a minimal Debian 13 WSL image ships none
# (2026-10-03), and the steps after this one need it: uv's installer, the
# bashrc template, windows.sh. jrx and install-deps themselves are awk-free,
# so this list installs on a box without one. mawk on apt (Debian's own
# default awk), gawk elsewhere; apk's busybox and macOS already have one.
#
# Deliberately a toolchain and nothing more. Language runtimes and project
# libraries (python3-dev, numpy, rust) are a project's to declare, in its
# own bootstrap.toml, which this step still installs afterwards. gpg and age
# are the one exception, and are here because jrx itself needs them: they are
# the two backends of `just-runit secret` (#229). Native Windows has its own
# baseline, in setup-system.ps1.
#
# It is also what the installed report at the end of a run lists (#180), so
# the two are one declaration read both ways: a package reports as the
# command of its own name (cmake, git, curl), as the commands its own table
# names in `provides`. A package whose table names neither
# (ca-certificates) has no row. install-deps
# reads none of `provides`; it is the report's alone.
read -r -d '' _BASELINE_TOML <<-'EOF' || true
	[baseline.apt]
	packages = ["build-essential", "cmake", "pkg-config", "git", "curl", "ca-certificates", "openssh-client", "tar", "mawk", "gnupg", "age"]

	[baseline.apt."build-essential"]
	provides = ["cc", "make"]

	[baseline.apt."ca-certificates"]

	[baseline.apt."openssh-client"]
	provides = ["ssh"]

	[baseline.apt."mawk"]
	provides = ["awk"]

	[baseline.apt."gnupg"]
	provides = ["gpg"]

	[baseline.pacman]
	packages = ["base-devel", "cmake", "pkgconf", "git", "curl", "openssh", "tar", "gawk", "gnupg", "age"]

	[baseline.pacman."base-devel"]
	provides = ["cc", "make"]

	[baseline.pacman."pkgconf"]
	provides = ["pkg-config"]

	[baseline.pacman."openssh"]
	provides = ["ssh"]

	[baseline.pacman."gawk"]
	provides = ["awk"]

	[baseline.pacman."gnupg"]
	provides = ["gpg"]

	[baseline.dnf]
	packages = ["gcc", "make", "cmake", "pkgconf-pkg-config", "diffutils", "git", "curl", "openssh-clients", "tar", "gawk", "gnupg2", "age"]

	[baseline.dnf."gcc"]
	provides = ["cc"]

	[baseline.dnf."pkgconf-pkg-config"]
	provides = ["pkg-config"]

	[baseline.dnf."diffutils"]
	provides = ["diff"]

	[baseline.dnf."openssh-clients"]
	provides = ["ssh"]

	[baseline.dnf."gawk"]
	provides = ["awk"]

	[baseline.dnf."gnupg2"]
	provides = ["gpg"]

	[baseline.zypper]
	packages = ["gcc", "make", "cmake", "pkg-config", "diffutils", "git", "curl", "openssh", "tar", "gawk", "gpg2", "age"]

	[baseline.zypper."gcc"]
	provides = ["cc"]

	[baseline.zypper."diffutils"]
	provides = ["diff"]

	[baseline.zypper."openssh"]
	provides = ["ssh"]

	[baseline.zypper."gawk"]
	provides = ["awk"]

	[baseline.zypper."gpg2"]
	provides = ["gpg"]

	[baseline.apk]
	packages = ["build-base", "cmake", "pkgconf", "bash", "git", "curl", "openssh-keygen", "tar", "gnupg", "age"]

	[baseline.apk."build-base"]
	provides = ["cc", "make"]

	[baseline.apk."pkgconf"]
	provides = ["pkg-config"]

	[baseline.apk."openssh-keygen"]
	provides = ["ssh-keygen"]

	[baseline.apk."gnupg"]
	provides = ["gpg"]

	# The compiler on macOS is the Xcode Command Line Tools, which brew itself
	# requires, so brew has only the build tools to add.
	[baseline.brew]
	packages = ["cmake", "pkg-config", "gnupg", "age"]

	[baseline.brew."gnupg"]
	provides = ["gpg"]

EOF

# _install_manifest INSTALLER FILE LABEL [ARGS...] — one install-deps run
# over FILE, reported under LABEL; ARGS go to install-deps (e.g. -s winget).
# Returns install-deps' own status.
_install_manifest() {
	local installer="$1" file="$2" label="$3"
	shift 3
	local args=("$@")
	[[ ${DRY_RUN} -eq 1 ]] && args+=("--dry-run")
	[[ ${VERBOSE} -eq 1 ]] && args+=("--verbose")
	# --yes reaches install-deps: its Visual Studio modify then never
	# raises a UAC prompt either (#184).
	[[ ${ASSUME_YES} -eq 1 ]] && args+=("--yes")
	_info "installing packages from ${label}"
	if bash "${installer}" "${args[@]+"${args[@]}"}" "${file}"; then
		return 0
	fi
	_warn "install-deps reported a failure for ${label}"
	return 1
}

# _baseline_sections -- the [baseline.*] sections the deps step installs on
# this machine, one per line: the detected manager's. The installed report
# lists these.
_baseline_sections() {
	local pm
	pm="$(get-pkg-mgr 2>/dev/null)" || pm=""
	[[ -n ${pm} ]] && printf '%s\n' "${pm}"
	return 0
}

# ---------------------------------------------------------------------------
# gh — the GitHub CLI, from GitHub's own release (the gh step).
#
# Why not the distro package: the ssh step signs in with gh and registers the
# new key, and sync-repos lists the org's repos with it, so gh has to be the
# same version everywhere. Distro packages lag (apt's gh is 2.46 on Ubuntu
# 26.04) and differ by name and by build. The release archive is the same
# bytes on every box.
#
# _GH_VER is pinned, like _PS_VER, and bumped on purpose, and so is the
# SHA-256 of each archive (_gh_pinned_sha256, below): the digest of the
# downloaded archive must equal the one written here before anything is
# unpacked. Nothing is fetched to compare against, so a release that is
# replaced upstream, or a download that is tampered with, is refused rather
# than trusted. Bumping _GH_VER means replacing all four digests from the
# new release's gh_<version>_checksums.txt. It goes to ~/.local/bin, which
# needs no sudo.
#
# JRX_GH_DIR and JRX_GH_BASE let the suite point the install at a scratch
# directory and at fixtures. JRX_GH_SHA256 replaces the pinned digest for the
# suite's fixture archive, and is honored ONLY when JRX_GH_BASE points
# somewhere other than GitHub's release URL (_GH_DEFAULT_BASE), with a
# warning each time: a download from the real release is always checked
# against the embedded digest, whatever the environment says.
# ---------------------------------------------------------------------------
_GH_VER="2.106.1"
_GH_DEFAULT_BASE="https://github.com/cli/cli/releases/download"
_GH_BASE="${JRX_GH_BASE:-${JB_GH_BASE:-${_GH_DEFAULT_BASE}}}"
_GH_DIR="${JRX_GH_DIR:-${JB_GH_DIR:-${HOME}/.local/bin}}"

# _gh_asset -- the release archive for this machine, or return 1 when there
# is none. Linux has tar.gz builds; macOS has zip builds. Windows never gets
# here: winget installs it.
_gh_asset() {
	local os arch
	case "${_UNAME_S}" in
	Linux) os=linux ;;
	Darwin) os=macOS ;;
	*) return 1 ;;
	esac
	case "${_UNAME_M}" in
	x86_64 | amd64) arch=amd64 ;;
	aarch64 | arm64) arch=arm64 ;;
	*) return 1 ;;
	esac
	if [[ ${os} == macOS ]]; then
		printf 'gh_%s_macOS_%s.zip\n' "${_GH_VER}" "${arch}"
	else
		printf 'gh_%s_linux_%s.tar.gz\n' "${_GH_VER}" "${arch}"
	fi
}

# _gh_pinned_sha256 ARCHIVE -- the digest this script pins for ARCHIVE, one
# per (os, arch) archive of _GH_VER, or return 1 for an archive it does not
# know. Copied from the release's gh_<version>_checksums.txt when _GH_VER is
# bumped.
_gh_pinned_sha256() {
	if [[ -n ${JRX_GH_SHA256:-${JB_GH_SHA256:-}} && ${_GH_BASE} != "${_GH_DEFAULT_BASE}" ]]; then
		_warn "using JRX_GH_SHA256 instead of the pinned digest (JRX_GH_BASE is ${_GH_BASE})"
		printf '%s\n' "${JRX_GH_SHA256:-${JB_GH_SHA256}}"
		return 0
	fi
	case "$1" in
	"gh_${_GH_VER}_linux_amd64.tar.gz") printf '%s\n' 1bbab1a7006c882dcfb729ea48dd592958b0a681b38da26692018f941955266d ;;
	"gh_${_GH_VER}_linux_arm64.tar.gz") printf '%s\n' b661012cb007e5bb27ddc95946c1a4280d266f93af0c99cae7623b7480b72024 ;;
	"gh_${_GH_VER}_macOS_amd64.zip") printf '%s\n' 58e9120d5a62718d5e9f467478e58177fe27a5764c421181742bcd10d961a5ba ;;
	"gh_${_GH_VER}_macOS_arm64.zip") printf '%s\n' 629e8b6ea3d0e915091e65ef6477515c839885eba7c188383dc8773702c746d1 ;;
	*) return 1 ;;
	esac
}

# _sha256 FILE -- the hex digest, from whichever tool this machine has.
_sha256() {
	if _have sha256sum; then
		sha256sum "$1" | cut -d' ' -f1
	else
		shasum -a 256 "$1" | cut -d' ' -f1
	fi
}

# _release_install NAME VERSION BASE ARCHIVE SHA256 DIR FILE... -- download
# BASE/ARCHIVE, check it against SHA256 and install each FILE, a path inside
# the archive, into DIR. gh and age come this way. Returns 1 on any failure,
# with nothing left installed: the archive is only unpacked once its digest
# matches, and an empty SHA256 matches nothing.
_release_install() {
	local name="$1" ver="$2" base="$3" archive="$4" want="$5" dir="$6"
	local tmp got fetch file ok=1
	shift 6
	if [[ ${DRY_RUN} -eq 1 ]]; then
		_info "would download ${base}/${archive} and install ${name} to ${dir}"
		return 0
	fi
	if ! _have curl; then
		_warn "curl not installed — cannot download ${name}"
		return 1
	fi
	tmp="$(mktemp -d "${TMPDIR:-/tmp}/jb-${name}.XXXXXX")"
	_curl_retry_opts_init
	_curl_tls_init
	fetch=(curl -sSL --fail "${_CURL_RETRY_OPTS[@]}" --connect-timeout 30
		"${_CURL_TLS[@]+"${_CURL_TLS[@]}"}")
	_info "installing ${name} ${ver} (${_UNAME_S}/${_UNAME_M}) from ${base}"
	if ! "${fetch[@]}" -o "${tmp}/${archive}" "${base}/${archive}"; then
		_warn "could not download ${name} ${ver} from ${base}"
		rm -rf "${tmp}"
		return 1
	fi

	got="$(_sha256 "${tmp}/${archive}")"
	if [[ -z ${want} || ${want} != "${got}" ]]; then
		_warn "${name} ${archive} does not match the pinned SHA-256 (want '${want:-none}', got ${got})"
		rm -rf "${tmp}"
		return 1
	fi

	case ${archive} in
	*.zip) unzip -q "${tmp}/${archive}" -d "${tmp}" ;;
	*) tar -xzf "${tmp}/${archive}" -C "${tmp}" ;;
	esac
	mkdir -p "${dir}" || ok=0
	for file in "$@"; do
		[[ ${ok} -eq 0 ]] || install -m 0755 "${tmp}/${file}" "${dir}/" || ok=0
	done
	rm -rf "${tmp}"
	if [[ ${ok} -eq 0 ]]; then
		_warn "installing ${name} to ${dir} failed"
		return 1
	fi
	_path_add "${dir}"
	_info "${name} installed to ${dir}/${name}"
}

# _gh_install_binary -- the pinned gh release, through _release_install.
_gh_install_binary() {
	local archive want inner
	if ! archive="$(_gh_asset)"; then
		_warn "no gh release for ${_UNAME_S}/${_UNAME_M}"
		return 1
	fi
	want="$(_gh_pinned_sha256 "${archive}")" || want=""
	inner="${archive%.tar.gz}"
	_release_install gh "${_GH_VER}" "${_GH_BASE}/v${_GH_VER}" "${archive}" \
		"${want}" "${_GH_DIR}" "${inner%.zip}/bin/gh"
}

# step_gh -- gh is on PATH already: leave it alone. Otherwise install the
# pinned release.
step_gh() {
	_head "gh — GitHub CLI"
	# JRX_GH names the command to look for, so the suite can hide a real gh.
	if _have "${JRX_GH:-${JB_GH:-gh}}"; then
		_result "gh:      ok (already installed: $(command -v "${JRX_GH:-${JB_GH:-gh}}"))"
		return 0
	fi
	_pwsh_uname_init
	if ! _gh_asset >/dev/null; then
		_result "gh:      skipped (no release for ${_UNAME_S}/${_UNAME_M})"
		return 0
	fi
	if [[ ${DRY_RUN} -eq 1 ]]; then
		_gh_install_binary
		_result "gh:      ok (dry run: would install ${_GH_VER} to ${_GH_DIR})"
		return 0
	fi
	if _gh_install_binary; then
		_result "gh:      ok (${_GH_VER}, ${_GH_DIR}/gh)"
	else
		_result "gh:      failed (see above; the ssh step will print the key command instead)"
	fi
}

# ---------------------------------------------------------------------------
# age — from its own release, on a dnf system that packages none (#82).
#
# EL8 has no `age`, in EPEL either, and EL9 has it only once EPEL is enabled.
# The name in the baseline list then failed the step on every run, and
# `just-runit secret` had no age backend. dnf is asked, rather than a list of
# releases kept here: a repository somebody enables later is used.
#
# Pinned and checked like gh, whose comment above says why. The digests are
# the ones GitHub shows for the release's archives. JRX_AGE names the command
# to look for, and JRX_AGE_DIR, JRX_AGE_BASE and JRX_AGE_SHA256 are the
# suite's, the last honored only with another base.
# ---------------------------------------------------------------------------
_AGE_VER="1.4.0"
_AGE_DEFAULT_BASE="https://github.com/FiloSottile/age/releases/download"
_AGE_BASE="${JRX_AGE_BASE:-${_AGE_DEFAULT_BASE}}"
_AGE_DIR="${JRX_AGE_DIR:-${HOME}/.local/bin}"
_AGE_BIN="${JRX_AGE:-age}"

# _age_unpackaged -- true on a dnf system whose repositories have no age. An
# age that rpm installed is dnf's; one from an earlier run of this step is
# not, and dnf is asked again.
_age_unpackaged() {
	[[ "$(get-pkg-mgr 2>/dev/null)" == dnf ]] && _have dnf || return 1
	if _have rpm && rpm -q age >/dev/null 2>&1; then
		return 1
	fi
	! dnf -q list age >/dev/null 2>&1
}

# _age_install -- the pinned release, unless age is there already.
_age_install() {
	local arch want
	if _have "${_AGE_BIN}"; then
		_info "age already installed: $(command -v "${_AGE_BIN}")"
		return 0
	fi
	_pwsh_uname_init
	case "${_UNAME_M}" in
	x86_64 | amd64)
		arch=amd64
		want=63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd
		;;
	aarch64 | arm64)
		arch=arm64
		want=2d6f8a8c3eb30f365103993601a71fce71e57eeccf6a4c43c42192f899eab436
		;;
	*)
		_warn "dnf has no age, and its release has no build for ${_UNAME_M}"
		return 1
		;;
	esac
	if [[ -n ${JRX_AGE_SHA256:-} && ${_AGE_BASE} != "${_AGE_DEFAULT_BASE}" ]]; then
		_warn "using JRX_AGE_SHA256 instead of the pinned digest (JRX_AGE_BASE is ${_AGE_BASE})"
		want="${JRX_AGE_SHA256}"
	fi
	_info "dnf has no age package here: taking age's own release"
	_release_install age "${_AGE_VER}" "${_AGE_BASE}/v${_AGE_VER}" \
		"age-v${_AGE_VER}-linux-${arch}.tar.gz" "${want}" "${_AGE_DIR}" \
		age/age age/age-keygen
}

step_deps() {
	_head "deps — system packages"

	local installer
	installer="$(_asset install-deps.sh)" || {
		_warn "install-deps.sh unavailable"
		_result "deps:    failed (install-deps.sh unavailable)"
		return 0
	}

	# macOS installs everything through brew, which a fresh Mac lacks.
	if _on_macos && ! _brew_ensure; then
		_result "deps:    failed (no Homebrew)"
		return 0
	fi

	local baseline list="${_BASELINE_TOML}" own_age=0
	local ok=1 done_list="baseline toolchain"
	if _age_unpackaged; then
		own_age=1
		list="${list//, \"age\"/}"
	fi
	baseline="$(mktemp "${TMPDIR:-/tmp}/jb-baseline.XXXXXX")"
	printf '%s\n' "${list}" >"${baseline}"
	_install_manifest "${installer}" "${baseline}" "the baseline toolchain" ||
		ok=0
	rm -f "${baseline}"
	# After the baseline, which brings the curl and tar this needs.
	if [[ ${own_age} -eq 1 ]]; then
		_age_install || ok=0
	fi

	# The machine file's package groups: it is a bootstrap.toml, so it goes
	# to install-deps as it is, the same call as the baseline's.
	if [[ ${M_GROUPS} -eq 1 ]]; then
		_install_manifest "${installer}" "${_machine_path}" "${_machine_path}" ||
			ok=0
		done_list="${done_list} + ${_machine_path}"
	fi

	local deps_file=""
	deps_file="$(_find_bootstrap_toml)" || exit 1
	if [[ -n ${deps_file} ]]; then
		_install_manifest "${installer}" "${deps_file}" "${deps_file}" || ok=0
		done_list="${done_list} + ${deps_file}"
	else
		_log "no bootstrap.toml in $(pwd) — baseline only"
	fi

	if [[ ${ok} -eq 1 ]]; then
		_result "deps:    ok (${done_list})"
	else
		_result "deps:    failed (${done_list})"
	fi
}

# ---------------------------------------------------------------------------
# Overridable so the suite can run WSL-only steps on a Linux runner (as
# ssh-to-windows does): a WSL-only step tested only by hand is eventually not
# tested.
# ---------------------------------------------------------------------------
_PROC_VERSION="${JRX_PROC_VERSION:-${JB_PROC_VERSION:-/proc/version}}"

# _on_wsl -- true inside a WSL distro. The certs step (Windows roots), the
# ssh step (box key adoption) and the sshd step (path translator) ask it.
_on_wsl() {
	[[ -r ${_PROC_VERSION} ]] && grep -qi microsoft "${_PROC_VERSION}"
}

# _on_macos -- true on macOS. The deps step (Homebrew), the shell step
# (~/.zprofile) and the sshd step (Remote Login) ask it.
_on_macos() {
	_pwsh_uname_init
	[[ ${_UNAME_S} == Darwin ]]
}

# ---------------------------------------------------------------------------
# Homebrew -- macOS's package manager, which a fresh Mac does not have.
#
# Its installer also installs the Xcode Command Line Tools (the compiler,
# make, git), so it is the whole of a bare Mac's toolchain bootstrap. It
# puts brew under /opt/homebrew on Apple silicon and /usr/local on Intel,
# neither of which is on a fresh PATH; profile.sh adds whichever exists to
# every later shell, and _brew_ensure adds it to this run.
#
# JRX_BREW_ROOT is the suite's, as in profile.sh: it goes in front of both
# prefixes, so a test can place a stub brew where the real one would be.
# ---------------------------------------------------------------------------
_BREW_INSTALL_SH="https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh"

# _brew_find -- the brew this machine has, on PATH or under a prefix the
# installer uses; printed, or return 1 when there is none.
_brew_find() {
	local p
	if _have brew; then
		command -v brew
		return 0
	fi
	for p in "${JRX_BREW_ROOT:-${JB_BREW_ROOT:-}}/opt/homebrew" "${JRX_BREW_ROOT:-${JB_BREW_ROOT:-}}/usr/local"; do
		if [[ -x "${p}/bin/brew" ]]; then
			printf '%s\n' "${p}/bin/brew"
			return 0
		fi
	done
	return 1
}

# _brew_ensure -- make sure brew exists and is on this run's PATH,
# installing it when it does not exist. Returns 1 when it is still missing.
# The installer needs sudo once, to create its prefix: at a terminal it asks
# for the password; under --yes or with no terminal it runs
# non-interactively, which then needs sudo without one. Run from a file,
# not a pipe, because it reads its prompts from stdin.
_brew_ensure() {
	local brew script rc=0
	if brew="$(_brew_find)"; then
		_path_add "$(dirname "${brew}")"
		return 0
	fi
	_info "Homebrew not installed -- installing it, with the Xcode Command Line Tools"
	if [[ ${DRY_RUN} -eq 1 ]]; then
		local how=""
		[[ ${ASSUME_YES} -eq 1 ]] && how="NONINTERACTIVE=1 "
		_info "would download ${_BREW_INSTALL_SH} and run: ${how}/bin/bash <it>"
		return 0
	fi
	if ! _have curl; then
		_warn "curl not installed -- cannot install Homebrew"
		return 1
	fi
	_info "it asks for your password once, to create its directory"
	_curl_tls_init
	_curl_retry_opts_init
	script="$(mktemp "${TMPDIR:-/tmp}/jb-brew-install.XXXXXX")"
	if ! curl -fsSL "${_CURL_RETRY_OPTS[@]}" \
		"${_CURL_TLS[@]+"${_CURL_TLS[@]}"}" -o "${script}" "${_BREW_INSTALL_SH}"; then
		rm -f "${script}"
		_warn "could not download ${_BREW_INSTALL_SH}"
		return 1
	fi
	if [[ ${ASSUME_YES} -eq 1 ]]; then
		NONINTERACTIVE=1 /bin/bash "${script}" || rc=$?
	else
		/bin/bash "${script}" || rc=$?
	fi
	rm -f "${script}"
	if [[ ${rc} -ne 0 ]] || ! brew="$(_brew_find)"; then
		_warn "the Homebrew installer failed (exit ${rc})"
		return 1
	fi
	_path_add "$(dirname "${brew}")"
}

# ---------------------------------------------------------------------------
# certs — WSL only, opt-in: export Windows Trusted Root certificates via
# PowerShell and install them, one anchor file per root, in the distro trust
# store, whose updater merges them with the Mozilla CA bundle.
# ---------------------------------------------------------------------------

# Prefixed onto every trust-store path, so the suite can install into a
# throwaway tree instead of the runner's real /etc.
_CERTS_ROOT="${JRX_CERTS_ROOT:-${JB_CERTS_ROOT:-}}"

# Each distro family's anchor directory and the updater that reads it, one
# row each. The directory is what the distro's ca-certificates package
# creates, so its presence is the signal -- not the updater alone: openSUSE
# has update-ca-certificates but reads /etc/pki/trust/anchors, and Arch has
# update-ca-trust but reads /etc/ca-certificates/trust-source/anchors, so
# choosing by updater wrote an anchor neither would ever read.
_CERTS_STORES=(
	"/usr/local/share/ca-certificates update-ca-certificates"           # Debian, Ubuntu, Alpine
	"/etc/pki/ca-trust/source/anchors update-ca-trust extract"          # Fedora, RHEL
	"/etc/ca-certificates/trust-source/anchors update-ca-trust extract" # Arch
	"/etc/pki/trust/anchors update-ca-certificates"                     # openSUSE
)

# _certs_have_updater NAME -- is NAME runnable as root? sbin is checked by
# path because a non-root PATH on Debian does not include it, while sudo's
# secure_path does.
_certs_have_updater() {
	_have "$1" || [[ -x /usr/sbin/$1 || -x /sbin/$1 ]]
}

# _certs_store -- print the first row whose directory exists and whose
# updater is installed, or return 1.
_certs_store() {
	local row dir updater
	for row in "${_CERTS_STORES[@]}"; do
		dir="${row%% *}"
		updater="${row#* }"
		updater="${updater%% *}"
		if [[ -d ${_CERTS_ROOT}${dir} ]] && _certs_have_updater "${updater}"; then
			printf '%s\n' "${row}"
			return 0
		fi
	done
	return 1
}

# The PowerShell that prints every Windows trusted root as PEM, once each,
# each preceded by a "# <thumbprint>" line that names its file:
# CurrentUser\Root shows the machine's roots as well, so without the
# thumbprint dedupe most certificates would appear twice. PowerShell's own
# strings are single-quoted: a double quote is what the WSL interop layer
# has to re-escape on the way into a Windows command line.
_CERTS_PS="Get-ChildItem -Path Cert:\\LocalMachine\\Root, Cert:\\CurrentUser\\Root -ErrorAction SilentlyContinue | Where-Object { \$_.RawData } | Sort-Object -Property Thumbprint -Unique | ForEach-Object { '# ' + \$_.Thumbprint; '-----BEGIN CERTIFICATE-----'; [System.Convert]::ToBase64String(\$_.RawData, 'InsertLineBreaks'); '-----END CERTIFICATE-----' }"

# Every file this step owns in the anchor directory starts with this, so a
# root Windows no longer exports can be found and removed, and nothing else
# in the directory is ever touched. One file per certificate, directly in the
# anchor directory and not in a subdirectory: Debian's openssl rehash skips a
# file holding more than one certificate, and p11-kit (Fedora, Arch,
# openSUSE) and Alpine's updater do not descend into subdirectories.
_CERTS_PREFIX="jb-windows-root-"

# _certs_split EXPORT DIR -- write each certificate of EXPORT (the output of
# _CERTS_PS) to DIR/<prefix><thumbprint>.crt and print how many. A thumbprint
# that is not 40 hex digits names no file, so its certificate is dropped.
_certs_split() {
	local dump="$1" dir="$2" line out="" n=0
	while IFS= read -r line; do
		if [[ ${line} =~ ^#\ ([0-9A-Fa-f]{40})$ ]]; then
			out="${dir}/${_CERTS_PREFIX}$(tr 'A-F' 'a-f' <<<"${BASH_REMATCH[1]}").crt"
			: >"${out}"
			n=$((n + 1))
		elif [[ ${line} == "#"* ]]; then
			out=""
		elif [[ -n ${out} ]]; then
			printf '%s\n' "${line}" >>"${out}"
		fi
	done <"${dump}"
	printf '%s\n' "${n}"
}

# _certs_owned DIR -- the files this step owns in DIR, one per line.
_certs_owned() {
	local f
	for f in "$1/${_CERTS_PREFIX}"*.crt; do
		[[ -e ${f} ]] && printf '%s\n' "${f}"
	done
	return 0
}

# _certs_put SRC_DIR DEST_DIR -- make DEST_DIR's owned files exactly
# SRC_DIR's: install each, then remove any owned file SRC_DIR lacks.
_certs_put() {
	local src="$1" dest="$2" f
	for f in "${src}/${_CERTS_PREFIX}"*.crt; do
		[[ -e ${f} ]] || continue
		_priv install -m 0644 "${f}" "${dest}/${f##*/}" || return 1
	done
	for f in $(_certs_owned "${dest}"); do
		[[ -e "${src}/${f##*/}" ]] || _priv rm -f "${f}" || return 1
	done
}

# _certs_same A B -- do directories A and B hold the same owned files, with
# the same contents?
_certs_same() {
	local f
	[[ "$(_certs_owned "$1" | sed 's|.*/||')" == "$(_certs_owned "$2" | sed 's|.*/||')" ]] ||
		return 1
	for f in $(_certs_owned "$1"); do
		cmp -s "${f}" "$2/${f##*/}" || return 1
	done
}

step_certs() {
	_head "certs — Windows trusted root certificates"

	if ! _on_wsl; then
		_info "not WSL — no Windows root certificates to import"
		_result "certs:   skipped (not WSL)"
		return 0
	fi

	local row cert_dir updater=()
	if ! row="$(_certs_store)"; then
		_warn "no trust store this step knows (with its updater installed)"
		_result "certs:   skipped (no known trust store)"
		return 0
	fi
	cert_dir="${_CERTS_ROOT}${row%% *}"
	IFS=' ' read -r -a updater <<<"${row#* }"

	local ps_exe
	if ! ps_exe="$(win-exe powershell.exe)"; then
		_warn "powershell.exe not found — cannot export Windows certificates"
		_result "certs:   skipped (no powershell.exe)"
		return 0
	fi

	_sudo_init
	if [[ ${DRY_RUN} -eq 1 ]]; then
		_info "would export Windows trusted roots via ${ps_exe}"
		_priv install -m 0644 "<each exported root>" \
			"${cert_dir}/${_CERTS_PREFIX}<thumbprint>.crt"
		_priv rm -f "<each ${_CERTS_PREFIX}*.crt no longer exported>"
		_priv "${updater[@]}"
		_result "certs:   ok (dry run)"
		return 0
	fi

	# new: this export, one file per root. old: what is installed now, kept
	# so a failed update can put it back.
	local tmp new old dump count
	tmp="$(mktemp -d "${TMPDIR:-/tmp}/jb-windows-roots.XXXXXX")"
	new="${tmp}/new"
	old="${tmp}/old"
	dump="${tmp}/export.pem"
	mkdir -p "${new}" "${old}"

	_info "exporting Windows trusted root certificates"
	if ! "${ps_exe}" -NoProfile -NonInteractive -Command "${_CERTS_PS}" |
		tr -d '\r' >"${dump}"; then
		rm -rf "${tmp}"
		_warn "PowerShell could not export the Windows root store"
		_result "certs:   failed (export)"
		return 0
	fi
	count="$(_certs_split "${dump}" "${new}")"
	if [[ ${count} -eq 0 ]]; then
		rm -rf "${tmp}"
		_warn "the Windows root store exported no certificates"
		_result "certs:   failed (empty export)"
		return 0
	fi

	# Re-running is how a new or removed Windows root reaches WSL, and an
	# unchanged export needs neither root nor the updater. That shortcut is
	# only sound because a failed update below puts the old set back: a set
	# left behind by one would otherwise read as "unchanged" forever.
	if _certs_same "${new}" "${cert_dir}"; then
		rm -rf "${tmp}"
		_result "certs:   ok (${count} Windows roots, unchanged)"
		return 0
	fi

	local f
	for f in $(_certs_owned "${cert_dir}"); do
		cp "${f}" "${old}/"
	done

	_info "updating the trust store (${updater[*]})"
	if ! _certs_put "${new}" "${cert_dir}" || ! _priv "${updater[@]}"; then
		_certs_put "${old}" "${cert_dir}" || true
		rm -rf "${tmp}"
		_warn "${updater[*]} failed — the previous Windows roots are back"
		_result "certs:   failed (${updater[0]})"
		return 0
	fi
	rm -rf "${tmp}"
	_result "certs:   ok (${count} Windows roots in ${cert_dir})"
}

# ---------------------------------------------------------------------------
# --os-upgrade-no-pass -- let this user upgrade the OS packages with no
# password, and nothing else. An unattended caller (an ssh one-shot, a
# timer, tailnet-keeper's os-upgrade) has no terminal to type one into, so
# `sudo -n <upgrade>` fails with "a password is required".
#
# Two root-owned files. _OSUP_BIN runs THIS box's full upgrade, takes no
# arguments and never reboots; the commands are baked in when it is written,
# from get-pkg-mgr, so as root it sources nothing a user can edit. _OSUP_RULE
# lets the user run exactly that, with no arguments (the "" in the rule),
# NOPASSWD. A rule naming the package manager instead would also pass
# `pacman -U <any package>`, which is root for anyone holding the account.
#
# Up to 0.25 both files were called jb-os-upgrade. Those are left alone:
# whatever calls `sudo -n jb-os-upgrade` today goes on working.
#
# The rule is checked with visudo before it is installed, and the result is
# verified by asking sudo, not assumed: a sudoers without the sudoers.d
# include would take the file and ignore it.
# ---------------------------------------------------------------------------
_OSUP_ROOT="${JRX_OSUP_ROOT:-${JB_OSUP_ROOT:-}}"
_OSUP_BIN=/usr/local/sbin/jrx-os-upgrade
_OSUP_RULE=/etc/sudoers.d/jrx-os-upgrade

# _osup_cmd PM -- the non-interactive full upgrade for a package manager,
# one command per line; fails for one with nothing to do here (brew needs
# no root; the Windows managers have no sudo).
_osup_cmd() {
	case "$1" in
	apt)
		# confdef/confold: a changed config file keeps the local copy
		# rather than stopping at dpkg's prompt, which nobody would answer.
		printf '%s\n' 'apt-get -q update' \
			'DEBIAN_FRONTEND=noninteractive apt-get -y -q -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade'
		;;
	pacman) printf '%s\n' 'pacman -Syu --noconfirm' ;;
	dnf) printf '%s\n' 'dnf -y upgrade' ;;
	zypper) printf '%s\n' 'zypper --non-interactive update' ;;
	apk) printf '%s\n' 'apk update' 'apk upgrade' ;;
	*) return 1 ;;
	esac
}

# _osup_script PM -- the text of _OSUP_BIN for that package manager.
_osup_script() {
	cat <<-EOF
		#!/bin/sh
		# jrx-os-upgrade -- written by just-runit setup-system
		# --os-upgrade-no-pass. Upgrades the OS packages ($1),
		# non-interactively. Never reboots. Takes no arguments.
		set -eu
		PATH=/usr/sbin:/usr/bin:/sbin:/bin
		export PATH
		if [ \$# -ne 0 ]; then
		    echo "jrx-os-upgrade takes no arguments" >&2
		    exit 2
		fi
	EOF
	_osup_cmd "$1"
}

# _osup_allowed -- may this user run _OSUP_BIN without a password now?
# sudo -l names a command it would run; -n makes "needs a password" a
# failure instead of a prompt.
_osup_allowed() {
	sudo -n -l "${_OSUP_BIN}" >/dev/null 2>&1
}

_os_upgrade_nopass() {
	_head "os-upgrade-no-pass — OS package upgrades without a password"
	local pm user tmp bin rule
	if [[ $(id -u) -eq 0 ]]; then
		_info "running as root -- nothing to grant"
		_result "os-upgrade-no-pass: skipped (root)"
		return 0
	fi
	pm="$(get-pkg-mgr 2>/dev/null)" || pm=""
	if [[ ${pm} == brew ]]; then
		_info "brew upgrades without sudo -- nothing to grant"
		_result "os-upgrade-no-pass: ok (brew needs no sudo)"
		return 0
	fi
	if ! _osup_cmd "${pm}" >/dev/null; then
		_warn "no unattended upgrade known for ${pm:-this OS}"
		_result "os-upgrade-no-pass: skipped (${pm:-unknown} package manager)"
		return 0
	fi
	if ! _have sudo; then
		_warn "no sudo on this machine"
		_result "os-upgrade-no-pass: skipped (no sudo)"
		return 0
	fi

	user="$(id -un)"
	bin="${_OSUP_ROOT}${_OSUP_BIN}"
	rule="${_OSUP_ROOT}${_OSUP_RULE}"
	tmp="$(mktemp -d "${TMPDIR:-/tmp}/jrx-os-upgrade.XXXXXX")"
	_osup_script "${pm}" >"${tmp}/bin"
	printf '%s ALL=(root) NOPASSWD: %s ""\n' "${user}" "${_OSUP_BIN}" >"${tmp}/rule"

	# The rule file is root-only (0440), so "unchanged" is read from what
	# it grants rather than from its bytes -- a re-run asks for no password.
	if cmp -s "${tmp}/bin" "${bin}" && _osup_allowed; then
		rm -rf "${tmp}"
		_info "up to date: ${_OSUP_BIN} (${pm}), passwordless for ${user}"
		_result "os-upgrade-no-pass: ok (unchanged)"
		return 0
	fi

	_sudo_init
	if [[ ${DRY_RUN} -eq 1 ]]; then
		_info "would allow ${user}: sudo -n ${_OSUP_BIN} (${pm})"
		_priv install -m 0755 "<jrx-os-upgrade for ${pm}>" "${bin}"
		_priv install -m 0440 "<${user} NOPASSWD: ${_OSUP_BIN}>" "${rule}"
		rm -rf "${tmp}"
		_result "os-upgrade-no-pass: ok (dry run)"
		return 0
	fi

	if ! _priv visudo -c -q -f "${tmp}/rule"; then
		rm -rf "${tmp}"
		_warn "visudo rejected the rule -- nothing installed"
		_result "os-upgrade-no-pass: failed (visudo)"
		return 0
	fi
	_info "installing ${_OSUP_BIN} (${pm}) and ${_OSUP_RULE}"
	if ! _priv install -d -m 0755 "${bin%/*}" "${rule%/*}" ||
		! _priv install -m 0755 "${tmp}/bin" "${bin}" ||
		! _priv install -m 0440 "${tmp}/rule" "${rule}"; then
		rm -rf "${tmp}"
		_warn "could not install the files"
		_result "os-upgrade-no-pass: failed (install)"
		return 0
	fi
	rm -rf "${tmp}"
	if ! _osup_allowed; then
		_warn "installed, but sudo still wants a password: does /etc/sudoers include /etc/sudoers.d?"
		_result "os-upgrade-no-pass: failed (rule not in effect)"
		return 0
	fi
	_result "os-upgrade-no-pass: ok (sudo -n ${_OSUP_BIN})"
}

# ---------------------------------------------------------------------------
# folders — Windows known folders back from OneDrive (#204). Native Windows
# only, and done by setup-system.ps1 (through windows-folders.ps1); there is
# no bash on native Windows, so here the step only says where to run it.
# ---------------------------------------------------------------------------
step_folders() {
	_head "folders — Windows known folders back from OneDrive"
	if _on_wsl; then
		_info "this is Windows' own: run setup-system from PowerShell (jrx in PowerShell) for it"
		_result "folders: skipped (WSL: run it from Windows)"
	else
		_result "folders: skipped (not Windows)"
	fi
}

# _old_config_copy / _old_config_drop — move ~/.config/just-bashit, the
# default directory up to 0.25, to PREFIX. In two halves around the rest of
# the step, so a run that stops anywhere leaves a shell that starts: first
# the old files are copied beside the new ones, then the startup files are
# pointed at them, and only then does an old file go, each one only when its
# new copy is there. A drop-in that differs from one of the same name in
# PREFIX, and any file setup-system did not put there, stays where it is.
_OLD_CONFIG_FILES=(bashrc.sh bashrc.sh.bak profile.sh profile.sh.bak jbx-shell.sh jbx-shell.sh.bak)
_old_config_copy() {
	local f name
	_info "moving ${_OLD_PREFIX} to ${PREFIX}"
	for name in "${_OLD_CONFIG_FILES[@]}"; do
		f="${_OLD_PREFIX}/${name}"
		if [[ -f ${f} && ! -e "${PREFIX}/${name}" ]]; then
			_run cp -p "${f}" "${PREFIX}/${name}"
		fi
	done
	for f in "${_OLD_PREFIX}/bashrc.d/"*; do
		[[ -e ${f} || -L ${f} ]] || continue
		name="${f##*/}"
		if [[ ! -e "${PREFIX}/bashrc.d/${name}" && ! -L "${PREFIX}/bashrc.d/${name}" ]]; then
			_run cp -pRP "${f}" "${PREFIX}/bashrc.d/${name}"
		elif ! cmp -s "${f}" "${PREFIX}/bashrc.d/${name}"; then
			_warn "bashrc.d/${name} differs in the two directories: ${PREFIX} is used, the other stays at ${f}"
		fi
	done
}

_old_config_drop() {
	local f name old_state="${XDG_STATE_HOME:-${HOME}/.local/state}/just-bashit"
	if [[ ${DRY_RUN} -eq 1 ]]; then
		_info "would remove from ${_OLD_PREFIX} what was moved"
		return 0
	fi
	for f in .bashrc .bash_profile .bash_login .profile .zprofile .zshrc .zshenv; do
		if grep -qE '^[^#]*just-bashit/(bashrc|profile|jbx-shell)\.sh' "${HOME}/${f}" 2>/dev/null; then
			_warn "${HOME}/${f} still names ${_OLD_PREFIX}: kept. Change it to just-runit and re-run"
			return 0
		fi
	done
	for name in "${_OLD_CONFIG_FILES[@]}"; do
		[[ ! -e "${PREFIX}/${name}" ]] || rm -f "${_OLD_PREFIX}/${name}"
	done
	for f in "${_OLD_PREFIX}/bashrc.d/"*; do
		if [[ -f ${f} ]] && cmp -s "${f}" "${PREFIX}/bashrc.d/${f##*/}"; then rm -f "${f}"; fi
	done
	# The jrx function's old marker directory, unless the function that ran
	# this is an old one, which reads the marker there when this exits.
	if [[ "${JRX_RELOAD_MARKER:-${JB_RELOAD_MARKER:-}}" != "${old_state}/"* ]]; then
		rm -f "${old_state}/reload"
		rmdir "${old_state}" 2>/dev/null || true
	fi
	rmdir "${_OLD_PREFIX}/bashrc.d" 2>/dev/null || true
	if rmdir "${_OLD_PREFIX}" 2>/dev/null; then
		_info "removed ${_OLD_PREFIX}"
	else
		_warn "${_OLD_PREFIX} still holds files that are not setup-system's: left as they are"
	fi
}

# shell — the bashrc/profile templates plus their one-line hooks.
step_shell() {
	_head "shell — bash configuration"

	local bashrc="${PREFIX}/bashrc.sh"
	local profile="${PREFIX}/profile.sh"

	_run mkdir -p "${PREFIX}" "${PREFIX}/bashrc.d"

	local src_bashrc src_profile old=0
	if [[ ${PREFIX} == "${_OLD_PREFIX%/*}/just-runit" && -d ${_OLD_PREFIX} && ! -L ${_OLD_PREFIX} ]]; then
		old=1
	fi
	src_bashrc="$(_asset bashrc-template.sh)" || {
		_result "shell:   failed (template unavailable)"
		return 0
	}
	src_profile="$(_asset profile-template.sh)" || {
		_result "shell:   failed (template unavailable)"
		return 0
	}

	[[ ${old} -eq 0 ]] || _old_config_copy
	_install_file "${src_bashrc}" "${bashrc}"
	_install_file "${src_profile}" "${profile}"

	# The `jrx` function that applies a run's changes to the calling shell;
	# bashrc.sh sources it from beside itself (jbx-shell.sh says why).
	local src_jbxsh
	if src_jbxsh="$(_asset jbx-shell.sh)"; then
		_install_file "${src_jbxsh}" "${PREFIX}/jbx-shell.sh"
	else
		_warn "jbx-shell.sh unavailable — runs will ask for a new shell"
	fi

	# Written with $HOME unexpanded when the prefix is the default, so the
	# same line works in a home directory that later moves or is mounted
	# elsewhere. A custom --prefix is written literally.
	local rc_path pf_path
	if [[ ${PREFIX} == "${HOME}/"* ]]; then
		rc_path="\$HOME/${bashrc#"${HOME}"/}"
		pf_path="\$HOME/${profile#"${HOME}"/}"
	else
		rc_path="${bashrc}"
		pf_path="${profile}"
	fi
	# The same lines as releases up to 0.25 wrote them.
	local rc_old="" pf_old=""
	if [[ ${PREFIX} == "${_OLD_PREFIX%/*}/just-runit" ]]; then
		rc_old="${rc_path%/just-runit/*}/just-bashit/bashrc.sh"
		rc_old="if [ -r \"${rc_old}\" ]; then . \"${rc_old}\"; fi"
		pf_old="${pf_path%/just-runit/*}/just-bashit/profile.sh"
		pf_old="if [ -r \"${pf_old}\" ]; then . \"${pf_old}\"; fi"
	fi

	_source_line "${HOME}/.bashrc" \
		"if [ -r \"${rc_path}\" ]; then . \"${rc_path}\"; fi" "${rc_old}"

	# ~/.profile covers login shells everywhere; bash prefers ~/.bash_profile
	# and ignores ~/.profile entirely when that file exists, which is the
	# default on macOS — so keep both in step when both are present.
	_source_line "${HOME}/.profile" \
		"if [ -r \"${pf_path}\" ]; then . \"${pf_path}\"; fi" "${pf_old}"
	if [[ -f "${HOME}/.bash_profile" ]]; then
		_source_line "${HOME}/.bash_profile" \
			"if [ -r \"${pf_path}\" ]; then . \"${pf_path}\"; fi" "${pf_old}"
	fi
	# zsh reads neither of those, and it is macOS's login shell: a Terminal
	# window there would get none of profile.sh (PATH, Homebrew, XDG). The
	# file is POSIX sh, so zsh sources it as it is. bashrc.sh is bash's own
	# and is not offered to zsh. Elsewhere only when a ~/.zprofile exists.
	if _on_macos || [[ -f "${HOME}/.zprofile" ]]; then
		_source_line "${HOME}/.zprofile" \
			"if [ -r \"${pf_path}\" ]; then . \"${pf_path}\"; fi" "${pf_old}"
	fi

	[[ ${old} -eq 0 ]] || _old_config_drop
	_info "customise by adding *.sh to ${PREFIX}/bashrc.d/"
	_result "shell:   ok (${PREFIX})"
}

# ---------------------------------------------------------------------------
# _ssh_harden: strip group and other off everything in ~/.ssh that must not
# be readable by them.
#
# For a directory that arrived from somewhere unable to carry POSIX modes.
# rsync -a and tar both preserve permissions, so a Linux-to-Linux copy needs
# nothing; this is for the crossings where no copy command can help — a
# Windows filesystem under WSL (DrvFs has no modes and reports 0777), a FAT
# stick, a zip, or a git checkout, which records only the exec bit. ssh then
# refuses the key with UNPROTECTED PRIVATE KEY FILE and does not say how to
# fix it.
#
# `go-rwx` rather than a literal 0600, so this only ever TIGHTENS: a key
# already at 0400 keeps its 0400 instead of gaining owner-write, and running
# it twice changes nothing the second time.
#
# A private key is recognised by its PEM header rather than its name — a key
# with no matching .pub, or not called id_*, still has to be locked down.
# `read` is a builtin, so this adds nothing to the set of commands a
# PATH-restricted machine needs to reach this step.
#
# .pub files are left alone: they are public, and rewriting them would be
# churn for its own sake.
# ---------------------------------------------------------------------------
_ssh_harden() {
	local dir="$1" f name first

	# u+rwx as well here: a directory arriving at 0000 would otherwise stay
	# unusable, and ~/.ssh has to be enterable by its owner to be any use.
	_run chmod u+rwx,go-rwx "${dir}"

	for f in "${dir}"/* "${dir}"/.*; do
		[[ -e ${f} ]] || continue
		name="${f##*/}"
		[[ ${name} == "." || ${name} == ".." ]] && continue

		if [[ -d ${f} ]]; then
			_run chmod u+rwx,go-rwx "${f}"
			continue
		fi
		[[ -f ${f} ]] || continue

		case "${name}" in
		*.pub) continue ;;
		config | authorized_keys | authorized_keys2)
			_run chmod go-rwx "${f}"
			continue
			;;
		esac

		# Anything else is only touched if it actually IS a private key.
		first=""
		read -r first <"${f}" 2>/dev/null || true
		case "${first}" in
		-----BEGIN*PRIVATE\ KEY-----*) _run chmod go-rwx "${f}" ;;
		esac
	done
}

# ---------------------------------------------------------------------------
# The installed report -- what the baseline installs on this machine, plus
# the tools the other steps install (uv, pwsh, claude) and gh, which no step
# installs but every next step needs; each with the version and path it
# answers with once the steps have run. "ok" in the summary says a step
# finished; this says what is actually on the machine, which is what a
# person comparing two boxes, or reading a bug report, needs.
#
# The baseline rows come from _BASELINE_TOML itself, for the sections
# _baseline_sections names (#180): one declaration, read by the install and
# by the report, so a box is asked about what its own manager installs, not
# about a list named on every platform.
#
# Asked of each tool itself (`--version`), not of the package manager: the
# copy on PATH is the one that runs, and uv, claude and pwsh do not come from
# the package manager at all. ~/.local/bin is searched too, because the run
# that installed uv and claude into it has not got it on PATH yet.
# ---------------------------------------------------------------------------
_REPORT_EXTRA=(gh uv pwsh claude)

# _baseline_report_rows -- one row spec per line, in table order, for the
# sections this machine installs: `cmd NAME` for a command. Duplicates (git
# in two sections) are dropped.
_baseline_report_rows() {
	# while-read, not mapfile: setup-system runs on macOS's bash 3.2.
	local section pkg v row seen=" "
	local -a rows
	while IFS= read -r section; do
		while IFS= read -r pkg; do
			rows=()

			while IFS= read -r v; do rows+=("cmd ${v}"); done < <(
				printf '%s\n' "${_BASELINE_TOML}" |
					toml-get-array baseline "${section}.\"${pkg}\"" provides
			)
			# No table of its own: the package is its own command. A table
			# naming nothing (ca-certificates) is a package with no row.
			if [[ ${#rows[@]} -eq 0 && ${_BASELINE_TOML} != *"[baseline.${section}.\"${pkg}\"]"* ]]; then
				rows=("cmd ${pkg}")
			fi
			for row in "${rows[@]+"${rows[@]}"}"; do
				[[ ${seen} == *" ${row} "* ]] && continue
				seen="${seen}${row} "
				printf '%s\n' "${row}"
			done
		done < <(printf '%s\n' "${_BASELINE_TOML}" | toml-get-packages baseline "${section}")
	done < <(_baseline_sections)
}

# _tool_path NAME -- where NAME runs from, or nothing.
_tool_path() {
	command -v "$1" 2>/dev/null && return 0
	if [[ -x "${HOME}/.local/bin/$1" ]]; then
		printf '%s\n' "${HOME}/.local/bin/$1"
	fi
}

# _tool_version NAME PATH -- the first dotted version in what the tool says
# about itself: `cc (Debian 14.2.0-19) 14.2.0` -> 14.2.0, `OpenSSH_10.0p2`
# -> 10.0p2. A tool that runs but names no version prints "?"; one that dies
# trying (pwsh without ICU) prints "does not run".
_tool_version() {
	local name="$1" path="$2" out
	# `env` when there is no timeout (stock macOS has none): bash 3.2 under
	# set -u refuses an empty "${to[@]}", and every row read "does not run".
	local -a to=(env)
	_have timeout && to=(timeout 20)
	case "${name}" in
	ssh) out="$("${to[@]}" "${path}" -V 2>&1)" || out="" ;;
	awk) out="$("${to[@]}" "${path}" -W version 2>&1 ||
		"${to[@]}" "${path}" --version 2>&1)" || out="" ;;
	*) out="$("${to[@]}" "${path}" --version 2>&1)" || out="" ;;
	esac
	out="${out%%$'\n'*}"
	local re='[0-9]+(\.[0-9]+)+[a-z0-9]*'
	if [[ ${out} =~ ${re} ]]; then
		printf '%s\n' "${BASH_REMATCH[0]}"
	elif [[ -n ${out} ]]; then
		printf '?\n'
	else
		printf 'does not run\n'
	fi
}

# _report_cmd NAME -- one row for a command, probed on this shell's PATH.
_report_cmd() {
	local name="$1" path ver
	path="$(_tool_path "${name}")"
	if [[ -z ${path} ]]; then
		printf '    %-18s %s\n' "${name}" "missing"
		return 0
	fi
	ver="$(_tool_version "${name}" "${path}")"
	printf '    %-18s %-12s %s\n' "${name}" "${ver}" "${path}"
	# The lint gate's module, which the pwsh step installs with it.
	if [[ ${name} == pwsh && ${ver} != "does not run" ]]; then
		# shellcheck disable=SC2016  # $m is PowerShell's, not bash's
		ver="$("${path}" -NoProfile -NonInteractive -Command \
			'$m = Get-Module -ListAvailable PSScriptAnalyzer | Select-Object -First 1; if ($m) { $m.Version.ToString() }' \
			2>/dev/null || true)"
		printf '    %-18s %s\n' "  PSScriptAnalyzer" "${ver:-missing}"
	fi
}

_installed_report() {
	local row name seen=" "
	# Off in the test suite: it runs every tool's --version, and a test whose
	# stub ssh records its calls would record `-V` instead.
	[[ ${JRX_INSTALLED_REPORT:-${JB_INSTALLED_REPORT:-1}} == 0 ]] && return 0
	if [[ ${DRY_RUN} -eq 1 ]]; then
		_say "installed (as of now: this dry run changed nothing)"
	else
		_say "installed"
	fi
	while IFS= read -r row; do
		name="${row#* }"
		_report_cmd "${name}"
		seen="${seen}${name} "
	done < <(_baseline_report_rows)
	for name in "${_REPORT_EXTRA[@]}"; do
		[[ ${seen} == *" ${name} "* ]] && continue
		_report_cmd "${name}"
	done
}

# _ssh_github_check KEY -- ask GitHub whether it accepts KEY, and put the
# answer in the summary. A key that exists is not a key that works: until it
# is on the account every clone over ssh fails, and that failure used to be
# the first sign. `ssh -T git@github.com` answers "Hi <user>! You've
# successfully authenticated" for a registered key (exit 1: no shell) and
# "Permission denied (publickey)" for one that is not.
#
# -i with IdentitiesOnly, so the answer is about THIS key and not whatever
# the agent holds; BatchMode, so a passphrase prompt cannot hang the run. A
# passphrase-protected key that is not in the agent cannot be tested that
# way, and is reported as exactly that, never as "not registered".
# JRX_SSH_GITHUB_CHECK=0 turns the check off (the test suite, offline boxes).
_ssh_github_check() {
	local key="$1" out user
	[[ ${JRX_SSH_GITHUB_CHECK:-${JB_SSH_GITHUB_CHECK:-1}} == 0 ]] && return 0
	if [[ ${DRY_RUN} -eq 1 ]]; then
		_info "would test ${key} against git@github.com"
		return 0
	fi
	if ! _have ssh; then
		_result "github:  not tested (no ssh client)"
		return 0
	fi
	out="$(ssh -T -i "${key}" -o IdentitiesOnly=yes -o BatchMode=yes \
		-o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
		git@github.com 2>&1 || true)"
	local hi_re="Hi ([^!]+)! You.ve successfully authenticated"
	if [[ ${out} =~ ${hi_re} ]]; then
		user="${BASH_REMATCH[1]}"
		_info "GitHub accepts ${key} (account ${user})"
		_result "github:  ok (${key##*/} authenticates as ${user})"
	elif [[ ${out} == *"Permission denied"* ]]; then
		if _have ssh-keygen && ! ssh-keygen -y -P '' -f "${key}" >/dev/null 2>&1 &&
			! { ssh-add -L 2>/dev/null | grep -F -- "$(cut -d' ' -f2 "${key}.pub")" >/dev/null; }; then
			_info "${key} has a passphrase and is not in ssh-agent, so it cannot be tested unattended"
			_info "test it by hand: ssh -T -i ${key} git@github.com"
			_result "github:  not tested (passphrase: ssh-add ${key}, then ssh -T git@github.com)"
		else
			_warn "GitHub does not accept ${key} — add it: gh ssh-key add ${key}.pub --title '${key##*/}'"
			_result "github:  NOT registered (gh ssh-key add ${key}.pub --title '${key##*/}')"
		fi
	else
		_warn "could not ask GitHub about ${key}: ${out##*$'\n'}"
		_result "github:  not tested (github.com unreachable over ssh)"
	fi
}

# _macos_box_name -- macOS: set _MAC_NAME to this box's name, pinning it
# first when nothing has (#225); return 1 when macOS will not say. A
# variable, not printed: the step's own messages go to stdout.
#
# A Mac with no HostName set takes its hostname from the network: one read
# `mac-mini.lan` during setup and `My-Mac-mini.local` hours later. The
# box key is named after it, and ssh's %l (sync-ssh-hosts.sh's
# `IdentityFile ~/.ssh/%l`) expands to it, so the key stopped matching.
# Both read HostName once it is set, so it is set to LocalHostName -- the
# Bonjour name, from the Computer Name, which no network changes --
# lowercased, which is how Tailscale names the node too. A HostName already
# set is the owner's and is left alone. Setting it needs sudo.
_MAC_NAME=""
_macos_box_name() {
	local name
	if name="$(scutil --get HostName 2>/dev/null)" && [[ -n ${name} ]]; then
		_MAC_NAME="${name%%.*}"
		return 0
	fi
	name="$(scutil --get LocalHostName 2>/dev/null)" || return 1
	name="$(printf '%s' "${name}" | tr '[:upper:]' '[:lower:]')"
	[[ -n ${name} ]] || return 1
	_info "pinning this Mac's hostname to ${name}: unset, it follows the network"
	_sudo_init
	if ! _priv scutil --set HostName "${name}"; then
		_warn "could not set HostName -- the key is still named ${name}"
	fi
	_MAC_NAME="${name}"
}

# Markers around the github.com block _macos_github_identity owns in
# ~/.ssh/config; everything outside them is the user's.
_SSH_GH_BEGIN="# >>> just-runit: github.com key (setup-system) >>>"
_SSH_GH_END="# <<< just-runit: github.com key (setup-system) <<<"
# As releases up to 0.25 wrote them; such a block is replaced like our own.
_SSH_GH_OLD_BEGIN="# >>> just-bashit: github.com key (setup-system) >>>"
_SSH_GH_OLD_END="# <<< just-bashit: github.com key (setup-system) <<<"

# _macos_github_identity KEY -- macOS: have ssh offer KEY to github.com
# (#225). On Linux bashrc.sh loads host-named keys into the agent; a Mac's
# login shell is zsh, which reads profile.sh and never bashrc.sh, and ssh on
# its own tries only the id_* names. So the box key reached no agent and git
# over ssh failed. An IdentityFile in ~/.ssh/config works for every shell,
# interactive or not.
#
# KEY first, then every one of ssh's default id_* keys that exists: an
# IdentityFile for a host REPLACES ssh's defaults there, and the lines
# accumulate, so listing them keeps an id_ed25519 that works today working
# whichever key GitHub knows. No asking GitHub first: a passphrase key
# cannot be tested unattended, and the box key would never be named.
#
# Kept between markers and rewritten in place, so a second run changes
# nothing. Left alone, with a warning: a `Host github.com` the user wrote, a
# symlinked config (a dotfile manager owns it, and mv would replace the
# link with a file), and markers that do not pair (rewriting would drop
# everything after an orphan begin marker). No IdentitiesOnly: a key the
# agent holds is still tried first.
_macos_github_identity() {
	local key="$1" cfg="${HOME}/.ssh/config" kept=""
	if [[ ${DRY_RUN} -eq 1 ]]; then
		_info "would point github.com at ${key} in ${cfg}"
		return 0
	fi
	if [[ -L ${cfg} ]]; then
		_warn "${cfg} is a symlink -- add to it: Host github.com / IdentityFile ${key}"
		return 0
	fi
	if [[ -f ${cfg} ]]; then
		# Exit 3: a marker out of turn, or a begin never closed.
		local rc=0
		kept="$(awk -v b="${_SSH_GH_BEGIN}" -v e="${_SSH_GH_END}" \
			-v ob="${_SSH_GH_OLD_BEGIN}" -v oe="${_SSH_GH_OLD_END}" '
			$0 == b || $0 == ob { if (skip) exit 3; skip = 1; next }
			$0 == e || $0 == oe { if (!skip) exit 3; skip = 0; next }
			!skip
			END { if (skip) exit 3 }' "${cfg}")" || rc=$?
		if [[ ${rc} -eq 3 ]]; then
			_warn "${cfg} has an unpaired just-runit marker -- leaving it; fix the markers and re-run"
			return 0
		elif [[ ${rc} -ne 0 ]]; then
			_warn "could not read ${cfg} -- leaving it"
			return 0
		fi
		if grep -qiE '^[[:space:]]*Host[[:space:]]+(.*[[:space:]])?github\.com([[:space:]]|$)' \
			<<<"${kept}"; then
			_info "${cfg} already has a Host github.com entry -- leaving it"
			return 0
		fi
	fi
	local block def
	block="$(printf '%s\nHost github.com\n    IdentityFile "%s"' \
		"${_SSH_GH_BEGIN}" "${key}")"
	# ssh_config(5)'s default IdentityFile list, in its order.
	for def in id_rsa id_ecdsa id_ecdsa_sk id_ed25519 id_ed25519_sk id_xmss id_dsa; do
		def="${HOME}/.ssh/${def}"
		[[ ${def} != "${key}" && -r ${def} ]] || continue
		block="$(printf '%s\n    IdentityFile "%s"' "${block}" "${def}")"
	done
	block="$(printf '%s\n%s' "${block}" "${_SSH_GH_END}")"
	local tmp="${cfg}.jb-tmp"
	if ! {
		if [[ -n ${kept} ]]; then printf '%s\n\n' "${kept}"; fi
		printf '%s\n' "${block}"
	} >"${tmp}" || ! chmod 0600 "${tmp}" || ! mv -f -- "${tmp}" "${cfg}"; then
		rm -f -- "${tmp}"
		_warn "could not write ${cfg} -- git over ssh may not find ${key}"
		return 0
	fi
	_info "github.com uses ${key} (${cfg})"
}

# _ssh_gh_register KEY TITLE -- add KEY's public half to the GitHub account gh
# is signed in to, so a new key needs no copy-paste. Returns 0 when GitHub has
# the key afterwards, 1 when the caller should print the command instead.
#
# Sign-in opens a browser, so it runs only at a terminal and never under
# --yes: an unattended run says what to run and carries on. --skip-ssh-key
# stops gh's own key prompt, which would otherwise ask for the same upload a
# second time. A key GitHub already has is matched on its base64 blob, not its
# title, so a renamed key is not added twice.
_ssh_gh_register() {
	local key=$1 title=$2 blob
	_have gh || return 1
	blob="$(cut -d' ' -f2 "${key}.pub")"
	if ! gh auth status >/dev/null 2>&1; then
		if [[ ${ASSUME_YES} -eq 1 || ! -t 0 ]]; then
			return 1
		fi
		_info "signing in to GitHub, so the key can be added"
		_info "a one-time code opens in your browser; no key prompt follows"
		gh auth login -h github.com -p ssh -w --skip-ssh-key || return 1
	fi
	if grep -qF -- "${blob}" <<<"$(gh ssh-key list 2>/dev/null)"; then
		_info "GitHub already has ${key}.pub"
		return 0
	fi
	if ! gh ssh-key list >/dev/null 2>&1; then
		_info "adding the admin:public_key scope (one-time code in your browser)"
		gh auth refresh -h github.com -s admin:public_key || return 1
		# The list could not be read before the scope was added, so the
		# check above saw nothing: ask again, or a key GitHub already has
		# is reported as needing a hand-add.
		if grep -qF -- "${blob}" <<<"$(gh ssh-key list 2>/dev/null)"; then
			_info "GitHub already has ${key}.pub"
			return 0
		fi
	fi
	gh ssh-key add "${key}.pub" --title "${title}" || return 1
	_info "added ${key}.pub to GitHub as '${title}'"
}

# ssh — directory permissions, then a key if the user has none.
step_ssh() {
	_head "ssh — agent keys"

	# Permissions and the existing-key check come first because neither needs
	# ssh-keygen: a machine with openssh-client absent but keys already synced
	# into place still wants its 0700, and still must not be told it is being
	# skipped. Only generation requires the binary.
	local dir="${HOME}/.ssh"
	_run mkdir -p "${dir}"
	_ssh_harden "${dir}"

	local name="${KEY_NAME}"
	if [[ -z ${name} ]] && _on_macos && _macos_box_name; then
		name="${_MAC_NAME}"
	fi
	if [[ -z ${name} ]]; then
		name="$(ssh-key-name)"
	fi
	local key="${dir}/${name}"

	# Any private key with a matching .pub counts; a machine that already
	# has an identity does not need another one. The one GitHub is asked
	# about is the box key when it is among them, else the last one found.
	local pub found=""
	for pub in "${dir}"/*.pub; do
		[[ -r ${pub} ]] || continue
		[[ -r ${pub%.pub} ]] || continue
		found="${pub%.pub}"
		_log "found key ${found}"
	done

	if [[ -n ${found} ]]; then
		[[ -r ${key} && -r ${key}.pub ]] && found="${key}"
		_info "existing key(s) found in ${dir} — not generating another"
		_result "ssh:     ok (existing key)"
		_ssh_github_check "${found}"
		if _on_macos; then _macos_github_identity "${found}"; fi
		return 0
	fi

	# On WSL, one key per BOX, not per distro. Distros do not share a
	# filesystem, so each one used to generate its own key under the same
	# name and comment -- three different `user@laptop` keys on one
	# machine, indistinguishable on GitHub (2026-10-03). The Windows profile
	# is the one place every distro on the box can read, and where the box
	# key already lives once ssh-to-windows has published it, so it is
	# adopted from there before anything is generated. Needs no ssh-keygen.
	local win_home=""
	if _on_wsl && win_home="$(win-home)" &&
		[[ -r "${win_home}/.ssh/${name}" && -r "${win_home}/.ssh/${name}.pub" ]]; then
		_info "adopting this box's key from ${win_home}/.ssh/${name}"
		_run cp -- "${win_home}/.ssh/${name}" "${key}"
		_run cp -- "${win_home}/.ssh/${name}.pub" "${key}.pub"
		_run chmod 0600 "${key}"
		_run chmod 0644 "${key}.pub"
		_result "ssh:     ok (box key from Windows: ${key})"
		_ssh_github_check "${key}"
		return 0
	fi

	if ! _have ssh-keygen; then
		_info "ssh-keygen not installed — skipping key generation"
		_result "ssh:     skipped (no ssh-keygen)"
		return 0
	fi

	_info "generating ed25519 key ${key}"
	if [[ ${ASSUME_YES} -eq 1 ]]; then
		_warn "--yes: creating the key with an EMPTY passphrase"
		_run ssh-keygen -q -t ed25519 -C "$(id -un)@${name}" \
			-f "${key}" -N ""
	else
		_info "you will be prompted for a passphrase (empty = no passphrase)"
		_run ssh-keygen -t ed25519 -C "$(id -un)@${name}" -f "${key}"
	fi

	if [[ ${DRY_RUN} -eq 0 && -r "${key}.pub" ]]; then
		# Still explicit: the sweep above ran before this key existed.
		_run chmod go-rwx "${key}"
		if ! _ssh_gh_register "${key}" "${name}"; then
			_say ""
			_info "public key — add it to GitHub:"
			_say ""
			cat "${key}.pub"
			_say ""
			_info "gh ssh-key add ${key}.pub --title '${name}'"
		fi
	fi

	# A new box key on WSL goes to the Windows profile at once, so the next
	# distro adopts it (above) instead of minting another. ssh-to-windows
	# owns the copy and the NTFS ACL Windows OpenSSH insists on.
	if [[ -n ${win_home} ]]; then
		local publisher
		if publisher="$(_asset ssh-to-windows.sh)"; then
			local pub_args=(--key "${name}")
			[[ ${DRY_RUN} -eq 1 ]] && pub_args+=(--dry-run)
			_info "publishing ${name} to ${win_home}/.ssh for this box's other distros"
			bash "${publisher}" "${pub_args[@]}" ||
				_warn "could not publish ${name} to Windows — run ssh-to-windows.sh --key ${name}"
		else
			_warn "ssh-to-windows.sh unavailable — ${name} stays in this distro only"
		fi
	fi
	_result "ssh:     ok (created ${key})"
	_ssh_github_check "${key}"
	if _on_macos; then _macos_github_identity "${key}"; fi
}

# ---------------------------------------------------------------------------
# sshd — Windows' own OpenSSH server as a boot-time service, driven from WSL.
#
# An ssh server inside WSL2 dies with the WSL VM, and the VM stops on its own
# when idle or after a crash -- so the machine is unreachable at exactly the
# moments you need to reach it. Windows' sshd is a service that starts at
# boot whether or not WSL ever does, and `wsl` is one command away from it.
#
# The work is windows-sshd.ps1, which has to run elevated. This step copies
# it to the Windows temp directory (an elevated process cannot be relied on
# to read \\wsl.localhost paths) and runs it by windows.sh's
# win-admin-route (#184): directly when this shell is already elevated,
# over the admin ssh channel when there is one, else through a UAC prompt
# (Start-Process -Verb RunAs) -- except under --yes, which never prompts and
# skips the step instead. It waits, and relays the script's log -- the
# elevated window is hidden, so without the log a failure would be
# invisible.
#
# It runs from WSL, where a Windows path becomes a local one with wslpath.
#
# Nothing is quoted across a process boundary. The elevated body is written
# to run.ps1 and the UAC hop to launch.ps1, both beside the copied script;
# each finds its neighbours through $PSScriptRoot, so no path is spliced
# into PowerShell, and powershell.exe gets only `-File launch.ps1` -- one
# plain argument. The alternative, a command string, crosses bash, the
# outer command line and Start-Process's argument list, and each has its
# own quoting rule (a bash quirk broke it on macOS, gh-69's CI).
# WaitForExit rather than Start-Process -Wait: in Windows PowerShell -Wait
# also waits for every descendant, and the MSI installs this triggers can
# leave one running -- an outer wait that then never returns.
# ---------------------------------------------------------------------------

# _sshd_github_user — whose keys to authorize: --github-user, else the
# account gh is signed in to. Printed, or return 1 when neither is known.
_sshd_github_user() {
	local u="${SSHD_GITHUB_USER}"
	if [[ -z ${u} ]] && _have gh; then
		u="$(gh api user --jq .login 2>/dev/null || true)"
	fi
	[[ -n ${u} ]] || return 1
	printf '%s\n' "${u}"
}

# _sshd_failed LOG DEFAULT — the summary line for a failed run: the reason
# windows-sshd.ps1 stopped on when it names one in LOG, else DEFAULT. The
# script starts that refusal "reboot pending:" (Install-SshdCapability).
_sshd_failed() {
	local why="$2"
	if grep -q 'reboot pending:' "$1" 2>/dev/null; then
		why="Windows reboot pending: reboot, then re-run setup-system -s sshd"
	fi
	_result "sshd:    failed (${why})"
}

step_sshd() {
	if _on_macos; then
		_head "sshd — macOS Remote Login, key-only"
		_sshd_macos
		return 0
	fi
	_head "sshd — Windows OpenSSH server, started at boot"
	_sshd_server
}

# ---------------------------------------------------------------------------
# sshd on macOS -- Remote Login, which is macOS's own OpenSSH server.
#
# launchd starts sshd for each connection once Remote Login is on, so there
# is no service to keep alive and a new sshd_config takes effect on the next
# connection with no restart. Three things, each skipped when already so:
#
#   1. github.com/<user>.keys are added to ~/.ssh/authorized_keys (any key
#      already there stays). Unlike Windows nothing re-reads them later;
#      re-running this step is the refresh.
#   2. Remote Login is turned on (systemsetup). Its state is read from
#      launchd without sudo. macOS refuses the switch to a terminal without
#      Full Disk Access, and systemsetup may still exit 0 then, so the state
#      is read again afterwards rather than trusting the exit status.
#   3. Password and keyboard-interactive login are turned off, by a drop-in
#      in /etc/ssh/sshd_config.d. sshd keeps the FIRST value it reads for a
#      setting, and macOS's own drop-in is 100-macos.conf, so this one is
#      named to sort before it. Only with a key in authorized_keys: turning
#      passwords off with no key to log in with locks the user out. The file
#      is checked with `sshd -t` and removed again if sshd rejects it.
#
# --sshd-allow has no macOS meaning: its firewall filters by application,
# not by address, so it is reported and otherwise ignored.
#
# JRX_SSHD_CONFIG_D, JRX_SSHD_BIN and JRX_GITHUB_KEYS_BASE are the suite's: a
# test writes the drop-in into a scratch directory, checks it with a stub
# sshd and serves the keys itself.
# ---------------------------------------------------------------------------
_SSHD_MAC_DROPIN_NAME="050-just-runit.conf"
_SSHD_MAC_DROPIN="# just-runit setup-system: key-only ssh login. Delete this file to undo.
PasswordAuthentication no
KbdInteractiveAuthentication no"

# _macos_remote_login_on -- true when launchd has Remote Login enabled.
_macos_remote_login_on() {
	# "enabled" on current macOS; "false" (not disabled) on Monterey and
	# earlier.
	launchctl print-disabled system 2>/dev/null |
		grep -E '"com\.openssh\.sshd" => (enabled|false)' >/dev/null
}

# _ak_has_key FILE -- true when FILE holds at least one line ssh-keygen
# reads as a public key. Being non-empty is not that: a captive portal's
# HTML, a blank line or only comments would pass -s, and password login
# would then go off with nothing to log in with (the reviewer's repro).
_ak_has_key() {
	[[ -s $1 ]] && ssh-keygen -l -f "$1" >/dev/null 2>&1
}

# _sshd_macos_keys USER AK -- add github.com/USER.keys to AK, each line only
# when ssh-keygen reads it as a key, and print each added key's fingerprint
# so a mistyped --github-user shows whose keys went in. Prints the count
# last; returns 1 when the keys could not be fetched.
_sshd_macos_keys() {
	local user="$1" ak="$2" keys line added=0 one fp
	_curl_tls_init
	_curl_retry_opts_init
	keys="$(curl -fsSL "${_CURL_RETRY_OPTS[@]}" \
		"${_CURL_TLS[@]+"${_CURL_TLS[@]}"}" \
		"${JRX_GITHUB_KEYS_BASE:-${JB_GITHUB_KEYS_BASE:-https://github.com}}/${user}.keys")" || return 1
	mkdir -p "${ak%/*}"
	chmod 700 "${ak%/*}"
	touch "${ak}"
	chmod 600 "${ak}"
	one="$(mktemp "${TMPDIR:-/tmp}/jb-key.XXXXXX")"
	while IFS= read -r line; do
		[[ -n ${line} ]] || continue
		printf '%s\n' "${line}" >"${one}"
		if ! fp="$(ssh-keygen -l -f "${one}" 2>/dev/null)"; then
			_warn "not a public key, skipped: ${line:0:60}"
			continue
		fi
		if ! grep -qxF "${line}" "${ak}"; then
			printf '%s\n' "${line}" >>"${ak}"
			_info "added ${fp}" >&2
			added=$((added + 1))
		fi
	done <<<"${keys}"
	rm -f "${one}"
	printf '%s\n' "${added}"
}

_sshd_macos() {
	local ak="${HOME}/.ssh/authorized_keys"
	local dir="${JRX_SSHD_CONFIG_D:-${JB_SSHD_CONFIG_D:-/etc/ssh/sshd_config.d}}"
	local dropin="${dir}/${_SSHD_MAC_DROPIN_NAME}"
	local user="" n notes=()

	_sudo_init
	if [[ -n ${SSHD_ALLOW} ]]; then
		_warn "--sshd-allow is Windows-only: macOS's firewall filters by application, not address"
	fi

	# 1. The keys.
	if user="$(_sshd_github_user)"; then
		if [[ ! ${user} =~ ^[A-Za-z0-9-]+$ ]]; then
			_warn "not a GitHub user name: ${user}"
			_result "sshd:    failed (bad --github-user)"
			return 0
		fi
		if [[ ${DRY_RUN} -eq 1 ]]; then
			_info "would add github.com/${user}.keys to ${ak}"
		elif n="$(_sshd_macos_keys "${user}" "${ak}")"; then
			_info "github.com/${user}.keys: ${n} added to ${ak}"
			notes+=("keys from github.com/${user}.keys")
		else
			_warn "could not fetch github.com/${user}.keys"
			_result "sshd:    failed (no github.com/${user}.keys)"
			return 0
		fi
	else
		_info "no GitHub user (--github-user NAME, or sign in to gh): ${ak} kept as it is"
	fi

	# 2. Remote Login.
	if _macos_remote_login_on; then
		_info "Remote Login already on"
	else
		_info "turning on Remote Login"
		_priv systemsetup -setremotelogin on || true
		if [[ ${DRY_RUN} -eq 0 ]] && ! _macos_remote_login_on; then
			_warn "Remote Login is still off. macOS lets only a terminal with Full Disk Access switch it:"
			_warn "turn it on in System Settings > General > Sharing > Remote Login, then re-run"
			_result "sshd:    failed (Remote Login still off)"
			return 0
		fi
	fi

	# 3. Key-only.
	if [[ -r ${dropin} ]] && [[ "$(cat "${dropin}")" == "${_SSHD_MAC_DROPIN}" ]]; then
		_info "password login already off (${dropin})"
		notes+=("key-only")
	elif ! _ak_has_key "${ak}" && ! [[ ${DRY_RUN} -eq 1 && -n ${user} ]]; then
		_warn "no key in ${ak}: password login left on, so you are not locked out"
		notes+=("passwords still on: no authorized key")
	elif [[ ${DRY_RUN} -eq 1 ]]; then
		_info "would write ${dropin} (password login off), then check it with sshd -t:"
		printf '%s\n' "${_SSHD_MAC_DROPIN}" | sed 's/^/      /'
	else
		local tmp
		tmp="$(mktemp "${TMPDIR:-/tmp}/jb-sshd.XXXXXX")"
		printf '%s\n' "${_SSHD_MAC_DROPIN}" >"${tmp}"
		_info "turning password login off (${dropin})"
		if ! _priv install -m 0644 "${tmp}" "${dropin}"; then
			rm -f "${tmp}"
			_result "sshd:    failed (could not write ${dropin})"
			return 0
		fi
		rm -f "${tmp}"
		if ! _priv "${JRX_SSHD_BIN:-${JB_SSHD_BIN:-/usr/sbin/sshd}}" -t; then
			_priv rm -f "${dropin}"
			_warn "sshd rejected ${dropin}; removed it"
			_result "sshd:    failed (sshd -t rejected the drop-in)"
			return 0
		fi
		notes+=("key-only")
	fi

	if [[ ${DRY_RUN} -eq 1 ]]; then
		_result "sshd:    ok (dry run)"
		return 0
	fi
	local summary="Remote Login" note
	for note in "${notes[@]+"${notes[@]}"}"; do
		summary="${summary}, ${note}"
	done
	_result "sshd:    ok (${summary})"
}

_sshd_server() {
	# The Windows service, reached from a WSL distro through wslpath.
	local topath
	if _on_wsl; then
		topath=wslpath
	else
		_info "not Windows — on Linux enable the distro's own sshd unit"
		_result "sshd:    skipped (not Windows)"
		return 0
	fi

	local ps_exe cmd_exe c
	ps_exe="$(win-exe powershell.exe)" || ps_exe=""
	cmd_exe="$(win-exe cmd.exe)" || cmd_exe=""
	for c in "${ps_exe:-powershell.exe}" "${cmd_exe:-cmd.exe}" "${topath}"; do
		if [[ ${c} != */* ]] && ! _have "${c}"; then
			_warn "${c} not found — this step drives Windows from here"
			_result "sshd:    skipped (no ${c})"
			return 0
		fi
	done

	local user
	if ! user="$(_sshd_github_user)"; then
		_warn "no GitHub user: pass --github-user NAME, or sign in to gh"
		_result "sshd:    skipped (no GitHub user)"
		return 0
	fi
	# Both values are spliced into a PowerShell command. Checked against what
	# they can legitimately contain, so neither can carry a quote into it.
	if [[ ! ${user} =~ ^[A-Za-z0-9-]+$ ]]; then
		_warn "not a GitHub user name: ${user}"
		_result "sshd:    failed (bad --github-user)"
		return 0
	fi
	if [[ -n ${SSHD_ALLOW} && ! ${SSHD_ALLOW} =~ ^[0-9A-Za-z.:/,-]+$ ]]; then
		_warn "not an address list: ${SSHD_ALLOW}"
		_result "sshd:    failed (bad --sshd-allow)"
		return 0
	fi

	local ps1
	if ! ps1="$(_asset windows-sshd.ps1)"; then
		_result "sshd:    failed (windows-sshd.ps1 unavailable)"
		return 0
	fi

	local wtemp
	wtemp="$( (
		cd /mnt/c 2>/dev/null || true
		"${cmd_exe}" /c 'echo %TEMP%' 2>/dev/null
	) | tr -d '\r\n')" || wtemp=""
	if [[ -z ${wtemp} ]]; then
		_warn "could not resolve the Windows %TEMP% through cmd.exe"
		_result "sshd:    failed (no %TEMP%)"
		return 0
	fi
	local wdir="${wtemp}\\jb-windows-sshd"
	local dir
	dir="$("${topath}" -u "${wdir}")"

	# The same PowerShell pin the pwsh step installs on Linux, so every
	# machine this sets up runs one release. Both values were checked above
	# to hold no quote. The list is joined through ${sq} rather than an
	# escaped quote in the replacement, whose meaning changed across bash
	# releases.
	local ps_args="-GitHubUser '${user}' -PwshVersion '${_PS_VER}'"
	if [[ -n ${SSHD_ALLOW} ]]; then
		local sq="'"
		ps_args="${ps_args} -RemoteAddress ${sq}${SSHD_ALLOW//,/${sq},${sq}}${sq}"
	fi

	# How it elevates, first match wins: this shell already is; an elevated
	# ssh session to this machine's own sshd (every run after a box's first,
	# output streamed back live -- windows.sh says why); under --yes, not at
	# all (skipped: an unattended run must not sit on a hidden prompt); else
	# one UAC prompt.
	local how chan=""
	IFS=' ' read -r how chan <<<"$(win-admin-route "${ASSUME_YES}")"

	if [[ ${DRY_RUN} -eq 1 ]]; then
		case "${how}" in
		elevated) _info "would copy windows-sshd.ps1 to ${wdir} and run it here, already elevated, no prompt:" ;;
		ssh) _info "would copy windows-sshd.ps1 to ${wdir} and run it over the admin ssh channel (${chan}), no UAC prompt:" ;;
		skip)
			# shellcheck disable=SC2154  # assigned in windows.sh, sourced above
			_info "would skip it under --yes: ${WIN_NEEDS_ADMIN}"
			_result "sshd:    skipped (${WIN_NEEDS_ADMIN}) (dry run)"
			return 0
			;;
		*) _info "would copy windows-sshd.ps1 to ${wdir}, raise a UAC prompt and run, elevated:" ;;
		esac
		_info "  windows-sshd.ps1 ${ps_args}"
		_result "sshd:    ok (dry run)"
		return 0
	fi
	if [[ ${how} == skip ]]; then
		_warn "--yes never raises a UAC prompt, and this shell is not elevated"
		_result "sshd:    skipped (${WIN_NEEDS_ADMIN})"
		return 0
	fi

	mkdir -p "${dir}"
	cp "${ps1}" "${dir}/windows-sshd.ps1"
	rm -f "${dir}/log.txt"

	if [[ ${how} == ssh ]]; then
		_info "running over the admin ssh channel (${chan}) -- no UAC prompt"
		# The script is named by the far end's own $env:TEMP -- the same
		# user, so the same directory -- rather than a Windows path spliced
		# into the command. The session survives the sshd restart the script
		# ends with (measured on a WSL test machine).
		local rc=0
		# WIN_SSH_OPTS comes from windows.sh; ps_args expands HERE on purpose
		# (it was checked above to hold no quote). Teed to log.txt, errors
		# included, so the summary can name the reason the script stopped.
		# shellcheck disable=SC2154,SC2029
		ssh "${WIN_SSH_OPTS[@]}" "${chan}" \
			"& (Join-Path \$env:TEMP 'jb-windows-sshd\\windows-sshd.ps1') ${ps_args}" 2>&1 |
			tr -d '\r' | tee "${dir}/log.txt" || rc=$?
		if [[ ${rc} -eq 0 ]]; then
			_result "sshd:    ok (keys from github.com/${user}.keys, over ssh)"
		else
			_sshd_failed "${dir}/log.txt" "see above"
		fi
		return 0
	fi
	# The elevated window is hidden, so its whole output goes to log.txt.
	cat >"${dir}/run.ps1" <<-EOF
		\$log = Join-Path \$PSScriptRoot 'log.txt'
		try {
		    & (Join-Path \$PSScriptRoot 'windows-sshd.ps1') ${ps_args} *>&1 |
		        Out-File -FilePath \$log -Encoding utf8
		    exit 0
		} catch {
		    \$_ | Out-File -FilePath \$log -Append -Encoding utf8
		    exit 1
		}
	EOF
	# Start-Process joins -ArgumentList with spaces, so the one path in it
	# is quoted; a Windows path cannot itself hold a double quote. A
	# declined UAC prompt is a NON-terminating error: without Stop the
	# script runs on to `exit $null.ExitCode`, which is exit 0 -- success.
	cat >"${dir}/launch.ps1" <<-'EOF'
		$ErrorActionPreference = 'Stop'
		$run = Join-Path $PSScriptRoot 'run.ps1'
		$p = Start-Process powershell.exe -Verb RunAs -PassThru -WindowStyle Hidden `
		    -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$run`""
		$p.WaitForExit()
		exit $p.ExitCode
	EOF

	# Already elevated: run.ps1 itself, which this process's token runs
	# elevated; launch.ps1 is only the UAC hop.
	local entry=launch.ps1
	if [[ ${how} == elevated ]]; then
		entry=run.ps1
		_info "already elevated -- running it here, no UAC prompt"
	else
		_info "approve the UAC prompt on the Windows desktop to continue"
	fi
	local rc=0
	(
		cd /mnt/c 2>/dev/null || true
		"${ps_exe}" -NoProfile -ExecutionPolicy Bypass -File "${wdir}\\${entry}"
	) || rc=$?

	if [[ -r "${dir}/log.txt" ]]; then
		# Out-File's utf8 in Windows PowerShell writes a BOM; drop it and the
		# CRs so the relayed lines read like the rest of this output.
		sed -e '1s/^\xEF\xBB\xBF//' -e 's/\r$//' "${dir}/log.txt"
	fi
	if [[ ${rc} -eq 0 ]]; then
		_result "sshd:    ok (keys from github.com/${user}.keys)"
	elif [[ ! -r "${dir}/log.txt" && ${how} == elevated ]]; then
		_warn "run.ps1 did not start (exit ${rc})"
		_result "sshd:    failed (see above)"
	elif [[ ! -r "${dir}/log.txt" ]]; then
		_warn "the elevated run did not start — was the UAC prompt declined?"
		_result "sshd:    failed (not elevated)"
	else
		_sshd_failed "${dir}/log.txt" "see the log above"
	fi
}

# git — opinionated global defaults, none of which overwrite a choice the
# user has already made.
step_git() {
	_head "git — global defaults"

	if ! _have git; then
		_info "git not installed — skipping"
		_result "git:     skipped (no git)"
		return 0
	fi

	# key|value — a separator that cannot appear in a git config key.
	local pairs=()
	while IFS= read -r pair; do
		pairs+=("${pair}")
	done < <(_git_pairs)
	local pair key value current set_count=0
	for pair in "${pairs[@]}"; do
		key="${pair%%|*}"
		value="${pair#*|}"
		current="$(git config --global --get "${key}" 2>/dev/null || true)"
		if [[ -n ${current} ]]; then
			_log "${key} already set to ${current} — left alone"
			continue
		fi
		_info "git config --global ${key} ${value}"
		_run git config --global "${key}" "${value}"
		set_count=$((set_count + 1))
	done

	local who_count=0
	_git_identity user.name "${GIT_AUTHOR_NAME:-}" "your name" &&
		who_count=$((who_count + 1))
	_git_identity user.email "${GIT_AUTHOR_EMAIL:-}" "your email" &&
		who_count=$((who_count + 1))
	_result "git:     ok (${set_count} default(s) set, ${who_count} identity value(s) set)"
}

# _git_pairs -- the git step's "KEY|VALUE" list: _GIT_DEFAULTS, with a
# machine file's [git] value in place of a default's and its other keys
# after them. core.editor with no value means $EDITOR, else vi.
_git_pairs() {
	local d m key value found
	for d in "${_GIT_DEFAULTS[@]}"; do
		key="${d%%|*}"
		value="${d#*|}"
		for m in "${M_GIT[@]+"${M_GIT[@]}"}"; do
			[[ ${m%%|*} == "${key}" ]] && value="${m#*|}"
		done
		[[ ${key} == core.editor && -z ${value} ]] && value="${EDITOR:-vi}"
		printf '%s|%s\n' "${key}" "${value}"
	done
	for m in "${M_GIT[@]+"${M_GIT[@]}"}"; do
		found=0
		for d in "${_GIT_DEFAULTS[@]}"; do
			[[ ${d%%|*} == "${m%%|*}" ]] && found=1
		done
		[[ ${found} -eq 1 ]] || printf '%s\n' "${m}"
	done
}

# _git_identity KEY FROM_ENV LABEL — set a global identity value that is
# absent, taking it from the environment or, failing that, from the person.
#
# A fresh machine with no identity is not neutral: tools that decide what a
# machine is FOR from `git config --global user.email` see nothing and quietly
# do nothing, and the first commit fails or goes out under a guessed
# `user@host` address. So an unset value is filled rather than left for later,
# in this order:
#
#   1. already set globally -> left alone, like every default above;
#   2. GIT_AUTHOR_NAME / GIT_AUTHOR_EMAIL set -> used as-is (git's own names
#      for these, so a CI job or provisioning script already exporting them
#      needs nothing new);
#   3. stdin is a terminal and --yes was not given -> asked; an empty answer
#      skips, because a blank identity is worse than none;
#   4. otherwise -> a warning naming the exact command, never a guess.
#
# Global, not per-repo: a per-repo identity still overrides it wherever one
# is set, so this only fills the gap no repo covers.
#
# Returns 0 when it set a value, 1 otherwise, so the caller can count.
_git_identity() {
	local key="$1" value="$2" label="$3" current
	current="$(git config --global --get "${key}" 2>/dev/null || true)"
	if [[ -n ${current} ]]; then
		_log "${key} already set to ${current} — left alone"
		return 1
	fi

	if [[ -z ${value} ]]; then
		if [[ ${ASSUME_YES} -eq 1 || ! -t 0 ]]; then
			_warn "${key} is not set — run: git config --global ${key} \"${label}\""
			return 1
		fi
		if [[ ${DRY_RUN} -eq 1 ]]; then
			_info "would ask for ${label} (git ${key} is not set)"
			return 1
		fi
		read -r -p "    git ${key} is not set — ${label} (empty to skip): " \
			value || true
		if [[ -z ${value} ]]; then
			_warn "${key} left unset"
			return 1
		fi
	fi

	_info "git config --global ${key} ${value}"
	_run git config --global "${key}" "${value}"
}

# Directories a step put on THIS run's PATH that the calling shell lacks:
# the end of the run asks for a reload over them, and the jrx shell function
# puts each on the caller's PATH (its marker's `path` line).
_PATH_ADDED=()

# _path_add DIR -- put DIR first on this run's PATH, and record it in
# _PATH_ADDED, unless PATH already has it. For a directory an installer
# just wrote a tool into (uv, claude).
_path_add() {
	case ":${PATH}:" in
	*":$1:"*) ;;
	*)
		PATH="$1:${PATH}"
		_PATH_ADDED+=("$1")
		;;
	esac
	hash -r
}

# tools — uv, then this repo's pre-commit hooks if that applies here.
#
# uv comes from pkg.sh's install-uv, which get-jrx.sh and jrx share: winget
# on Windows, so ARM64 gets the native build from an emulated x64 shell
# (#171), astral's install.sh elsewhere. The directory it prints goes first
# on this run's PATH, so the hooks below and the installed report find uv.
step_tools() {
	_head "tools — dev bootstrap"

	local uv_dir
	if _have uv; then
		_info "uv already installed ($(uv --version 2>/dev/null || echo ok))"
	elif [[ ${DRY_RUN} -eq 1 ]]; then
		_info "would run: $(install-uv -n)"
	else
		_info "installing uv"
		if uv_dir="$(install-uv)"; then
			_path_add "${uv_dir}"
			_info "uv installed in ${uv_dir}"
		else
			_warn "uv was not installed"
		fi
	fi

	if [[ -f .pre-commit-config.yaml && -d .git ]]; then
		_info "installing pre-commit hooks in $(pwd)"
		if _have pre-commit; then
			_run pre-commit install
		elif _have uv; then
			_run uv tool run pre-commit install
		else
			_warn "neither pre-commit nor uv available — hooks not installed"
		fi
	else
		_log "no .pre-commit-config.yaml in a git repo here — hooks skipped"
	fi

	_result "tools:   ok"
}

# ---------------------------------------------------------------------------
# pwsh — native PowerShell 7, plus the PSScriptAnalyzer module the .ps1 lint
# gate needs.
#
# Unix side only, for now: install-deps has a winget section (#60), but this
# step does not route through it yet (#59), so on Windows it reports that it
# skipped rather than pretending to have done something.
#
# A native interpreter is what removes the WSL path-translation problem
# wholesale: with pwsh on PATH, Linux paths are passed through untouched
# instead of being rewritten with `wslpath -w` for pwsh.exe.
#
# The version is PINNED so an upgrade is one you chose, not whatever was
# released this morning. Bump it here.
# ---------------------------------------------------------------------------
_PS_VER="7.6.6"
# JRX_PWSH_DIR and JRX_PWSH_LINK_OSX are the suite's, so a test can install
# into a scratch directory.
_PWSH_DIR="${JRX_PWSH_DIR:-${JB_PWSH_DIR:-/opt/microsoft/powershell/7}}"
_PWSH_LINK="/usr/bin/pwsh"
# macOS keeps /usr/bin read-only (System Integrity Protection), so the link
# goes in /usr/local/bin -- which a non-login shell's PATH lacks there.
_PWSH_LINK_OSX="${JRX_PWSH_LINK_OSX:-${JB_PWSH_LINK_OSX:-/usr/local/bin/pwsh}}"

# The interpreter this step looks for and then drives. Named through a
# variable so a test can point it at an interpreter that is not there, or at
# a stub that is: PATH cannot express either, since /bin is a symlink to
# /usr/bin on Debian and a name removed from one is still found through the
# other. Every runner that already ships pwsh — GitHub's macOS and Windows
# images do — would otherwise take the "already installed" path and test
# nothing.
_PWSH_BIN="${JRX_PWSH:-${JB_PWSH:-pwsh}}"

# Why the step could not install anything here, phrased for the summary. An
# install helper returns 2 and sets this when the machine cannot have pwsh
# (no upstream build, no downloader), and 1 when it tried and
# the install itself failed — the summary must not call the first a failure.
_PWSH_SKIP=""

# uname is read through these so a test can pin a platform. PATH cannot do
# that job: hiding `pwsh` by editing PATH would hide it from the check AND
# from the install, so the test would pass with the feature deleted.
#
# Read inside the step, never at file scope: every other step — and --help —
# would otherwise die under `set -e` on a machine with no uname, which is
# what a PATH-restricted run is. An absent uname leaves the platform
# "unknown", and the step says so rather than guessing Linux.
_UNAME_S=""
_UNAME_M=""
_pwsh_uname_init() {
	_UNAME_S="${JRX_UNAME_S:-${JB_UNAME_S:-$(uname -s 2>/dev/null || echo unknown)}}"
	_UNAME_M="${JRX_UNAME_M:-${JB_UNAME_M:-$(uname -m 2>/dev/null || echo unknown)}}"
}

# ---------------------------------------------------------------------------
# _pwsh_arch — the PowerShell build name for this machine, DERIVED from
# uname rather than typed. Several of these boxes are arm64, and a hardcoded
# x64 tarball fails inside tar with a message that names neither the
# architecture nor the download.
# ---------------------------------------------------------------------------
_pwsh_arch() {
	case "${_UNAME_M}" in
	x86_64) printf 'x64\n' ;;
	aarch64 | arm64) printf 'arm64\n' ;;
	armv7l) printf 'arm32\n' ;;
	*) return 1 ;;
	esac
}

# ---------------------------------------------------------------------------
# _pwsh_install_tarball OS LINK — the pinned tarball for OS (linux or osx)
# into /opt, symlinked as LINK. Microsoft publishes both; each runs only on
# its own system, so a Linux tarball on a Mac would install a pwsh that
# cannot execute.
# ---------------------------------------------------------------------------
_pwsh_install_tarball() {
	local os="$1" link="$2" arch url tarball
	if ! arch="$(_pwsh_arch)"; then
		_warn "no PowerShell build for ${_UNAME_M}"
		_PWSH_SKIP="no build for ${_UNAME_M}"
		return 2
	fi
	if ! _have curl; then
		_warn "curl not installed — cannot download PowerShell"
		_PWSH_SKIP="no curl"
		return 2
	fi
	if ! _have tar; then
		_warn "tar not installed — cannot unpack PowerShell"
		_PWSH_SKIP="no tar"
		return 2
	fi

	url="https://github.com/PowerShell/PowerShell/releases/download/v${_PS_VER}/powershell-${_PS_VER}-${os}-${arch}.tar.gz"
	tarball="${TMPDIR:-/tmp}/powershell-${_PS_VER}-${os}-${arch}.tar.gz"

	_info "installing PowerShell ${_PS_VER} (${os}-${arch}) into ${_PWSH_DIR}"
	_curl_retry_opts_init
	_curl_tls_init
	if ! _run curl -sSL --fail "${_CURL_RETRY_OPTS[@]}" --connect-timeout 30 \
		"${_CURL_TLS[@]+"${_CURL_TLS[@]}"}" -o "${tarball}" "${url}"; then
		_warn "could not download ${url}"
		return 1
	fi

	_sudo_init
	# -f on the symlink, not a bare ln: re-running this step is how an
	# upgrade lands, and a second ln over an existing link is an error
	# rather than a no-op.
	if _priv mkdir -p "${_PWSH_DIR}" &&
		_priv tar zxf "${tarball}" -C "${_PWSH_DIR}" &&
		_priv chmod +x "${_PWSH_DIR}/pwsh" &&
		_priv mkdir -p "${link%/*}" &&
		_priv ln -sf "${_PWSH_DIR}/pwsh" "${link}"; then
		_run rm -f "${tarball}"
		# So the PSScriptAnalyzer install below finds it by name: over
		# `ssh mac cmd` PATH is /usr/bin:/bin:/usr/sbin:/sbin, and the
		# analyzer step said "pwsh: command not found" (Mac mini).
		_path_add "${link%/*}"
		return 0
	fi
	_warn "unpacking PowerShell failed"
	_run rm -f "${tarball}"
	return 1
}

# ---------------------------------------------------------------------------
# _pwsh_icu_apt — the ICU runtime's apt name, which Debian and Ubuntu version
# by soname (libicu76 on Debian 13, libicu74 on Ubuntu 24.04), so it is
# derived from apt's own lists rather than typed: a hardcoded name is right
# on exactly one release. The newest is taken; ICU sonames install side by
# side, so an older one already present is left alone.
#
# Prints nothing where there is no apt-cache, or where apt's lists are
# empty (a container that never ran `apt-get update`).
# ---------------------------------------------------------------------------
_pwsh_icu_apt() {
	_have apt-cache || return 0
	apt-cache pkgnames libicu 2>/dev/null |
		grep -E '^libicu[0-9]+$' | sort -V | tail -n 1 || true
}

# ---------------------------------------------------------------------------
# _pwsh_icu — the ICU runtime the Linux tarball needs and does not carry.
#
# .NET aborts at startup without it ("Couldn't find a valid ICU package
# installed on the system"), before PowerShell parses a single argument, so
# a pwsh unpacked onto a minimal Debian answered nothing: not --version, not
# the PSScriptAnalyzer probe, not the lint gate. Measured on a Debian 13
# WSL2 box, 2026-10-03.
#
# Runs on every Linux pass, not only after a fresh unpack: a pwsh installed
# by an earlier run that lacked this step is the box this fixes. It goes
# through install-deps like the baseline does, so the install, the dry run
# and sudo behave the same way. Names checked 2026-10-03: pacman `icu`,
# dnf `libicu`, apk `icu-libs` (Microsoft's per-distro dependency lists).
# zypper is absent deliberately: openSUSE versions the name too, with a
# suffix scheme not verified here, so install-deps says it has nothing for
# zypper rather than this step guessing.
# ---------------------------------------------------------------------------
_pwsh_icu() {
	local installer manifest apt_name rc=0
	installer="$(_asset install-deps.sh)" || {
		_warn "install-deps.sh unavailable — cannot install ICU"
		return 1
	}
	apt_name="$(_pwsh_icu_apt)"
	manifest="$(mktemp "${TMPDIR:-/tmp}/jb-icu.XXXXXX")"
	{
		if [[ -n ${apt_name} ]]; then
			printf '[icu.apt]\npackages = ["%s"]\n\n' "${apt_name}"
		fi
		printf '[icu.pacman]\npackages = ["icu"]\n\n'
		printf '[icu.dnf]\npackages = ["libicu"]\n\n'
		printf '[icu.apk]\npackages = ["icu-libs"]\n'
	} >"${manifest}"
	_install_manifest "${installer}" "${manifest}" \
		"the PowerShell runtime (ICU)" || rc=1
	rm -f "${manifest}"
	return "${rc}"
}

# _pwsh_starts — true when the interpreter actually runs. Being on PATH is
# not that: the tarball's pwsh resolves and then aborts without ICU, and an
# "already installed" that only checked PATH reported it as fine.
#
# The redirection is on the function, not the command: bash itself reports a
# child that aborted ("Aborted", with the whole command line), on its own
# stderr.
_pwsh_starts() {
	"${_PWSH_BIN}" -NoProfile -NonInteractive -Command 'exit 0'
} >/dev/null 2>&1

# _pwsh_glibc_old -- true when this machine's glibc is too old for the
# tarball, with the reason in _PWSH_SKIP. Only Linux arm64 has such a limit
# in practice: PowerShell's own libpsl-native.so asks for GLIBC_2.33 there
# and for 2.4 on x64, in 7.4, 7.5 and 7.6 alike, so no older pin helps (#83:
# EL8 has 2.28). getconf answers nothing on musl, which has no such version.
_pwsh_glibc_old() {
	local ver
	[[ ${_UNAME_S} == Linux ]] || return 1
	[[ "$(_pwsh_arch)" == arm64 ]] || return 1
	ver="$(getconf GNU_LIBC_VERSION 2>/dev/null)" || return 1
	ver="${ver#glibc }"
	[[ ${ver} =~ ^([0-9]+)[.]([0-9]+) ]] || return 1
	((BASH_REMATCH[1] * 1000 + BASH_REMATCH[2] < 2033)) || return 1
	_PWSH_SKIP="PowerShell on arm64 needs glibc 2.33, this system has ${ver}"
}

# ---------------------------------------------------------------------------
# _pwsh_analyzer — the module `make lint-psscriptanalyzer` requires. It fails
# loudly when the module is absent, deliberately: an analyzer that never ran
# has checked nothing.
#
# -Scope CurrentUser needs no elevation. The Get-Module probe is what keeps
# this idempotent — Install-Module -Force reinstalls over the network every
# time it is asked, however recent the copy on disk.
# ---------------------------------------------------------------------------
_pwsh_analyzer() {
	if _have "${_PWSH_BIN}" && "${_PWSH_BIN}" -NoProfile -Command \
		'if (Get-Module -ListAvailable -Name PSScriptAnalyzer) { exit 0 } else { exit 1 }' \
		>/dev/null 2>&1; then
		_info "PSScriptAnalyzer already installed"
		return 0
	fi
	_info "installing PSScriptAnalyzer"
	_run "${_PWSH_BIN}" -NoProfile -Command \
		"Install-Module PSScriptAnalyzer -Scope CurrentUser -Force"
}

step_pwsh() {
	_head "pwsh — PowerShell and PSScriptAnalyzer"
	_pwsh_uname_init

	# First of all, so that nothing is downloaded for it: 0.28.0 installed a
	# pwsh here that aborts. One that does start is somebody's own build.
	if _pwsh_glibc_old && ! { _have "${_PWSH_BIN}" && _pwsh_starts; }; then
		_warn "${_PWSH_SKIP}"
		_result "pwsh:    skipped (${_PWSH_SKIP})"
		return 0
	fi

	# Before the PATH check, so a pwsh an earlier run left unable to start
	# gets its runtime too. A failure here is reported by _pwsh_starts below,
	# which is the check that matters.
	if [[ ${_UNAME_S} == Linux ]]; then
		_pwsh_icu || _warn "the ICU install failed — pwsh may not start"
	fi

	# The macOS link's directory, which `ssh mac cmd` leaves off PATH:
	# without it every re-run installed pwsh again.
	if [[ ${_UNAME_S} == Darwin && -d ${_PWSH_LINK_OSX%/*} ]]; then
		_path_add "${_PWSH_LINK_OSX%/*}"
	fi

	local rc=0
	if _have "${_PWSH_BIN}"; then
		if ! _pwsh_starts; then
			_warn "pwsh is installed but does not start — run it to see why"
			_result "pwsh:    failed (does not start)"
			return 0
		fi
		_info "pwsh already installed ($("${_PWSH_BIN}" --version))"
	else
		case "${_UNAME_S}" in
		# macOS too, from Microsoft's osx tarball at the same pin: Homebrew
		# dropped its powershell cask (found on a fresh Mac, 2026-11-07),
		# and a cask would follow brew's version rather than this pin.
		Linux) _pwsh_install_tarball linux "${_PWSH_LINK}" || rc=$? ;;
		Darwin) _pwsh_install_tarball osx "${_PWSH_LINK_OSX}" || rc=$? ;;
		*)
			# Not wired to install-deps' winget section yet (#59), so
			# there is nothing honest to do here but say so.
			_warn "no PowerShell recipe for ${_UNAME_S} — provision it with that system's own package manager"
			_PWSH_SKIP="${_UNAME_S}"
			rc=2
			;;
		esac
		case ${rc} in
		0) ;;
		2)
			_result "pwsh:    skipped (${_PWSH_SKIP})"
			return 0
			;;
		*)
			_result "pwsh:    failed"
			return 0
			;;
		esac
		if [[ ${DRY_RUN} -eq 0 ]] && ! _pwsh_starts; then
			_warn "pwsh was installed but does not start — run it to see why"
			_result "pwsh:    failed (does not start)"
			return 0
		fi
	fi

	if _pwsh_analyzer; then
		_result "pwsh:    ok"
	else
		_warn "PSScriptAnalyzer was not installed"
		_result "pwsh:    failed (PSScriptAnalyzer)"
	fi
}

# ---------------------------------------------------------------------------
# claude — Claude Code, by one of the installers Anthropic's setup page
# recommends (https://code.claude.com/docs/en/setup).
#
# Off native Windows only: install.sh, which puts the binary in ~/.local/bin,
# which the shell step has already put on PATH. Native Windows is
# setup-system.ps1, whose claude step uses winget (Anthropic.ClaudeCode) and
# falls back to install.ps1.
# ---------------------------------------------------------------------------
_CLAUDE_INSTALL_SH="https://claude.ai/install.sh"

step_claude() {
	_head "claude — Claude Code"

	if _have claude; then
		_info "claude already installed"
		_result "claude:  ok (already installed)"
		return 0
	fi
	if ! _have curl; then
		_warn "curl not installed — cannot install Claude Code"
		_result "claude:  skipped (no curl)"
		return 0
	fi

	_info "installing Claude Code"
	if [[ ${DRY_RUN} -eq 1 ]]; then
		_info "would run: curl -fsSL ${_CLAUDE_INSTALL_SH} | bash"
		_result "claude:  ok (dry run)"
		return 0
	fi
	_curl_tls_init
	if curl -fsSL "${_CURL_TLS[@]+"${_CURL_TLS[@]}"}" "${_CLAUDE_INSTALL_SH}" | bash; then
		_info "run 'claude' to sign in"
		_result "claude:  ok (installed)"
	else
		_warn "the Claude Code installer failed"
		_result "claude:  failed"
	fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

if [[ -n ${TEMPLATE} ]]; then
	# A PowerShell profile is not sh. `--template-profile $PROFILE` typed in
	# pwsh hands a .ps1 path, and writing the POSIX template there makes
	# every new PowerShell session start with a wall of parse errors. So the
	# target decides: a .ps1 path, or stdout read by a PowerShell caller,
	# gets the PowerShell profile template.
	if [[ ${TEMPLATE} == profile-template.sh ]]; then
		# Bracketed, not ${TEMPLATE_PATH,,}: macOS's bash 3.2 has no case
		# conversion, and $PROFILE on Windows can end .PS1.
		case "${TEMPLATE_PATH}" in
		*.[Pp][Ss]1) TEMPLATE="profile-template.ps1" ;;

		esac
	fi
	_src="$(_asset "${TEMPLATE}")"
	if [[ ${TEMPLATE_PATH} == "-" ]]; then
		cat "${_src}"
	else
		cat "${_src}" >"${TEMPLATE_PATH}"
		echo "wrote ${TEMPLATE_PATH}" >&2
	fi
	exit 0
fi

# ---------------------------------------------------------------------------
# The machine file (just-runit#2).
# ---------------------------------------------------------------------------

# _machine_key TABLE KEY -- the KIND _MACHINE_KEYS gives TABLE.KEY, or
# status 1 when it allows no such key.
_machine_key() {
	local row t k kind
	for row in "${_MACHINE_KEYS[@]}"; do
		IFS=' ' read -r t k kind <<<"${row}"
		[[ $1 == "${t}" ]] || continue
		[[ ${k} == '*' || ${k} == "$2" ]] || continue
		printf '%s\n' "${kind}"
		return 0
	done
	return 1
}

# _machine_table TABLE -- what bootstrap.toml has a place for: "own" for
# setup-system's tables, "pkg" for a [GROUP.PM] group (or a package's own
# [GROUP.PM."name"] table), "other" for [project] and another tool's
# [tools.NAME], which their readers own. Status 1 for anything else.
_machine_table() {
	local t="$1" rest pm known
	case "${t}" in
	tools.setup-system | tools.setup-system.git) echo own ;;
	project | tools.*) echo other ;;
	*.*)
		rest="${t#*.}"
		pm="${rest%%.*}"
		# A loop, not a match against "${TOML_KNOWN_PMS[*]}": this script's
		# IFS joins that with newlines.
		# shellcheck disable=SC2154  # TOML_KNOWN_PMS is toml.sh's, sourced above
		for known in "${TOML_KNOWN_PMS[@]}"; do
			if [[ ${pm} == "${known}" ]]; then
				# [GROUP.PM] itself, or a package's own [GROUP.PM."name"].
				[[ ${rest} == "${pm}" ]] && echo pkg || echo other
				return 0
			fi
		done
		return 1
		;;
	*) return 1 ;;
	esac
}

# _machine_load FILE -- validate FILE and set M_* and the ssh/sshd variables
# a flag has not. Exits on the first refusal, before any step has run.
_machine_load() {
	local file="$1" records t k kind v want where
	records="$(toml-records <"${file}")" || {
		echo "error: ${file} is not a bootstrap.toml this can read" >&2
		exit 1
	}
	while IFS=$'\t' read -r t k kind v; do
		[[ -z ${t}${k} ]] && continue
		if [[ -z ${t} ]]; then
			echo "error: ${file}: '${k}' is outside any table" >&2
			exit 1
		fi
		if ! where="$(_machine_table "${t}")"; then
			echo "error: ${file}: [${t}] is not a bootstrap.toml table" >&2
			echo "       it may hold [tools.setup-system], [tools.setup-system.git]," >&2
			echo "       [project], [tools.NAME] and [GROUP.PM] for PM in:" \
				"$(IFS=' ' && echo "${TOML_KNOWN_PMS[*]}")" >&2
			exit 1
		fi
		case "${where}" in
		other) continue ;;
		pkg)
			# install-deps reads packages and cmd here, and nothing else.
			if [[ ${k} != packages && ${k} != cmd ]]; then
				echo "error: ${file}: [${t}] ${k} is not a package-group key (packages, cmd)" >&2
				exit 1
			fi
			M_GROUPS=1
			continue
			;;
		esac
		if ! want="$(_machine_key "${t}" "${k}")"; then
			echo "error: ${file}: [${t}] ${k} is not a setup-system setting" >&2
			echo "       [tools.setup-system] may hold: source steps skip key_name github_user sshd_allow" >&2
			exit 1
		fi
		case "${want}:${kind}" in
		array:a | array:e | string:s) ;;
		*)
			[[ ${want} == array ]] && want="an array" || want="a string"
			echo "error: ${file}: [${t}] ${k} must be ${want}" >&2
			exit 1
			;;
		esac
		case "${t}|${k}" in
		*'|steps')
			M_STEPS_SET=1
			[[ ${kind} == a ]] && M_STEPS="${M_STEPS:+${M_STEPS},}${v}"
			;;
		*'|skip')
			M_SKIP_SET=1
			[[ ${kind} == a ]] && M_SKIP="${M_SKIP:+${M_SKIP},}${v}"
			;;
		*'|key_name') [[ -n ${KEY_NAME} ]] || KEY_NAME="${v}" ;;
		*'|github_user') [[ -n ${SSHD_GITHUB_USER} ]] || SSHD_GITHUB_USER="${v}" ;;
		*'|sshd_allow') [[ -n ${SSHD_ALLOW} ]] || SSHD_ALLOW="${v}" ;;
		*'|source') ;;
		tools.setup-system.git'|'*) M_GIT+=("${k}|${v}") ;;
		esac
	done <<<"${records}"
}

# _machine_init -- a machine file holding exactly today's defaults: the
# default steps, nothing skipped, the git defaults, and the rest commented.
_machine_init() {
	local d steps=""
	for d in "${_STEPS_ALL[@]}"; do
		case " ${_STEPS_OPT_IN_STR} " in
		*" ${d} "*) continue ;;
		esac
		steps="${steps:+${steps}, }\"${d}\""
	done
	printf '%s\n' \
		"# setup.toml -- what \`jrx setup-system\` makes true on this machine." \
		"# Every value here is today's default: change one, or delete it to" \
		"# keep the default. A flag on the command line beats this file." \
		"# It is a bootstrap.toml: \`jrx install-deps\` reads its package groups." \
		"" "[tools.setup-system]" "steps = [${steps}]" "skip = []" \
		"# key_name = \"$(hostname 2>/dev/null || echo box)\"   # ssh key; default: this hostname" \
		"# github_user = \"you\"           # sshd authorizes github.com/you.keys" \
		"# sshd_allow = \"100.64.0.0/10\"  # addresses the firewall admits to port 22" \
		"" "[tools.setup-system.git]   # each set only where you have no value yet"
	for d in "${_GIT_DEFAULTS[@]}"; do
		if [[ ${d%%|*} == core.editor ]]; then
			# shellcheck disable=SC2016  # $EDITOR is text for the reader
			printf '# "core.editor" = "vi"   # default: $EDITOR, else vi\n'
		else
			printf '"%s" = "%s"\n' "${d%%|*}" "${d#*|}"
		fi
	done
	printf '%s\n' "" "# Packages beyond the baseline: any [GROUP.PM] group, as in a repo." \
		"# [machine.apt]" "# packages = [\"ripgrep\"]"
}

if [[ -n ${INIT_PATH} ]]; then
	if [[ ${INIT_PATH} == "-" ]]; then
		_machine_init
	else
		_machine_init >"${INIT_PATH}"
		echo "wrote ${INIT_PATH}" >&2
	fi
	exit 0
fi

# Which machine file, if any: the one named (a URL is fetched through
# just-runit, cached like any script), else the per-user default.
_MACHINE_DEFAULT="${XDG_CONFIG_HOME:-${HOME}/.config}/just-runit/setup.toml"
_machine_path=""
if [[ -n ${MACHINE_FILE} ]]; then
	case "${MACHINE_FILE}" in
	*://*)
		_runit="$(command -v just-runit || command -v jbx || true)"
		if [[ -z ${_runit} ]]; then
			echo "error: fetching ${MACHINE_FILE} needs just-runit on PATH" >&2
			exit 1
		fi
		_machine_path="$("${_runit}" -f "${MACHINE_FILE}")" || {
			echo "error: could not fetch ${MACHINE_FILE}" >&2
			exit 1
		}
		;;
	*)
		if [[ ! -f ${MACHINE_FILE} ]]; then
			echo "error: no machine file ${MACHINE_FILE}" >&2
			exit 1
		fi
		_machine_path="${MACHINE_FILE}"
		;;
	esac
elif [[ -f ${_MACHINE_DEFAULT} ]]; then
	_machine_path="${_MACHINE_DEFAULT}"
fi
[[ -n ${_machine_path} ]] && _machine_load "${_machine_path}"

# Resolve the step list: -s > the machine file > [tools.setup-system].steps
# > all. -x likewise beats the file's skip.
if [[ ${STEPS_EXPLICIT} -eq 0 && ${M_STEPS_SET} -eq 1 ]]; then
	STEPS_STR="${M_STEPS}"
	STEPS_EXPLICIT=1
fi
if [[ -z ${SKIP_STR} && ${M_SKIP_SET} -eq 1 ]]; then
	SKIP_STR="${M_SKIP}"
fi
if [[ ${STEPS_EXPLICIT} -eq 0 ]]; then
	_toml_steps=""
	_steps_toml="$(_find_bootstrap_toml)" || exit 1
	if [[ -n ${_steps_toml} ]]; then
		while IFS= read -r _s; do
			[[ -z ${_s} ]] && continue
			_toml_steps="${_toml_steps:+${_toml_steps},}${_s}"
		done < <(toml-get-array "tools" "setup-system" "steps" <"${_steps_toml}")
	fi
	if [[ -n ${_toml_steps} ]]; then
		STEPS_STR="${_toml_steps}"
	else
		STEPS_STR=""
		for _s in "${_STEPS_ALL[@]}"; do
			case " ${_STEPS_OPT_IN_STR} " in
			*" ${_s} "*) continue ;;
			esac
			STEPS_STR="${STEPS_STR:+${STEPS_STR},}${_s}"
		done
	fi
fi

# Validate before doing anything: a typo should not leave a machine half
# configured. Each comma-separated token is compared with each _STEPS_ALL
# element exactly, so a token holding a space ('sshd git', what PowerShell
# makes of an unquoted -s sshd,git) is named here as unknown rather than
# passing and then matching nothing in the run loop (#196). -s, -x and the
# bootstrap.toml steps all arrive through these two strings.
_known_step() {
	local s
	for s in "${_STEPS_ALL[@]}"; do
		[[ ${s} == "$1" ]] && return 0
	done
	return 1
}
IFS=',' read -r -a _step_tokens <<<"${STEPS_STR},${SKIP_STR}"
for _step in "${_step_tokens[@]+"${_step_tokens[@]}"}"; do
	[[ -z ${_step} ]] && continue
	if ! _known_step "${_step}"; then
		echo "error: unknown step '${_step}'" >&2
		echo "       known steps: ${_STEPS_ALL_STR}" >&2
		exit 1
	fi
done

_say "just-runit setup-system"
[[ ${DRY_RUN} -eq 1 ]] && _say "dry run — nothing will be changed"
if [[ -n ${_machine_path} ]]; then
	_say "machine file: ${_machine_path}"
	_info "steps: ${STEPS_STR:-none}"
	[[ -n ${SKIP_STR} ]] && _info "skip:  ${SKIP_STR}"
	[[ -n ${KEY_NAME} ]] && _info "ssh key name: ${KEY_NAME}"
	[[ -n ${SSHD_GITHUB_USER} ]] && _info "sshd github user: ${SSHD_GITHUB_USER}"
	[[ -n ${SSHD_ALLOW} ]] && _info "sshd allow: ${SSHD_ALLOW}"
	for _g in "${M_GIT[@]+"${M_GIT[@]}"}"; do
		_info "git ${_g%%|*} = ${_g#*|}"
	done
	[[ ${M_GROUPS} -eq 1 ]] && _info "package groups: installed by the deps step"
fi
_log "steps:  ${STEPS_STR}"
_log "skip:   ${SKIP_STR:-none}"
_log "prefix: ${PREFIX}"

# Run in canonical order rather than the order given, so dependencies
# between steps hold however the list was written.
_ran=0
for _step in "${_STEPS_ALL[@]}"; do
	case ",${STEPS_STR}," in
	*",${_step},"*) ;;
	*) continue ;;
	esac
	case ",${SKIP_STR}," in
	*",${_step},"*)
		_log "skipping ${_step} (--skip)"
		continue
		;;
	esac
	_ran=1
	"step_${_step}"
done

if [[ ${_ran} -eq 0 ]]; then
	echo "error: no steps selected" >&2
	exit 1
fi

# Not a step: it grants a privilege, so it runs only when asked for by
# name, never from a default run or bootstrap.toml.
if [[ ${OS_UPGRADE_NOPASS} -eq 1 ]]; then
	_os_upgrade_nopass
fi

_say ""
_say "summary"
for _r in "${_RESULTS[@]+"${_RESULTS[@]}"}"; do
	_say "    ${_r}"
done
_say ""
_installed_report
_say ""
# A tool in ~/.local/bin that the calling shell cannot find yet: uv and
# claude install there, and on a fresh box the PATH line that names it is
# exactly what this run just wrote.
case ":${PATH}:" in
*":${HOME}/.local/bin:"*) ;;
*)
	for _t in uv claude; do
		if [[ -x "${HOME}/.local/bin/${_t}" ]]; then
			_reload_because "${HOME}/.local/bin is not on this shell's PATH"
		fi
	done
	;;
esac
# And a directory a step put on this run's PATH: winget's Links, where it
# installed uv on Windows, reaches the USER PATH and so only new shells.
for _d in "${_PATH_ADDED[@]+"${_PATH_ADDED[@]}"}"; do
	_reload_because "${_d} is not on this shell's PATH"
done

if [[ ${#_RELOAD[@]} -gt 0 ]]; then
	# Run through the `jrx` shell function (jbx-shell.sh), which exported
	# JRX_CALLER_APPLIES: tell it what to apply, in its marker, and it sources
	# that into the very shell that ran us. Only just-runit's own files,
	# which are written to be sourced again. Anything else -- a direct run, a
	# script, a dry run -- gets the hint.
	if [[ ${JRX_CALLER_APPLIES:-${JB_CALLER_APPLIES:-0}} == 1 && ${DRY_RUN} -eq 0 ]]; then
		# The function's own path when it gave one; appended, as every
		# writer of the marker does (jbx-shell.sh).
		_mark="${JRX_RELOAD_MARKER:-${JB_RELOAD_MARKER:-$(jb_reload_marker)}}"
		mkdir -p "${_mark%/*}"
		{
			[[ -r "${PREFIX}/profile.sh" ]] && printf 'profile %s\n' "${PREFIX}/profile.sh"
			[[ -r "${PREFIX}/bashrc.sh" ]] && printf 'bashrc %s\n' "${PREFIX}/bashrc.sh"
			printf 'path %s\n' "${HOME}/.local/bin"
			for _d in "${_PATH_ADDED[@]+"${_PATH_ADDED[@]}"}"; do
				printf 'path %s\n' "${_d}"
			done
		} >>"${_mark}"
		_say "jrx applies this to your shell when setup-system exits:"
	else
		_say "open a new shell, or run: exec bash -l"
	fi
	for _r in "${_RELOAD[@]}"; do
		_say "    (${_r})"
	done
fi
