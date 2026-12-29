#!/bin/bash
# ############################################################################
# LIBRARY: pkg.sh                                                            #
# PACKAGE: just-runit                                                       #
# ############################################################################
# Package manager detection and version querying.                            #
# ############################################################################

(return 0 2>/dev/null) || (echo "This file must be sourced." && exit)

# ---------------------------------------------------------------------------
# winget-bin
#
# Print the winget executable to invoke, or return 1 when there is none.
#
# From WSL only the explicit `winget.exe` resolves, because a Linux PATH
# lookup has no PATHEXT to append and the interop directory holds only the
# .exe. A bare `winget` is tried first, for a shim of that name.
#
# JRX_WINGET overrides, set to a stub for a test or to empty for "none here".
# PATH cannot express either: the WindowsApps interop directory is on PATH in
# both shells, and a name removed from it is still reachable by the other
# spelling.
# ---------------------------------------------------------------------------
winget-bin() {
	local _b
	if [ -n "${JRX_WINGET+x}${JB_WINGET+x}" ]; then # jb-compat: set at all, either name
		_b="${JRX_WINGET-${JB_WINGET}}"
		[ -n "${_b}" ] || return 1
		printf '%s\n' "${_b}"
		return 0
	fi
	for _b in winget winget.exe; do
		if command -v "${_b}" >/dev/null 2>&1; then
			printf '%s\n' "${_b}"
			return 0
		fi
	done
	return 1
}

# ---------------------------------------------------------------------------
# _winget_installed BIN ID — is this exact id installed already?
#
# A `list` probe rather than a reading of the install's own exit code. winget
# returns HRESULTs and a shell sees only the low byte: `list` for an absent
# package returns 0x8A150014 and arrives as 20 — a value another tool would
# use for something else entirely, and nothing in the byte says which. That
# much was measured on 2026-09-20 against winget v1.29.290, where a present
# id exits 0 and an absent one exits 20. The 0/non-zero answer needs no
# decoding, which is why the probe reads it and the install's code is left
# alone.
# ---------------------------------------------------------------------------
_winget_installed() {
	"$1" list --id "$2" --exact --disable-interactivity >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# _winget_versions BIN ID -- the installed version(s) of this exact id, one
# per line; nothing when winget's table cannot be read.
#
# `winget list` has no machine-readable form, and its header is translated,
# so a row is read by the id itself: the version is what follows the id. A
# version winget could only place in a range is two words, "< 1.2", and is
# kept as such, so it equals no plain version. A row whose id was cut short
# to fit the table has no match, and prints nothing. pkg.ps1's
# Get-JbWingetVersion reads the same rows.
# ---------------------------------------------------------------------------
_winget_versions() {
	local _out _l _i _v
	local -a _t
	_out="$("$1" list --id "$2" --exact --source winget \
		--accept-source-agreements --disable-interactivity 2>/dev/null)" || return 0
	# A redrawn progress line ends in a bare CR, and winget.exe's in CRLF.
	while IFS= read -r _l; do
		IFS=$' \t' read -r -a _t <<<"${_l}"
		_v=""
		for ((_i = 0; _i + 1 < ${#_t[@]}; _i++)); do
			[ "${_t[_i]}" = "$2" ] || continue
			_v="${_t[_i + 1]}"
			case "${_v}" in '<' | '>') _v="${_v} ${_t[_i + 2]:-}" ;; esac
		done
		[ -z "${_v}" ] || printf '%s\n' "${_v}"
	done <<<"${_out//$'\r'/$'\n'}"
}

# _winget_same_version A B -- are these one version to winget, which reads
# 1.2 and 1.2.0 alike?
_winget_same_version() {
	local _a="$1" _b="$2"
	while [[ ${_a} == *.0 ]]; do _a="${_a%.0}"; done
	while [[ ${_b} == *.0 ]]; do _b="${_b%.0}"; done
	[ "${_a}" = "${_b}" ]
}

# The flags every winget install carries (install-deps and install-uv), bare id or not: no prompt for an
# agreement or a source, so a run never stops to ask.
_WINGET_INSTALL_FLAGS=(
	--exact --source winget --silent --accept-package-agreements
	--accept-source-agreements --disable-interactivity
)

# ---------------------------------------------------------------------------
# The Visual Studio probe, shared by install-deps (which installs a
# vs_requires workload and decides the outcome by it, #67) and
# setup-system's installed report (which reports each vs_requires id by it,
# #180): one probe, so the two cannot disagree about what is installed.
# ---------------------------------------------------------------------------

# _powershell_bin -- Windows PowerShell, by either spelling (see winget-bin
# for why both are tried).
_powershell_bin() {
	local _b
	for _b in powershell powershell.exe; do
		if command -v "${_b}" >/dev/null 2>&1; then
			printf '%s\n' "${_b}"
			return 0
		fi
	done
	return 1
}

# _win_path LOCAL / _local_path WINDOWS -- translate a path across the
# boundary, with wslpath: this runs under WSL only (native Windows is
# PowerShell, and has no bash to ask).
_win_path() { wslpath -w "$1"; }
_local_path() { wslpath -u "$1"; }

# _ps_literal TEXT -- TEXT as a PowerShell single-quoted string. The quote
# goes through a variable, not an escaped quote in the replacement, whose
# meaning changed across bash releases.
_ps_literal() {
	local _q="'"
	printf "'%s'" "${1//${_q}/${_q}${_q}}"
}

# _win_env NAME -- the Windows environment variable NAME, as Windows spells
# it, read through PowerShell; fails when it is empty or there is no
# PowerShell. A shell cannot read every one itself: ProgramFiles(x86) is
# not a legal shell variable name, and under WSL none of them is exported.
_win_env() {
	local _ps _raw
	_ps="$(_powershell_bin)" || return 1
	_raw="$("${_ps}" -NoProfile -NonInteractive \
		-Command "\${env:$1}" 2>/dev/null | tr -d '\r\n')" || _raw=""
	[ -n "${_raw}" ] || return 1
	printf '%s\n' "${_raw}"
}

# _vs_installer_dir -- the Visual Studio Installer directory, which holds
# vswhere.exe and setup.exe, as a local path. It is
# %ProgramFiles(x86)%\Microsoft Visual Studio\Installer on every install.
# JRX_VS_INSTALLER overrides, set to a directory of stubs for a test.
_vs_installer_dir() {
	local _raw
	if [ -n "${JRX_VS_INSTALLER+x}${JB_VS_INSTALLER+x}" ]; then # jb-compat: set at all, either name
		printf '%s\n' "${JRX_VS_INSTALLER-${JB_VS_INSTALLER}}"
		return 0
	fi
	_raw="$(_win_env 'ProgramFiles(x86)')" || return 1
	_local_path "${_raw}\\Microsoft Visual Studio\\Installer"
}

# _vswhere DIR PRODUCT ARGS... -- the first installationPath vswhere prints
# for ARGS over instances of PRODUCT (a vswhere product id, or '*' for any),
# or nothing. No vswhere is no instance.
_vswhere() {
	local _dir="$1" _product="$2" _l
	shift 2
	[ -f "${_dir}/vswhere.exe" ] || return 0
	while IFS= read -r _l; do
		_l="${_l%$'\r'}"
		if [ -n "${_l}" ]; then
			printf '%s\n' "${_l}"
			return 0
		fi
	done < <("${_dir}/vswhere.exe" -products "${_product}" "$@" \
		-property installationPath 2>/dev/null || true)
}

# The Visual Studio editions a winget id can install, by the name both winget
# and vswhere give them: winget's Microsoft.VisualStudio[.<year>].<E>
# installs vswhere's Microsoft.VisualStudio.Product.<E>. Held equal to
# pkg.ps1's $JbVsEdition by test/install-deps.Tests.ps1.
_JB_VS_EDITIONS=(BuildTools Community Professional Enterprise)

# _vs_product ID -- the vswhere product id winget id ID installs, or return
# 1 when ID is not a Visual Studio edition. A vs_requires table belongs to
# one package, so its probe and its modify look at that product only: asked
# of every product, a newer Enterprise holding the component answered for a
# Build Tools table that lacked it, and nothing was installed (#34). The
# year is optional: winget spells the current release without one.
_vs_product() {
	local _alt
	_alt="$(
		IFS='|'
		printf '%s' "${_JB_VS_EDITIONS[*]}"
	)"
	[[ $1 =~ ^Microsoft\.VisualStudio\.([0-9]{4}\.)?(${_alt})$ ]] || return 1
	printf 'Microsoft.VisualStudio.Product.%s\n' "${BASH_REMATCH[2]}"
}

# The architecture names a bootstrap.toml may use: `arch = [...]` on a winget
# package table and the vs_requires_<arch> lists (#31). Held equal to
# pkg.ps1's $JbArch by test/install-deps.Tests.ps1.
_JB_ARCHES=(x64 arm64)

# _jb_arch_name NAME -- NAME as _JB_ARCHES spells it: amd64 and x86_64 are
# x64, aarch64 is arm64, in any case. Any other is printed lowercased, so a
# host this does not know matches nothing.
_jb_arch_name() {
	local _n
	_n="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
	case "${_n}" in
	amd64 | x86_64 | x64) echo x64 ;;
	aarch64 | arm64) echo arm64 ;;
	*) printf '%s\n' "${_n}" ;;
	esac
}

# _win_host_arch -- the architecture of the Windows this drives, x64 or
# arm64. From the OS, not a process: under WSL the kernel runs on the
# machine's own architecture (WSL emulates no other), so the kernel's
# `uname -m` is the machine's, with no PowerShell round trip -- unlike
# PROCESSOR_ARCHITECTURE in an emulated x64 process's environment.
# JRX_HOST_ARCH overrides, for a test.
_win_host_arch() {
	if [ -n "${JRX_HOST_ARCH:-}" ]; then
		_jb_arch_name "${JRX_HOST_ARCH}"
		return 0
	fi
	_jb_arch_name "$(uname -m)"
}

# ---------------------------------------------------------------------------
# _curl_tls_init -- add, once, the TLS options every just-runit curl fetch
# passes to the _CURL_TLS array. Every fetch expands
# "${_CURL_TLS[@]+"${_CURL_TLS[@]}"}"; nothing builds the decision itself.
#
# THIS is the canonical copy. just-runit, setup-system.sh and get-jrx.sh each
# carry a byte-identical one, because each runs before any library can be
# sourced (get-jrx.ps1 carries a one-line equivalent); test/curl-tls.bats
# holds every copy equal to this one and every curl call to the array.
#
# On Schannel it adds --ssl-revoke-best-effort. Git for Windows' curl is
# built on Schannel (`curl -V`: "libcurl/8.21.0 Schannel ..."), which by
# default refuses the whole connection when the CA's OCSP/CRL endpoints
# cannot be reached -- a VPN, a proxy, a firewall -- with "curl: (35)
# schannel: ... CRYPT_E_NO_REVOCATION_CHECK" (0x80092012). PowerShell's irm
# soft-fails the same check, so `irm get-jrx.ps1 | iex` downloaded and then
# died at its first curl. Best effort still refuses a certificate that IS
# revoked and proceeds only when revocation cannot be determined, as a
# browser does. It is NOT --ssl-no-revoke, and never --insecure.
#
# Decided from the first line of `curl -V`, the backend list. Any other
# curl -- Linux, macOS -- gets nothing, which also
# keeps the flag (curl >= 7.70) away from an old macOS curl that would
# reject it. A multi-backend build naming "(Schannel)" gets it too; curl
# accepts it there and the OpenSSL backend ignores it. `read < <(...)`, not
# a pipe into head/grep: under `set -o pipefail` (just-runit) a grep -q that
# exits on its match can SIGPIPE the writer and fail the test it passed.
#
# Appends rather than assigns, so just-runit's --no-verify (--insecure) set
# before it survives. Memoised by _CURL_TLS_SET; it is not exported, so each
# process decides for the curl on its own PATH.
# ---------------------------------------------------------------------------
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

# ---------------------------------------------------------------------------
# install-uv [-n]
#
# Install uv, the ONE way every just-runit entry point does it: get-jrx.sh,
# setup-system's tools step and jrx's Python runner all call this (#171).
#
# astral's install.sh. It needs awk (a minimal Debian 13 WSL image has none)
# and curl, and is refused with the reason when either is missing. (Native
# Windows installs uv with winget from setup-system.ps1; there is no bash.)
#
# Prints the directory uv is in on stdout, and only that; the installer's
# own output goes to stderr, so the caller, which knows whether it can
# change its own PATH, decides what to do with the directory.
#
# -n prints the command that would run, and runs nothing.
#
# Example:
#   dir="$(install-uv)" && PATH="${dir}:${PATH}"
# ---------------------------------------------------------------------------
# (no winget id: native Windows installs uv from setup-system.ps1)
# One release's installer, and the SHA-256 it must have (the digest GitHub shows
# beside the release's uv-installer.sh). It checks the uv it downloads against
# hashes of its own, so this covers uv too -- but only with a `sha256sum`:
# without one it says it is skipping the check, and goes on. So it is given
# one. `uv self update` moves on from it.
_UV_VERSION="0.14.0"
_UV_INSTALL_SHA256="1cf969be5fcc047c827961e3d01261692caa370a456a3c422cdb1e8baed247f3"
_UV_INSTALL_SH="https://releases.astral.sh/github/uv/releases/download/${_UV_VERSION}/uv-installer.sh"

# _cmd_dir_in NAME DIR [last] -- print the directory command NAME resolves
# to with DIR added to PATH -- first, or last with `last` -- or return 1. A
# resolution rather than a test for DIR/NAME: a Windows build is found as `uv`
# and astral's installer honours UV_INSTALL_DIR, so DIR is only where it
# USUALLY lands.
_cmd_dir_in() {
	local p search="${2}:${PATH}"
	[ "${3:-}" = last ] && search="${PATH}:${2}"
	p="$(PATH="${search}" command -v "$1" 2>/dev/null)" || return 1
	printf '%s\n' "${p%/*}"
}

install-uv() {
	local HELP
	IFS= read -r -d '' HELP <<-'EOF' || true
		Usage: install-uv [-n]

		  Install uv through astral's installer, one version of it with a
		  known SHA-256. Prints the directory uv is in.

		Options:
		  -n  Print the command that would run, and run nothing.
		  -h  Show this message and exit.
	EOF

	local dry=0 OPTARG="" OPTIND=0 option
	while getopts ":nh" option; do
		case $option in
		n) dry=1 ;;
		h)
			echo "${HELP}"
			return 0
			;;
		\?)
			echo "Invalid option: -${OPTARG}" >&2
			echo "${HELP}" >&2
			return 1
			;;
		esac
	done
	shift "$((OPTIND - 1))"

	local dir tmp sum

	if [ "${dry}" -eq 1 ]; then
		printf 'curl -LsSf %s | sh\n' "${_UV_INSTALL_SH}"
		return 0
	fi
	if ! command -v curl >/dev/null 2>&1; then
		echo "install-uv: curl not installed -- cannot fetch ${_UV_INSTALL_SH}" >&2
		return 1
	fi
	# uv's installer runs awk; without it, it failed its own checksum
	# ("got:" empty) and still looked like it had run (2026-10-03).
	if ! command -v awk >/dev/null 2>&1; then
		echo "install-uv: uv's installer needs awk, and there is none here" >&2
		return 1
	fi
	# JRX_NO_VERIFY=1 is how `jrx --no-verify` reaches this fetch: it
	# documents covering the nested uv install, and this is that download.
	local tls=()
	[ "${JRX_NO_VERIFY:-${JB_NO_VERIFY:-0}}" = 1 ] && tls=(--insecure)
	_curl_tls_init
	tmp="$(mktemp "${TMPDIR:-/tmp}/uv-install.XXXXXX")" || return 1
	if ! curl -LsSf --proto '=https' --tlsv1.2 \
		"${_CURL_TLS[@]+"${_CURL_TLS[@]}"}" "${tls[@]+"${tls[@]}"}" \
		-o "${tmp}" "${_UV_INSTALL_SH}"; then
		rm -f "${tmp}"
		echo "install-uv: ${_UV_INSTALL_SH} failed" >&2
		return 1
	fi
	if command -v sha256sum >/dev/null 2>&1; then
		sum="$(sha256sum <"${tmp}")"
	else
		sum="$(shasum -a 256 <"${tmp}")"
	fi
	if [ "${sum%% *}" != "${_UV_INSTALL_SHA256}" ]; then
		rm -f "${tmp}"
		echo "install-uv: ${_UV_INSTALL_SH} is not the file just-runit expects (sha256 ${sum%% *}); nothing was run" >&2
		return 1
	fi
	local shim=""
	if ! command -v sha256sum >/dev/null 2>&1; then
		shim="$(mktemp -d "${TMPDIR:-/tmp}/uv-sum.XXXXXX")" || return 1
		# shellcheck disable=SC2016  # the shim's own arguments
		printf '#!/bin/sh\nexec shasum -a 256 "$@"\n' >"${shim}/sha256sum"
		chmod +x "${shim}/sha256sum"
	fi
	local rc=0
	PATH="${shim:+${shim}:}${PATH}" sh "${tmp}" >&2 || rc=1
	[ -z "${shim}" ] || rm -rf "${shim}"
	if [ "${rc}" -ne 0 ]; then
		rm -f "${tmp}"
		echo "install-uv: ${_UV_INSTALL_SH} failed" >&2
		return 1
	fi
	rm -f "${tmp}"
	if ! dir="$(_cmd_dir_in uv "${HOME}/.local/bin" last)"; then
		echo "install-uv: ${_UV_INSTALL_SH} ran, but no uv can be found" >&2
		return 1
	fi
	printf '%s\n' "${dir}"
}

# ---------------------------------------------------------------------------
# get-pkg-mgr
# ---------------------------------------------------------------------------
get-pkg-mgr() {

	local HELP
	IFS= read -r -d '' HELP <<-'EOF' || true
		Usage: get-pkg-mgr

		  Print the name of the active package manager for the running OS.
		  Exits non-zero and prints to stderr if the OS is unrecognised.

		Options:
		  -h  Show this message and exit.

		Output:
		  One of: apt, pacman, brew, dnf, zypper, apk.

		Examples:
		  pm=$(get-pkg-mgr)
		  get-pkg-mgr   # prints e.g. "pacman" on Arch Linux
	EOF

	local OPTARG="" OPTIND=0
	while getopts ":h" option; do
		case $option in
		h)
			echo "${HELP}"
			return 0
			;;
		\?)
			echo "Invalid option: -${OPTARG}"
			echo "${HELP}"
			return 1
			;;
		esac
	done
	shift "$((OPTIND - 1))"

	# Read through JRX_UNAME_S so a test can pin a platform: the Windows-bash
	# refusal below is reached on no Linux or macOS runner otherwise.
	local os
	os="${JRX_UNAME_S:-${JB_UNAME_S:-$(uname -s)}}"
	case "${os}" in
	Darwin)
		echo "brew"
		;;
	Linux)
		local ID="" ID_LIKE=""
		# JRX_OS_RELEASE lets a test pin a distro, as JRX_UNAME_S pins an OS.
		local osr="${JRX_OS_RELEASE:-${JB_OS_RELEASE:-/etc/os-release}}"
		# shellcheck source=/dev/null
		[ -f "${osr}" ] && . "${osr}"
		case "${ID_LIKE:-} ${ID:-}" in
		*debian* | *ubuntu*) echo "apt" ;;
		*arch* | *cachyos* | *manjaro*) echo "pacman" ;;
		*fedora* | *rhel* | *centos* | *rocky* | *alma*) echo "dnf" ;;
		*suse*) echo "zypper" ;;
		*alpine*) echo "apk" ;;
		*)
			printf 'error: unrecognized distro (ID=%s)\n' "${ID}" >&2
			printf '       Use --section to specify a package manager.\n' >&2
			return 1
			;;
		esac
		;;
	*_NT-*)
		# A bash on native Windows reports <ENV>_NT-<version> (every such
		# environment does); there is no bash path on native Windows any
		# more. Say what to run instead of "unsupported OS".
		printf 'error: bash on native Windows (%s) is not supported\n' "${os}" >&2
		printf '       Use PowerShell:  irm https://just-buildit.github.io/get-jrx.ps1 | iex\n' >&2
		printf '       or WSL, where this runs as on any Linux.\n' >&2
		return 1
		;;
	*)
		printf "error: unsupported OS '%s'\n" "${os}" >&2
		return 1
		;;
	esac

}

# ---------------------------------------------------------------------------
# get-pkg-version
# ---------------------------------------------------------------------------
get-pkg-version() {

	local HELP
	IFS= read -r -d '' HELP <<-'EOF' || true
		Usage: get-pkg-version PM PKG

		  Print the installed version of PKG using package manager PM.
		  Prints nothing (not an error) if the package is not installed.

		Options:
		  -h  Show this message and exit.

		Arguments:
		  PM   Package manager name: apt, pacman, brew, dnf, zypper, apk,
		       winget.
		  PKG  Package name as known to the package manager.

		Examples:
		  get-pkg-version apt curl
		  get-pkg-version pacman bash
	EOF

	local OPTARG="" OPTIND=0
	while getopts ":h" option; do
		case $option in
		h)
			echo "${HELP}"
			return 0
			;;
		\?)
			echo "Invalid option: -${OPTARG}"
			echo "${HELP}"
			return 1
			;;
		esac
	done
	shift "$((OPTIND - 1))"

	local pm="${1:-}" pkg="${2:-}" out
	case "${pm}" in
	pacman)
		out=$(pacman -Q "${pkg}" 2>/dev/null) || true
		if [[ -n "${out}" ]]; then printf '%s\n' "${out#* }"; fi
		;;
	apt)
		dpkg-query -W -f='${Version}' "${pkg}" 2>/dev/null || true
		;;
	brew)
		out=$(brew list --versions "${pkg}" 2>/dev/null) || true
		if [[ -n "${out}" ]]; then printf '%s\n' "${out#* }"; fi
		;;
	dnf | zypper)
		if rpm -q "${pkg}" &>/dev/null; then
			out=$(rpm -q --queryformat '%{VERSION}-%{RELEASE}' "${pkg}" 2>/dev/null) || true
			[[ -n "${out}" ]] && printf '%s\n' "${out}"
		fi
		;;
	apk)
		out=$(apk info "${pkg}" 2>/dev/null | head -1) || true
		if [[ -n "${out}" ]]; then
			local name="${out%% *}"
			printf '%s\n' "${name#"${pkg}"-}"
		fi
		;;
	winget)
		local _w
		_w="$(winget-bin)" || return 0
		# winget.exe writes CRLF, which would otherwise ride along on the
		# version and compare unequal to every string it should match.
		#
		# The Name column contains spaces, so the version is not a fixed
		# field number: it is the token AFTER the one that equals the id.
		# Passed through ENVIRON rather than -v, which processes escape
		# sequences in the assignment.
		out=$("${_w}" list --id "${pkg}" --exact --disable-interactivity \
			2>/dev/null | tr -d '\r') || true
		[ -n "${out}" ] || return 0
		printf '%s\n' "${out}" | _pkg_id="${pkg}" awk \
			'{for (i = 1; i <= NF; i++) if ($i == ENVIRON["_pkg_id"]) {
				print $(i + 1); exit
			}}'
		;;
	*)
		printf "error: unknown package manager '%s'\n" "${pm}" >&2
		return 1
		;;
	esac

}
