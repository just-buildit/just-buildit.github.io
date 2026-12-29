#!/bin/bash
# ############################################################################
# EXECUTABLE: install-deps.sh                                                #
# PACKAGE: just-runit                                                       #
# ############################################################################
set -euo pipefail
IFS=$'\n\t'

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${_SCRIPT_DIR}/toml.sh"
# shellcheck source=/dev/null
source "${_SCRIPT_DIR}/pkg.sh"
# shellcheck source=/dev/null
source "${_SCRIPT_DIR}/windows.sh"

DRY_RUN=0
VERBOSE=0
ASSUME_YES=0
SUDO_MODE="auto"
PROXY_URL=""
SECTION_OVERRIDE=""
GROUPS_STR=""
GROUPS_EXPLICIT=0
TEMPLATE=0
TEMPLATE_PATH="-"

read -r -d '' HELP <<-'EOF' || true
	Usage: install-deps.sh [OPTIONS] [DEPS_FILE]

	  Install system packages for the detected OS from a declarative TOML file.
	  Auto-detects the package manager from the OS. By default installs ALL
	  groups defined in the file.
	  Input resolution: DEPS_FILE arg > bootstrap.toml > stdin.
	  A legacy jb-deps.toml or jb.toml is refused: rename it to bootstrap.toml.

	  Section format — standard install:

	    [GROUP.PACKAGE_MANAGER]
	    packages = ["pkg1", "pkg2"]

	  Section format — custom command (escape hatch, overrides packages):

	    [GROUP.PACKAGE_MANAGER]
	    cmd = ["sudo", "apt-get", "install", "-y", "pkg=1.2.3"]

	  Examples:

	    [runtime.pacman]
	    packages = ["zeromq", "fftw"]

	    [dev.apt]
	    packages = ["build-essential", "cmake"]

	    [pinned.apt]
	    cmd = ["apt-get", "install", "-y", "libzmq3-dev=4.3.4-1"]

	  Supported package managers: apt, pacman, brew, dnf, zypper, apk,
	  winget.

	  The winget section, reached with -s winget from WSL (the Windows
	  side), DOES install, one package per invocation, skipping any id
	  `winget list` already finds. Package names there are winget ids, e.g.
	  "Python.Python.3.13". On native Windows there is no bash:
	  install-deps.ps1 reads the same [GROUP.winget] tables.

	  A winget package that provides Visual Studio workloads or components
	  names their ids in a table keyed by its id, probed with vswhere
	  instead of `winget list`:

	    [dev.winget."Microsoft.VisualStudio.BuildTools"]
	    vs_requires = ["Microsoft.VisualStudio.Workload.VCTools",
	                   "Microsoft.VisualStudio.Component.VC.Llvm.Clang"]

	  Absent, it is installed with --override "... --add <id>..."; present
	  without them, the VS Installer adds them (elevated).

	  Privilege escalation is DERIVED, not assumed: sudo is used only when
	  the manager needs root, the caller is not already root, and sudo is
	  on PATH. A root CI container therefore needs no flag and no sudo
	  package. --sudo / --no-sudo force it either way. `cmd` arrays are
	  still run verbatim — leave sudo out of them and they work in both.

	  Proxies come from the standard environment variables (http_proxy,
	  https_proxy, all_proxy, no_proxy, and their uppercase spellings), or
	  from --proxy. Every supported manager fetches over libcurl or reads
	  those names directly, so they are all that is needed — but sudo
	  RESETS the environment, so they are re-applied explicitly on the far
	  side of it rather than relying on the sudoers env_keep list.

	  Default groups: all groups found in the file. To restrict defaults,
	  set groups = [...] under [tools.install-deps] in bootstrap.toml.

	Options:
	  -h / --help              Show this message and exit.
	  -n / --dry-run           Print commands without executing them.
	  -v / --verbose           Print section, groups, and packages before acting.
	  -y / --yes               Never raise a UAC prompt. On Windows a step that
	                           needs admin runs in an elevated shell, or over
	                           the admin ssh channel, and is skipped otherwise.
	  -s / --section SECTION   Override auto-detected package manager.
	  -g / --groups  GROUP     Comma-separated groups to install (overrides all
	                           defaults; e.g. -g runtime or -g runtime,dev).
	       --no-sudo           Never prefix sudo (root containers, CI images
	                           with no sudo package installed).
	       --sudo              Always prefix sudo, even when already root.
	       --proxy URL         Proxy for package downloads. Overrides the
	                           environment; passed through sudo. Applies to
	                           http_proxy/https_proxy and their uppercase
	                           spellings. all_proxy and no_proxy are taken
	                           from the environment when already set.
	       --template [PATH]   Write a scaffold deps.toml to PATH (default: stdout).

	Arguments:
	  DEPS_FILE  Path to TOML file. Omit to auto-discover bootstrap.toml.
EOF

# ---------------------------------------------------------------------------
# Argument parsing — manual loop to support both short and long options.
# ---------------------------------------------------------------------------
DEPS_FILE=""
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
	-s | --section)
		SECTION_OVERRIDE="${2:?Option $1 requires an argument.}"
		shift 2
		;;
	-g | --groups)
		GROUPS_STR="${2:?Option $1 requires an argument.}"
		GROUPS_EXPLICIT=1
		shift 2
		;;
	--no-sudo)
		SUDO_MODE="no"
		shift
		;;
	--sudo)
		SUDO_MODE="yes"
		shift
		;;
	--proxy)
		PROXY_URL="${2:?Option $1 requires an argument.}"
		shift 2
		;;
	--template)
		TEMPLATE=1
		if [[ $# -gt 1 && "${2}" != -* ]]; then
			TEMPLATE_PATH="${2}"
			shift 2
		else
			TEMPLATE_PATH="-"
			shift
		fi
		;;
	--)
		# End of options: what follows is the deps file, even if it starts
		# with `-` -- taken exactly as the `*)` arm takes it (gh-248).
		shift
		[[ $# -eq 0 ]] || DEPS_FILE="${!#}"
		break
		;;
	-*)
		echo "Invalid option: $1"
		echo "${HELP}"
		exit 1
		;;
	*)
		DEPS_FILE="$1"
		shift
		;;
	esac
done

# ---------------------------------------------------------------------------
# _log: print to stderr when verbose is on.
# ---------------------------------------------------------------------------
_log() { [[ ${VERBOSE} -eq 1 ]] && echo "$*" >&2 || true; }

# ---------------------------------------------------------------------------
# _template: emit a scaffold deps.toml to stdout or a file.
# ---------------------------------------------------------------------------
_template() {
	local dest="${1}"
	if [[ "${dest}" == "-" ]]; then
		cat "${_SCRIPT_DIR}/template.toml"
	else
		cat "${_SCRIPT_DIR}/template.toml" >"${dest}"
		echo "wrote ${dest}" >&2
	fi
}

# Every proxy variable this script knows how to carry. Both spellings are
# listed because the managers disagree: apt, apk and libcurl read the
# lowercase names, Homebrew's Ruby reads the uppercase ones, and a machine
# that has only ever been used interactively usually has just one of them.
# An array, not a string: this script runs under IFS=$'\n\t', so a
# space-separated list would expand as one long word.
_PROXY_VARS=(
	http_proxy https_proxy all_proxy no_proxy
	HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY
)

# ---------------------------------------------------------------------------
# _resolve_proxy: settle the proxy environment once, for every group.
#
# --proxy sets the http/https names in both spellings; all_proxy and no_proxy
# are only ever carried through from the environment, since a single URL says
# nothing about which hosts to bypass.
#
# The variables are exported here so that verbatim `cmd` arrays inherit them
# too — a cmd is not rewritten, but it does run in this process's environment.
# _PROXY_ENV then holds the same values as NAME=VALUE arguments, because sudo
# resets the environment and would otherwise drop every one of them. That is
# the actual reason `http_proxy=... make install-deps` appears to be ignored
# today, and it is not fixable from the caller's side.
# ---------------------------------------------------------------------------
_PROXY_ENV=()
_resolve_proxy() {
	local _v _name

	if [ -n "${PROXY_URL}" ]; then
		export http_proxy="${PROXY_URL}"
		export https_proxy="${PROXY_URL}"
		export HTTP_PROXY="${PROXY_URL}"
		export HTTPS_PROXY="${PROXY_URL}"
	fi

	# A no_proxy on its own describes exceptions to a proxy that is not
	# configured, so it is not worth wrapping any command in `env` for.
	local _have=0
	for _name in http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY; do
		_v="${!_name:-}"
		[ -n "${_v}" ] && _have=1
	done
	[ "${_have}" -eq 0 ] && return 0

	for _name in "${_PROXY_VARS[@]}"; do
		_v="${!_name:-}"
		[ -z "${_v}" ] && continue
		export "${_name}=${_v}"
		_PROXY_ENV+=("${_name}=${_v}")
	done
}

# ---------------------------------------------------------------------------
# _resolve_prefix: decide once what every install command is prefixed with.
#
# Sets _PREFIX — ONE declaration, read by both the dry-run printer and the
# executor in _run, so what -n prints is exactly what would have run. It holds
# the sudo binary, if any, followed by `env NAME=VALUE ...` when a proxy is in
# play, in that order: the assignments have to land on the far side of sudo to
# survive its env_reset.
#
# The sudo half is what lets a single bootstrap.toml serve a workstation
# (unprivileged, sudo present) and a CI container (already root, no sudo
# package installed) with no flag and no second package list. brew is exempt
# on purpose: Homebrew refuses to run under sudo and manages its own prefix,
# so it never gets one even with --sudo.
# ---------------------------------------------------------------------------
_PREFIX=()
_resolve_prefix() {
	local section="$1"
	local sudo_bin=""

	# brew and winget are both exempt. Homebrew refuses to run under sudo and
	# manages its own prefix. winget is a Windows binary: there is no sudo to
	# find on that side, and reached from WSL a sudo prefix would only run the
	# interop call as Linux root, which changes nothing about the install and
	# breaks the elevation prompt Windows raises for a machine-scope package.
	if [ "${section}" != "brew" ] && [ "${section}" != "winget" ]; then
		case "${SUDO_MODE}" in
		no) ;;
		yes)
			sudo_bin="sudo"
			;;
		*)
			if [ "$(id -u)" -eq 0 ]; then
				:
			elif command -v sudo >/dev/null 2>&1; then
				sudo_bin="sudo"
			else
				# Not root and no sudo: run bare and let the package manager
				# report the permission failure itself. Guessing a different
				# escalation tool here would only hide the real cause.
				printf 'warning: not root and sudo not found; running %s\n' \
					"${section} unprivileged" >&2
			fi
			;;
		esac
	fi

	_PREFIX=()
	[ -n "${sudo_bin}" ] && _PREFIX+=("${sudo_bin}")
	if [ "${#_PROXY_ENV[@]}" -gt 0 ]; then
		# winget reads none of these: it fetches through WinHTTP and takes
		# its proxy from the system configuration. Its own --proxy flag is
		# refused until an administrator runs
		# `winget settings --enable ProxyCommandLineOptions` — measured
		# 2026-09-20 against winget v1.29.290, which exits 2 with exactly
		# that sentence. Passing the flag by default would therefore break
		# every install on a stock machine, so the proxy is reported rather
		# than applied, and an `env NAME=VALUE` prefix winget would ignore
		# is not added either.
		if [ "${section}" = "winget" ]; then
			echo "install-deps: warning: winget uses the SYSTEM proxy, not" >&2
			echo "install-deps: http_proxy/https_proxy. To pass one on the" >&2
			echo "install-deps: command line, an administrator must first run" >&2
			echo "install-deps: winget settings --enable ProxyCommandLineOptions" >&2
		else
			_PREFIX+=("env")
			_PREFIX+=("${_PROXY_ENV[@]}")
		fi
	fi
}

# _winget_installed and _WINGET_INSTALL_FLAGS live in pkg.sh, sourced above:
# install-uv there installs through them too (#171).

# ---------------------------------------------------------------------------
# A winget package that provides Visual Studio workloads or components
# (#67, #181).
#
# `Microsoft.VisualStudio.BuildTools` installs the Visual Studio Installer
# SHELL; the C++ toolchain is a workload added to it. So the id probe answers
# the wrong question: measured 2026-10-31 (winget v1.29.380), the id was
# installed with no workload at all, `winget list` found it, and a bare entry
# would have been skipped forever. Such a package names what it provides in
# a table of its own, keyed by the id:
#
#   [baseline.winget]
#   packages = ["Microsoft.VisualStudio.BuildTools"]
#
#   [baseline.winget."Microsoft.VisualStudio.BuildTools"]
#   vs_requires = ["Microsoft.VisualStudio.Workload.VCTools",
#                  "Microsoft.VisualStudio.Component.VC.Llvm.Clang"]
#
# An id is a workload or a component alike: vswhere -requires and the
# installer's --add take both kinds, and the second is how clang-cl
# arrives (#181). ONE declaration, read both ways: the probe asks vswhere
# for an instance with every id (`-requires`), and both installs `--add`
# every id, so what is probed and what is installed cannot disagree. Three paths, decided by the
# probe and never by an install's exit code (a re-install of a present id is
# cancelled with -1978335135, measured):
#
#   probe passes        nothing runs
#   id absent           winget install ... --override "<installer args>"
#   id present, probe   the installed VS Installer's `setup.exe modify`,
#   fails               elevated. `winget install --force --override` is not
#                       an alternative: a newer bootstrapper refuses to
#                       modify an older install whenever an update is
#                       pending (installer exit 1, measured 2026-10-31).
#
# The modify elevates by windows.sh's win-admin-route (#184): directly when
# this shell is already elevated, over the admin ssh channel when there is
# one, through a UAC prompt otherwise -- except under --yes, which never
# prompts: the modify is skipped, naming WIN_NEEDS_ADMIN, and the run fails,
# since the toolchain it wanted is not there.
#
# The probe decides the OUTCOME too: after either install it runs again, and
# only an instance with every id is success. An installer that exits 0
# without providing the workload is refused; one that provides it under a
# code nobody expected passes with a warning naming the code. The code
# itself only shapes the report: 3010, or a winget reboot HRESULT, reads
# "reboot required". A shell sees only an exit code's low byte (3010
# arrives as 194), so the full code is read back through PowerShell -- see
# _win_exit.
# ---------------------------------------------------------------------------

# _vs_id_ok GROUP ID KEY VALUE -- return 1, naming it, unless VALUE (from
# KEY of package ID's table) is a plain dotted name: it is placed on a
# Windows command line, so it is refused rather than quoted.
_vs_id_ok() {
	[[ $4 =~ ^[A-Za-z0-9._-]+$ ]] && return 0
	echo "error: [$1.winget.\"$2\"] $3: not a workload or component id: $4" >&2
	return 1
}

# _vs_requires GROUP ID -- the vs_requires ids declared for winget package
# ID, one per line; nothing for a bare id. Each must pass _vs_id_ok.
_vs_requires() {
	local _r
	while IFS= read -r _r; do
		_vs_id_ok "$1" "$2" vs_requires "${_r}" || return 1
		printf '%s\n' "${_r}"
	done < <(printf '%s\n' "${CONTENT}" |
		toml-get-array "$1" "winget.\"$2\"" vs_requires)
}

# ---------------------------------------------------------------------------
# Per-architecture entries (#31). Beside vs_requires, which applies on every
# host, vs_requires_<arch> (one per name in pkg.sh's _JB_ARCHES) is added on
# that host only; `arch = [...]` installs the whole package on those hosts
# only:
#
#   [dev.winget."Microsoft.VisualStudio.BuildTools"]
#   vs_requires       = ["Microsoft.VisualStudio.Workload.VCTools"]
#   vs_requires_arm64 = ["Microsoft.VisualStudio.Component.VC.Tools.ARM64"]
#
# The host is the Windows machine's (pkg.sh's _win_host_arch). Each entry
# left out is named with why, in the dry run and the real run alike, and an
# unknown architecture name is an error: misspelled, it would match no host
# and its entry would vanish everywhere. install-deps.ps1's Get-WingetEntry
# reads the same keys.
# ---------------------------------------------------------------------------

# Every record of the deps file (toml.sh's toml-records), read once, by
# _winget_records_load: the arch keys are found by listing a package
# table's keys, which no single-key reader can do.
_WINGET_RECORDS=""
_WINGET_RECORDS_READ=0
_winget_records_load() {
	[ "${_WINGET_RECORDS_READ}" -eq 0 ] || return 0
	_WINGET_RECORDS="$(printf '%s\n' "${CONTENT}" | toml-records)" || return 1
	_WINGET_RECORDS_READ=1
}

# Every key a [GROUP.winget."ID"] table may hold, vs_requires_<arch> aside.
# Any other is named in a warning, so a misspelled option is not silently
# without effect. Same list as install-deps.ps1's $WingetKey; a test holds
# the two equal.
_WINGET_KEYS=(arch provided_by version vs_requires)

# _in_list NAME ITEM... -- is NAME one of the ITEMs?
_in_list() {
	local _n="$1" _x
	shift
	for _x in "$@"; do
		[ "${_n}" = "${_x}" ] && return 0
	done
	return 1
}

# _winget_entry GROUP ID -- settle what this host installs for winget
# package ID of GROUP. Sets _ENTRY_SKIP to 1 when the package's `arch` list
# leaves this host out, _ENTRY_REQ to the vs_requires ids that apply
# here: vs_requires, then vs_requires_<host>, _ENTRY_BY to the other
# winget ids that will do in its place (`provided_by`), and _ENTRY_VERSION
# to the pinned version, or empty. Warns of a key it does not know. Returns 1
# on an unknown architecture name, a bad id or a bad version. Globals rather than output, so the skip
# lines it prints are not captured.
_winget_entry() {
	local _g="$1" _id="$2" _tbl="$1.winget.$2" _t _k _kind _v _a _host _i _r _reqs
	local _vs="" _unknown=" "
	local -a _arch=() _per_a=() _per_v=()
	_ENTRY_VERSION=""
	_ENTRY_SKIP=0
	_ENTRY_REQ=()
	_ENTRY_BY=()
	_host="$(_win_host_arch)"
	while IFS=$'\t' read -r _t _k _kind _v; do
		[ "${_t}" = "${_tbl}" ] || continue
		case "${_k}" in
		arch)
			[ "${_kind}" != e ] || continue
			_a="${_v}"
			;;
		provided_by)
			[ "${_kind}" != e ] || continue
			if ! [[ ${_v} =~ ^[A-Za-z0-9._-]+$ ]]; then
				echo "error: [${_g}.winget.\"${_id}\"] provided_by: not a winget id: ${_v}" >&2
				return 1
			fi
			_ENTRY_BY+=("${_v}")
			continue
			;;
		version)
			# On a Windows command line, like an id: refused, never
			# quoted. An array is one record per element, or kind e.
			if [ "${_kind}" = a ] || [ "${_kind}" = e ] ||
				! [[ ${_v} =~ ^[A-Za-z0-9._+-]+$ ]]; then
				echo "error: [${_g}.winget.\"${_id}\"] version: not one plain version: ${_v}" >&2
				return 1
			fi
			_ENTRY_VERSION="${_v}"
			continue
			;;
		vs_requires)
			_vs=1
			continue
			;;
		vs_requires_*)
			_vs=1
			_a="${_k#vs_requires_}"
			;;
		*)
			# Once per key: an array is one record per element.
			[[ ${_unknown} == *" ${_k} "* ]] && continue
			_unknown+="${_k} "
			echo "install-deps: warning: [${_g}.winget.\"${_id}\"] ${_k}: unknown key, ignored (known: $(_vs_join "${_WINGET_KEYS[@]}"))" >&2
			continue
			;;
		esac
		# shellcheck disable=SC2154  # assigned in pkg.sh, sourced above
		if ! _in_list "${_a}" "${_JB_ARCHES[@]}"; then
			echo "error: [${_g}.winget.\"${_id}\"] ${_k}: unknown architecture '${_a}' (known: $(_vs_join "${_JB_ARCHES[@]}"))" >&2
			return 1
		fi
		[ "${_kind}" != e ] || continue
		if [ "${_k}" = arch ]; then
			_arch+=("${_v}")
		else
			_per_a+=("${_a}")
			_per_v+=("${_v}")
		fi
	done <<<"${_WINGET_RECORDS}"
	if [ -n "${_ENTRY_VERSION}" ] && [ -n "${_vs}" ]; then
		echo "error: [${_g}.winget.\"${_id}\"] version: cannot be used with vs_requires, because adding a workload to an installed Visual Studio does not choose its version" >&2
		return 1
	fi
	if [ "${#_arch[@]}" -gt 0 ] && ! _in_list "${_host}" "${_arch[@]}"; then
		echo "install-deps: skip ${_id}: $(_vs_join "${_arch[@]}") only; this host is ${_host}" >&2
		_ENTRY_SKIP=1
		return 0
	fi
	_reqs="$(_vs_requires "${_g}" "${_id}")" || return 1
	while IFS= read -r _r; do
		[ -n "${_r}" ] && _ENTRY_REQ+=("${_r}")
	done <<<"${_reqs}"
	for _a in "${_JB_ARCHES[@]}"; do
		for _i in "${!_per_a[@]}"; do
			[ "${_per_a[_i]}" = "${_a}" ] || continue
			_vs_id_ok "${_g}" "${_id}" "vs_requires_${_a}" "${_per_v[_i]}" || return 1
			if [ "${_a}" = "${_host}" ]; then
				_ENTRY_REQ+=("${_per_v[_i]}")
			else
				echo "install-deps: skip ${_per_v[_i]} for ${_id}: ${_a} only; this host is ${_host}" >&2
			fi
		done
	done
}

# _powershell_bin, _win_path, _local_path, _ps_literal, _vs_installer_dir,
# _vswhere and _vs_product live in pkg.sh, sourced above; setup-system's
# claude step quotes a path through the same _ps_literal (#189).

# ---------------------------------------------------------------------------
# _win_exit [--runas | --ssh DEST] EXE ARG... -- run Windows program EXE and set _WIN_RC
# to its FULL exit code, or to empty when none was reported (a declined UAC
# prompt, no PowerShell). EXE's output passes through.
#
# Through PowerShell's Start-Process, the way setup-system's sshd step
# elevates: with --runas, `-Verb RunAs` raises the UAC prompt, and
# ErrorActionPreference Stop turns a declined prompt into a failure rather
# than an exit 0. Without it, -NoNewWindow keeps EXE on this console. With
# --ssh, the same PowerShell runs in an ssh session to DEST, the admin
# channel (windows.sh win-admin-channel): elevated, with no prompt. -Wait
# here rather than sshd's WaitForExit, because that is how the VS Installer
# was measured: it returned 3010 once its modify had finished (301 s,
# 2026-10-31).
#
# The code comes back on PowerShell's stderr as one `jb-exit:N` line, which
# is taken out; every other stderr line is relayed. Start-Process joins
# -ArgumentList with spaces, so an argument holding one is double-quoted --
# no Windows path or workload id can itself contain a double quote. EXE
# starts in %SystemRoot%, so a WSL working directory (a UNC path) never
# reaches it.
#
# JRX_WIN_EXIT names a stand-in for PowerShell, for a test: it gets
# [--runas | --ssh DEST] EXE ARG... and reports the code the same way.
# ---------------------------------------------------------------------------
_WIN_RC=""
_win_exit() {
	local _runas=0 _ssh="" _ps _exe _a _args="" _how="-NoNewWindow" _l _script
	if [ "$1" = "--runas" ]; then
		_runas=1
		shift
	elif [ "$1" = "--ssh" ]; then
		_ssh="$2"
		shift 2
	fi
	_WIN_RC=""
	local -a _cmd
	if [ -n "${JRX_WIN_EXIT:-${JB_WIN_EXIT:-}}" ]; then
		_cmd=("${JRX_WIN_EXIT:-${JB_WIN_EXIT}}")
		[ "${_runas}" -eq 1 ] && _cmd+=(--runas)
		[ -n "${_ssh}" ] && _cmd+=(--ssh "${_ssh}")
		_cmd+=("$@")
	else
		if [ -z "${_ssh}" ] && ! _ps="$(_powershell_bin)"; then
			echo "error: powershell not found (looked for powershell," >&2
			echo "       then powershell.exe)" >&2
			return 0
		fi
		_exe="$1"
		shift
		[[ ${_exe} == */* ]] && _exe="$(_win_path "${_exe}")"
		for _a in "$@"; do
			[[ -z ${_a} || ${_a} == *' '* ]] && _a="\"${_a}\""
			_args="${_args:+${_args} }${_a}"
		done
		[ -n "${_args}" ] && _args=" -ArgumentList $(_ps_literal "${_args}")"
		[ "${_runas}" -eq 1 ] && _how="-Verb RunAs"
		_script="\$ErrorActionPreference = 'Stop'; \$p = Start-Process -FilePath $(_ps_literal "${_exe}")${_args} -WorkingDirectory \$env:SystemRoot -Wait -PassThru ${_how}; [Console]::Error.WriteLine('jb-exit:' + \$p.ExitCode)"
		if [ -n "${_ssh}" ]; then
			# WIN_SSH_OPTS is windows.sh's; the far end's shell is PowerShell.
			# shellcheck disable=SC2154  # assigned in windows.sh, sourced above
			_cmd=(ssh "${WIN_SSH_OPTS[@]}" "${_ssh}" "${_script}")
		else
			_cmd=("${_ps}" -NoProfile -NonInteractive -ExecutionPolicy Bypass
				-Command "${_script}")
		fi
	fi
	# fd 3 is this function's stdout: EXE's output goes there untouched,
	# while stderr comes through the loop.
	while IFS= read -r _l; do
		_l="${_l%$'\r'}"
		case "${_l}" in
		jb-exit:*) _WIN_RC="${_l#jb-exit:}" ;;
		*) printf '%s\n' "${_l}" >&2 ;;
		esac
	done 3>&1 < <("${_cmd[@]}" 2>&1 >&3 3>&- || true)
}

# The exit codes that mean "reboot required": Windows' own
# ERROR_SUCCESS_REBOOT_REQUIRED (3010), and winget's three reboot HRESULTs as
# signed decimals, from winget-cli's
# src/AppInstallerSharedLib/Public/AppInstallerErrors.h (read at commit
# c608376673762a10971e6bf2cbeedb6b6a7cae88):
#   0x8A150109 APPINSTALLER_CLI_ERROR_INSTALL_REBOOT_REQUIRED_TO_FINISH
#   0x8A15010A APPINSTALLER_CLI_ERROR_INSTALL_REBOOT_REQUIRED_FOR_INSTALL
#   0x8A15010B APPINSTALLER_CLI_ERROR_INSTALL_REBOOT_INITIATED
# That winget's InstallFlow.cpp turns TO_FINISH into S_OK (exit 0), so on
# that release the fresh path reports 0; the HRESULT is kept for any other.
_REBOOT_CODES=(3010 -1978334967 -1978334966 -1978334965)

# _win_verdict WHAT DIR PRODUCT REQUIRES... -- the outcome of an install of
# WHAT, decided by probing DIR's vswhere for an instance of PRODUCT with
# REQUIRES again, with _WIN_RC only shaping the report. Returns 1 unless the
# probe now passes.
# If chains, not a case: a one-tab `0)` arm reads to the package-manager
# gate in test/install-deps.bats as a _do_install arm.
_win_verdict() {
	local _what="$1" _dir="$2" _product="$3" _c _reboot=0
	shift 3
	for _c in "${_REBOOT_CODES[@]}"; do
		[ "${_WIN_RC}" = "${_c}" ] && _reboot=1
	done
	if [ -z "$(_vswhere "${_dir}" "${_product}" -requires "$@")" ]; then
		if [ -z "${_WIN_RC}" ]; then
			echo "error: ${_what}: no exit code reported (was the UAC prompt declined?)" >&2
		else
			echo "error: ${_what}: failed, exit code ${_WIN_RC}; vswhere finds no ${_product} instance with $(_vs_join "$@")" >&2
		fi
		return 1
	fi
	if [ "${_reboot}" -eq 1 ]; then
		echo "install-deps: ${_what}: done, reboot required (exit ${_WIN_RC})" >&2
	elif [ "${_WIN_RC}" = "0" ]; then
		echo "install-deps: ${_what}: done" >&2
	else
		echo "install-deps: warning: ${_what}: exit code ${_WIN_RC:-(none)}, but vswhere finds $(_vs_join "$@"): done" >&2
	fi
}

# _vs_modify_how [HOW DEST] -- how the elevated setup.exe modify runs, in
# words: HOW and DEST as win-admin-route (windows.sh) prints them, asked of
# it when not given.
# shellcheck disable=SC2154  # WIN_NEEDS_ADMIN: windows.sh, sourced above
_vs_modify_how() {
	local _how="${1:-}" _dest="${2:-}"
	[ -n "${_how}" ] || IFS=' ' read -r _how _dest <<<"$(win-admin-route "${ASSUME_YES}")"
	case "${_how}" in
	elevated) echo "already elevated, no prompt" ;;
	ssh) echo "over the admin ssh channel (${_dest}), no prompt" ;;
	skip) echo "skipped under --yes: ${WIN_NEEDS_ADMIN}" ;;
	*) echo "elevated, through a UAC prompt" ;;
	esac
}

# _vs_join ID... -- the ids as one message phrase, joined with ", ". Not
# "$*": this script's IFS is newline-first, so "$*" put each id on a line of
# its own and split every message that named more than one (#195).
_vs_join() {
	local _s
	_s="$(printf '%s, ' "$@")"
	printf '%s\n' "${_s%, }"
}

# _vs_missing DIR PRODUCT ID... -- the ids vswhere finds in no instance of
# PRODUCT, one per line, each probed alone, so a message names only what is
# missing (#195).
# When every id is found alone, but no one instance has them all (two
# instances, each with half), that answer would be empty, so every id is
# printed instead: the message then names the set the probe asked for.
_vs_missing() {
	local _dir="$1" _product="$2" _r _any=0
	shift 2
	for _r in "$@"; do
		if [ -z "$(_vswhere "${_dir}" "${_product}" -requires "${_r}")" ]; then
			printf '%s\n' "${_r}"
			_any=1
		fi
	done
	[ "${_any}" -eq 1 ] || printf '%s\n' "$@"
}

# ---------------------------------------------------------------------------
# What a VS install prints while it runs (#195).
#
# The VS Installer streams its whole log to the console -- measured
# 2026-10-31, about 150 lines of telemetry and harmless
# OperationCanceledException traces from a channel-feed probe, which read
# like failures. --quiet hides its UI, not that. So _vs_run sends the
# installer's output (both streams, PowerShell's relayed stderr too) to a
# log file under the temp directory, prints that path, and _winget_vs prints
# the log's tail only when _win_verdict reports a failure.
#
# A modify takes 5-20 minutes, and silent it looks hung, so a progress line
# runs beside it: the elapsed time and the installer's latest activity. On a
# terminal (stderr a TTY) one line is rewritten in place every second;
# otherwise one line is printed every JRX_VS_PROGRESS_EVERY seconds (30).
#
# The activity is read from the VS Installer's own log,
# %TEMP%\dd_setup_<timestamp>.log -- the main log, not its _errors.log or
# its per-package _NNN_<id>.log. Measured on a real modify (2026-10-31, 4 MB),
# it writes one BEGIN line per step, most of them on a package:
#
#   [412c:0021][2026-10-31T19:22:46] BEGIN: Downloading package "Microsoft.VisualStudio.VC.Llvm.Clang,version=18.9.11915.232,productarch=neutral"
#   [412c:000b][2026-10-31T19:23:03] BEGIN: Installing "Microsoft.VisualStudio.VC.Llvm.Base,version=18.9.11915.232,productarch=neutral"
#
# and likewise "Verifying existing package", "Caching package '...'",
# "Removing package '...' from cache" and "Updating legacy dependency for
# '...'"; the finishing steps name no package ("Syncing DCAT product
# registration", "Finalize"). It carries no percentage, so none is shown. That file, not the captured console output, is the source because
# it is the one place every route can be read from: an install through a
# UAC prompt runs in a window of its own, whose output never reaches the
# capture at all. The capture is read second, with the same pattern, for
# the case the file cannot be found (no PowerShell to ask for %TEMP%, or an
# admin channel that logs in as another user and so writes another %TEMP%);
# with neither, the line shows the elapsed time alone. The newest
# dd_setup_<digits>.log written since the install started is the one:
# the bootstrapper writes a small one first, then the main one.
# JRX_VS_TEMP overrides %TEMP%, for a test.
# ---------------------------------------------------------------------------

# _vs_temp_dir -- the Windows %TEMP%, as a local path, or failure.
_vs_temp_dir() {
	local _raw
	if [ -n "${JRX_VS_TEMP+x}${JB_VS_TEMP+x}" ]; then # jb-compat: set at all, either name
		printf '%s\n' "${JRX_VS_TEMP-${JB_VS_TEMP}}"
		return 0
	fi
	_raw="$(_win_env TEMP)" || return 1
	_local_path "${_raw}"
}

# _vs_elapsed SECONDS -- as 45s, 3m12s or 1h02m03s.
_vs_elapsed() {
	local _s="$1"
	if [ "${_s}" -ge 3600 ]; then
		printf '%dh%02dm%02ds\n' $((_s / 3600)) $((_s % 3600 / 60)) $((_s % 60))
	elif [ "${_s}" -ge 60 ]; then
		printf '%dm%02ds\n' $((_s / 60)) $((_s % 60))
	else
		printf '%ds\n' "${_s}"
	fi
}

# _vs_activity TEMP MARK LOG -- the installer's latest step, from the last
# "BEGIN:" line of the newest main dd_setup log in TEMP, newer than MARK,
# that has one, else of LOG; nothing when none has one. A step on a package
# reads "<step> <package id>" ("installing Microsoft.VisualStudio.VC.Llvm.Clang",
# "removing package <id>"); any other, its own words up to a colon
# ("syncing DCAT product registration"). A step naming a URL or a path
# ("Downloading "https://..."", "Creating directory 'C:\..."") is passed
# over: the package step before it says more.
#
# Newest WITH a step, not newest: one modify writes up to three main logs,
# and the last can be a small one with none -- measured 2026-10-31, a 6.9 KB
# dd_setup_20261031193128.log of package loading, opened 9 minutes into the
# 4 MB one doing the work. Only the last 256 KiB of each is read: a main log
# grows past 3 MB, and steps are never that far apart.
_vs_activity() {
	local _temp="$1" _mark="$2" _log="$3" _f _l _t
	local _pkg="BEGIN: ([^\"':]+) [\"']([A-Za-z0-9._-]+),version="
	local _own="BEGIN: ([^\"':]+)(:|$)"
	local -a _src=()
	if [ -n "${_temp}" ]; then
		# The glob is sorted, and the name is a timestamp, so prepending
		# each puts the newest first. "MARK is not newer", not "the log is
		# newer": macOS's bash 3.2 compares whole seconds, so a log opened
		# in the second the install started is not -nt its MARK (CI, #195).
		for _f in "${_temp}"/dd_setup_*.log; do
			[[ ${_f##*/} =~ ^dd_setup_[0-9]+\.log$ ]] || continue
			[ ! "${_mark}" -nt "${_f}" ] && _src=("${_f}" ${_src[@]+"${_src[@]}"})
		done
	fi
	for _f in ${_src[@]+"${_src[@]}"} "${_log}"; do
		[ -f "${_f}" ] || continue
		_l="$(tail -c 262144 "${_f}" 2>/dev/null | tr -d '\r' |
			grep -E "${_pkg}|${_own}" | tail -n 1)" || _l=""
		if [[ ${_l} =~ ${_pkg} ]]; then
			_t="${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
		elif [[ ${_l} =~ ${_own} ]]; then
			_t="${BASH_REMATCH[1]}"
		else
			continue
		fi
		_t="${_t%.}"
		# Lower-case the first letter only: "Syncing DCAT ...".
		printf '%s%s\n' "$(printf '%s' "${_t:0:1}" | tr '[:upper:]' '[:lower:]')" "${_t:1}"
		return 0
	done
	# None found is an answer, not a failure: under set -e a failing
	# command substitution would end the progress loop.
	return 0
}

# _vs_progress TEMP MARK LOG -- the progress line, until killed. Run in the
# background by _vs_run. On a TTY it ends its line itself when killed, so
# the verdict starts on a fresh one; it also stops when this script does.
_vs_progress() {
	local _temp="$1" _mark="$2" _log="$3" _every _next _act _line _tty=0
	[ -t 2 ] && _tty=1
	if [ "${_tty}" -eq 1 ]; then
		_every=1
		_next=0
		trap 'printf "\n" >&2; exit 0' TERM
	else
		_every="${JRX_VS_PROGRESS_EVERY:-${JB_VS_PROGRESS_EVERY:-30}}"
		_next="${_every}"
	fi
	SECONDS=0
	while kill -0 "$$" 2>/dev/null; do
		if [ "${SECONDS}" -ge "${_next}" ]; then
			_act="$(_vs_activity "${_temp}" "${_mark}" "${_log}")"
			_line="    ${_act:-working} ... $(_vs_elapsed "${SECONDS}")"
			if [ "${_tty}" -eq 1 ]; then
				printf '\r%s\033[K' "${_line}" >&2
			else
				printf '%s\n' "${_line}" >&2
			fi
			_next=$((SECONDS + _every))
		fi
		sleep 1
	done
}

# _vs_run WHAT LOG [--runas | --ssh DEST] EXE ARG... -- _win_exit, with the
# installer's output in LOG and the progress line beside it. Sets _WIN_RC.
_vs_run() {
	local _what="$1" _log="$2" _mark _temp _tick
	shift 2
	_mark="${_log}.start"
	: >"${_mark}"
	_temp="$(_vs_temp_dir 2>/dev/null)" || _temp=""
	echo "install-deps: ${_what}: installer output: ${_log}" >&2
	_vs_progress "${_temp}" "${_mark}" "${_log}" &
	_tick=$!
	_win_exit "$@" >"${_log}" 2>&1
	kill "${_tick}" 2>/dev/null || true
	wait "${_tick}" 2>/dev/null || true
	rm -f "${_mark}"
}

# _vs_tail LOG -- the end of LOG, indented, after a failed verdict.
_vs_tail() {
	echo "install-deps: the last 20 lines of $1:" >&2
	tail -n 20 "$1" | tr -d '\r' | sed 's/^/    /' >&2
}

# _winget_vs BIN ID REQUIRES... -- install winget package ID so that it
# provides every REQUIRES id, by the three paths described above. Only an
# instance of the product ID installs (_vs_product) is probed or modified,
# and each message names it: product and installation path (#34).
_winget_vs() {
	local _w="$1" _p="$2" _r _dir _shell _override _log _what _product _have
	shift 2
	if ! _product="$(_vs_product "${_p}")"; then
		echo "error: ${_p}: not a Visual Studio edition's winget id (Microsoft.VisualStudio[.<year>].<$(
			IFS='|'
			# shellcheck disable=SC2154  # assigned in pkg.sh, sourced above
			printf '%s' "${_JB_VS_EDITIONS[*]}"
		)>), so no instance can be probed for its vs_requires" >&2
		return 1
	fi
	local -a _add=()
	for _r in "$@"; do _add+=(--add "${_r}"); done
	_override="$(
		IFS=' '
		echo "--quiet --wait --norestart ${_add[*]} --includeRecommended"
	)"
	if [ "${DRY_RUN}" -eq 1 ]; then
		# vswhere and winget are not probed, as for a bare id: the same plan
		# whatever is installed. How the modify would elevate is, since that
		# is what the plan tells an unattended run (#184).
		(
			IFS=' '
			# shellcheck disable=SC2154  # assigned in pkg.sh, sourced above
			echo "${_w} install --id ${_p} ${_WINGET_INSTALL_FLAGS[*]} --override \"${_override}\""
			echo "  or, when ${_p} is present without $*, $(_vs_modify_how):"
			echo "  %ProgramFiles(x86)%\\Microsoft Visual Studio\\Installer\\setup.exe modify --installPath <vswhere installationPath> ${_add[*]} --includeRecommended --quiet --norestart"
		)
		return 0
	fi
	if ! _dir="$(_vs_installer_dir)"; then
		echo "error: ${_p}: cannot locate the Visual Studio Installer directory" >&2
		return 1
	fi
	_have="$(_vswhere "${_dir}" "${_product}" -requires "$@")"
	if [ -n "${_have}" ]; then
		echo "install-deps: ${_p} already installed (with $(_vs_join "$@")): ${_product} at ${_have}" >&2
		return 0
	fi
	local -a _missing=()
	while IFS= read -r _r; do _missing+=("${_r}"); done < <(_vs_missing "${_dir}" "${_product}" "$@")
	_log="$(mktemp "${TMPDIR:-/tmp}/jb-vs-install.XXXXXX")" || return 1
	if _winget_installed "${_w}" "${_p}"; then
		_shell="$(_vswhere "${_dir}" "${_product}")"
		if [ -z "${_shell}" ]; then
			echo "error: ${_p}: winget lists it, but vswhere finds no ${_product} instance" >&2
			return 1
		fi
		local _how _dest _via=()
		IFS=' ' read -r _how _dest <<<"$(win-admin-route "${ASSUME_YES}")"
		case "${_how}" in
		elevated) ;;
		ssh) _via=(--ssh "${_dest}") ;;
		skip)
			# shellcheck disable=SC2154  # assigned in windows.sh, sourced above
			echo "install-deps: ${_p} is present without $(_vs_join "${_missing[@]}"): skipped: ${WIN_NEEDS_ADMIN} (it would modify ${_product} at ${_shell})" >&2
			rm -f "${_log}"
			return 1
			;;
		*) _via=(--runas) ;;
		esac
		echo "install-deps: ${_p} is present without $(_vs_join "${_missing[@]}"); modifying ${_product} at ${_shell}, $(_vs_modify_how "${_how}" "${_dest}")" >&2
		_what="${_p} (setup.exe modify)"
		_vs_run "${_what}" "${_log}" ${_via[@]+"${_via[@]}"} "${_dir}/setup.exe" modify \
			--installPath "${_shell}" "${_add[@]}" --includeRecommended --quiet --norestart
	else
		_what="${_p} (winget install)"
		# shellcheck disable=SC2154  # assigned in pkg.sh, sourced above
		_vs_run "${_what}" "${_log}" "${_w}" install --id "${_p}" \
			"${_WINGET_INSTALL_FLAGS[@]}" --override "${_override}"
	fi
	if ! _win_verdict "${_what}" "${_dir}" "${_product}" "$@"; then
		_vs_tail "${_log}"
		return 1
	fi
}

# ---------------------------------------------------------------------------
# _run: print (dry run) or execute one install command, prefix included.
# ---------------------------------------------------------------------------
_run() {
	if [ "${DRY_RUN}" -eq 1 ]; then
		if [ "${#_PREFIX[@]}" -gt 0 ]; then
			(
				IFS=' '
				echo "${_PREFIX[*]} $*"
			)
		else
			(
				IFS=' '
				echo "$*"
			)
		fi
		return
	fi
	if [ "${#_PREFIX[@]}" -gt 0 ]; then
		"${_PREFIX[@]}" "$@"
	else
		"$@"
	fi
}

# _winget_pinned BIN ID VERSION -- ID is installed: say whether as VERSION.
# Another version is named and left as it is, since something else on the
# machine may want it.
_winget_pinned() {
	local _v _have=""
	while IFS= read -r _v; do
		[ -n "${_v}" ] || continue
		if _winget_same_version "${_v}" "$3"; then
			echo "install-deps: $2 $3 already installed" >&2
			return 0
		fi
		_have="${_have:+${_have}, }${_v}"
	done < <(_winget_versions "$1" "$2")
	echo "install-deps: warning: $2 is installed as ${_have:-a version winget did not show}, not the $3 asked for; left as it is" >&2
}

# _dnf_each PKG... -- after dnf refused the list: each package on its own.
#
# dnf installs nothing when one name has no match, so a name this release
# lacks cost the machine every other package too (#82: EL8 has no `age`, and
# was left without gcc, make and cmake). One at a time works on every dnf;
# the switches that skip a missing name differ between dnf 4 and 5. The
# names that failed are said last, and still fail the run.
_dnf_each() {
	local _p _bad=""
	[ "$#" -gt 1 ] || return 1
	echo "install-deps: dnf refused the list; installing each package on its own" >&2
	for _p in "$@"; do
		_run dnf install -y "${_p}" || _bad="${_bad:+${_bad} }${_p}"
	done
	[ -n "${_bad}" ] || return 0
	echo "error: dnf could not install: ${_bad}" >&2
	return 1
}

# ---------------------------------------------------------------------------
# _do_install: run or print the install command for the detected section.
# ---------------------------------------------------------------------------
_do_install() {
	local section="$1"
	shift
	_resolve_prefix "${section}"
	case "${section}" in
	apt)
		# `apt-get update` exits non-zero if ANY configured source fails, and a
		# CI runner carries sources the project neither chose nor controls:
		# GitHub's Ubuntu image ships packages.microsoft.com, which 403s often
		# enough to matter. Measured 2026-08-12 on doppler CI — the azure-cli
		# and prod repos returned 403, `update` exited 100, and the leg died
		# without ever attempting an install, while the Ubuntu archive holding
		# every package it actually wanted was fine. Four sibling matrix legs
		# on the same commit passed.
		#
		# So `update` warns and `install` is the gate. A package that genuinely
		# cannot be resolved still fails below, loudly and by name; an outage in
		# somebody else's repository no longer reads as a dependency failure.
		#
		# Wrapped around _run rather than a bare sudo apt-get, so the dry run and
		# the privilege prefix keep coming from the one place that owns them. In
		# a dry run _run prints and returns 0, so the warning cannot fire there.
		# Retries cover a request that ERRORS; a connection that stalls
		# mid-transfer never does, so without a per-request timeout one
		# stalled mirror held every caller until its CI job's ceiling (29
		# minutes, just-makeit#1792). The timeouts turn a stall into an error
		# the retries then cover (#89).
		local -a apt_opts=(
			-o Acquire::Retries=3
			-o Acquire::http::Timeout=30
			-o Acquire::https::Timeout=30
		)
		if ! _run apt-get "${apt_opts[@]}" update; then
			echo "install-deps: warning: apt-get update reported errors." >&2
			echo "install-deps: continuing — a source this project does not" >&2
			echo "install-deps: use cannot block the install, and the install" >&2
			echo "install-deps: below is the real check." >&2
		fi
		_run apt-get "${apt_opts[@]}" install -y --no-install-recommends "$@"
		;;
	pacman)
		# -Syu, never -Sy: refreshing the databases without upgrading is
		# a partial upgrade, which Arch does not support. It breaks the
		# moment a library bumps its soname -- openssl 4 refused to
		# install beside packages still linked to libcrypto.so.3.
		_run pacman -Syu --needed --noconfirm "$@"
		;;
	brew)
		_run brew install "$@"
		;;
	dnf)
		_run dnf install -y "$@" || _dnf_each "$@"
		;;
	zypper)
		_run zypper install -y "$@"
		;;
	apk)
		_run apk add "$@"
		;;
	winget)
		local _w _p _by _rc
		local -a _cmd
		if ! _w="$(winget-bin)"; then
			echo "error: winget not found (looked for winget, then" >&2
			echo "       winget.exe). It ships with App Installer on Windows" >&2
			echo "       10 1809 and later; from WSL it is reached as" >&2
			echo "       winget.exe through interop." >&2
			exit 1
		fi
		# One invocation per package: `winget install` takes a single query,
		# unlike every other manager here, each of which takes a list. A
		# second id on the line is read as an argument to the first and the
		# install silently covers less than the manifest asked for.
		_winget_records_load || exit 1
		for _p in "$@"; do
			# What this host takes of the package: none of it, under an
			# `arch` that leaves it out, else its vs_requires for this
			# architecture (_winget_entry). _group is the main loop's.
			_winget_entry "${_group}" "${_p}" || exit 1
			[ "${_ENTRY_SKIP}" -eq 0 ] || continue
			# A package that provides VS workloads is probed for them, not
			# by its id (see _winget_vs).
			if [ "${#_ENTRY_REQ[@]}" -gt 0 ]; then
				_winget_vs "${_w}" "${_p}" "${_ENTRY_REQ[@]}" || exit 1
				continue
			fi
			# Not probed during a dry run: -n has to print the same plan on
			# a machine with no winget at all, which is where a manifest is
			# usually checked.
			if [ "${DRY_RUN}" -eq 0 ] && _winget_installed "${_w}" "${_p}"; then
				if [ -n "${_ENTRY_VERSION}" ]; then
					_winget_pinned "${_w}" "${_p}" "${_ENTRY_VERSION}"
				else
					echo "install-deps: ${_p} already installed" >&2
				fi
				continue
			fi
			if [ "${DRY_RUN}" -eq 0 ]; then
				for _by in ${_ENTRY_BY[@]+"${_ENTRY_BY[@]}"}; do
					_winget_installed "${_w}" "${_by}" || continue
					echo "install-deps: ${_p} already provided by ${_by}; left as it is" >&2
					continue 2
				done
			fi
			# shellcheck disable=SC2154  # assigned in pkg.sh, sourced above
			_cmd=(install --id "${_p}" "${_WINGET_INSTALL_FLAGS[@]}")
			[ -z "${_ENTRY_VERSION}" ] || _cmd+=(--version "${_ENTRY_VERSION}")
			_rc=0
			_run "${_w}" "${_cmd[@]}" || _rc=$?
			[ "${_rc}" -ne 0 ] || continue
			# 23 is the low byte of 0x8A150017, NO_MANIFEST_FOUND: the id
			# exists, the --version asked for does not.
			if [ -n "${_ENTRY_VERSION}" ] && [ "${_rc}" -eq 23 ]; then
				echo "error: ${_p}: winget has no version ${_ENTRY_VERSION}" >&2
			else
				echo "error: ${_p}${_ENTRY_VERSION:+ ${_ENTRY_VERSION}}: winget install failed, exit code ${_rc}" >&2
			fi
			exit "${_rc}"
		done
		;;
	*)
		echo "error: unknown section '${section}'" >&2
		exit 1
		;;
	esac
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

if [[ ${TEMPLATE} -eq 1 ]]; then
	_template "${TEMPLATE_PATH}"
	exit 0
fi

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

# Slurp deps content: explicit file > discovered manifest > stdin.
if [ -n "${DEPS_FILE}" ]; then
	CONTENT=$(cat "${DEPS_FILE}")
else
	_found=$(_find_bootstrap_toml) || exit 1
	if [ -n "${_found}" ]; then
		CONTENT=$(cat "${_found}")
	else
		CONTENT=$(cat)
	fi
fi

# Resolve groups: explicit -g > [tools.install-deps].groups in toml > all.
if [[ ${GROUPS_EXPLICIT} -eq 0 ]]; then
	_toml_g=$(printf '%s\n' "${CONTENT}" | toml-get-tool-groups "install-deps")
	if [[ -n "${_toml_g}" ]]; then
		GROUPS_STR="${_toml_g}"
	else
		GROUPS_STR=$(printf '%s\n' "${CONTENT}" | toml-discover-groups)
	fi
fi

SECTION="${SECTION_OVERRIDE:-$(get-pkg-mgr)}"

# Settled once, before any group runs: the proxy does not vary per group or
# per section, and exporting it here is what puts it in scope for verbatim
# `cmd` arrays as well as for the managers.
_resolve_proxy

_log "section:  ${SECTION}"
_log "groups:   ${GROUPS_STR}"
if [ "${#_PROXY_ENV[@]}" -gt 0 ]; then
	(
		IFS=' '
		_log "proxy:    ${_PROXY_ENV[*]}"
	)
fi

# Process each group: cmd wins over packages; each runs independently.
_any=0
while IFS= read -r _group; do
	[ -z "${_group}" ] && continue

	_cmd=()
	while IFS= read -r _c; do _cmd+=("${_c}"); done \
		< <(printf '%s\n' "${CONTENT}" | toml-get-cmd "${_group}" "${SECTION}")

	if [ "${#_cmd[@]}" -gt 0 ]; then
		_any=1
		(
			IFS=' '
			_log "cmd: ${_cmd[*]}"
		)
		if [ "${DRY_RUN}" -eq 1 ]; then
			(
				IFS=' '
				echo "${_cmd[*]}"
			)
		else
			"${_cmd[@]}"
		fi
		continue
	fi

	_pkgs=()
	while IFS= read -r _p; do _pkgs+=("${_p}"); done \
		< <(printf '%s\n' "${CONTENT}" | toml-get-packages "${_group}" "${SECTION}")
	[ "${#_pkgs[@]}" -eq 0 ] && continue
	_any=1
	(
		IFS=' '
		_log "packages: ${_pkgs[*]}"
	)
	_do_install "${SECTION}" "${_pkgs[@]}"
done < <(tr ',' '\n' <<<"${GROUPS_STR}")
unset _group _cmd _pkgs _p _c

if [ "${_any}" -eq 0 ]; then
	echo "error: no packages or cmd found for group(s) '${GROUPS_STR}'" \
		"section '${SECTION}' in deps file" >&2
	exit 1
fi
