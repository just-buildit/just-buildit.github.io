#!/usr/bin/env bash
# ############################################################################
# SCRIPT: get-jrx.sh                                                          #
# PACKAGE: just-runit                                                       #
# ############################################################################
# Installs just-runit (alias: jrx) to ~/.local/bin.                          #
#                                                                             #
# Must be sourced so PATH exports reach the calling shell:                   #
#   . <(curl -sSL https://just-buildit.github.io/get-jrx.sh)                 #
#                                                                             #
# To force reinstall even when already current:                              #
#   JRX_REINSTALL=1 . <(curl -sSL https://just-buildit.github.io/get-jrx.sh)
#                                                                             #
# To install one release, and only the jrx whose SHA-256 you were given:     #
#   JRX_VERSION=1.2.3 JRX_SHA256=<hash> . ./get-jrx.sh                        #
# Anything else is refused, and what is installed is left as it was.          #
# ############################################################################

# _curl_tls_init -- the TLS options every curl fetch passes, in _CURL_TLS:
# --ssl-revoke-best-effort on a Schannel curl (Git for Windows), so an
# unreachable OCSP/CRL endpoint is not a failed install. A COPY of pkg.sh's,
# which is canonical and says why; this script installs jrx, so no library
# exists yet. Unset again at the end, with the array.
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

# Wrapped in a function so locals don't leak and we can clean up afterward.
_jb_install() {

	local INSTALL_DIR="${HOME}/.local/bin"
	local RAW_BASE
	# Pages CDN mirror of src/just_runit/ (not rate-limited raw.github).
	RAW_BASE="https://just-buildit.github.io/jbs"
	local want_ver="${JRX_VERSION:-}" want_sum="${JRX_SHA256:-}"
	want_ver="${want_ver#v}"
	# Each release keeps a folder of its own; without a version, the latest.
	local RUNIT_URL="${RAW_BASE}${want_ver:+/v${want_ver}}/just-runit"

	local BOLD="\033[1m"
	local GREEN="\033[1;32m"
	local CYAN="\033[1;36m"
	local YELLOW="\033[1;33m"
	local RESET="\033[0m"

	_jb_say() { printf "${CYAN}  ->  ${RESET}${BOLD}%s${RESET}\n" "$*"; }
	_jb_ok() { printf "${GREEN}  ok  ${RESET}%s\n" "$*"; }
	_jb_warn() { printf "${YELLOW}  !!  ${RESET}%s\n" "$*"; }

	# -- disclaimer ------------------------------------------------------------

	printf '%b' "${YELLOW}${BOLD}"
	printf '  +----------------------------------------------------------+\n'
	printf '  |  This script is provided AS IS, without warranty of any  |\n'
	printf '  |  kind. Review the source before running:                 |\n'
	printf '  |  https://just-buildit.github.io/get-jrx.sh                |\n'
	printf '  |                                                          |\n'
	printf '  |  The tool it installs fetches and executes arbitrary     |\n'
	printf '  |  code from URLs you provide. It performs no review,      |\n'
	printf '  |  scanning, or sandboxing. You are solely responsible     |\n'
	printf '  |  for what you choose to run.                             |\n'
	printf '  |                                                          |\n'
	printf '  |  Use at your own risk.                                   |\n'
	printf '  +----------------------------------------------------------+\n'
	printf '%b\n' "${RESET}"

	# -- what was asked for ----------------------------------------------------

	# Before anything is made. A hash that is not one could never match, and
	# would be reported as a bad download.
	if [[ -n ${want_ver} && ! ${want_ver} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
		printf "\033[1;31m  !!  \033[0mJRX_VERSION=%s is not a version like 1.2.3; nothing was installed\n" \
			"${want_ver}" >&2
		return 1
	fi
	# Set but empty is a hash that got lost (a missing CI variable), not
	# nobody asking for one.
	if [[ -n ${JRX_SHA256+set} && -z ${want_sum} ]]; then
		printf "\033[1;31m  !!  \033[0mJRX_SHA256 is empty; nothing was installed\n" >&2
		return 1
	fi
	want_sum=$(printf '%s' "${want_sum}" | tr 'A-F' 'a-f')
	if [[ -n ${want_sum} && ! ${want_sum} =~ ^[0-9a-f]{64}$ ]]; then
		printf "\033[1;31m  !!  \033[0mJRX_SHA256 is not a SHA-256 (64 hex digits); nothing was installed\n" >&2
		return 1
	fi

	# -- install dir -----------------------------------------------------------

	_jb_say "install dir: ${INSTALL_DIR}"
	mkdir -p "${INSTALL_DIR}"

	# -- version-aware download -----------------------------------------------

	# In TMPDIR, as every other temp file is. A mktemp that fails refuses
	# here, naming the directory: an empty path used to reach curl -o, and
	# the install reported "failed to download jb" for a fetch never made.
	local tmp_runit tmp_dir="${TMPDIR:-/tmp}"
	if ! tmp_runit=$(mktemp "${tmp_dir}/just-runit.XXXXXX"); then
		printf "\033[1;31m  !!  \033[0mcannot create a temp file in %s (TMPDIR); nothing was downloaded\n" \
			"${tmp_dir}" >&2
		return 1
	fi
	# shellcheck disable=SC2064
	trap "rm -f '${tmp_runit}'" RETURN

	_jb_say "fetching jb from ${RUNIT_URL}"
	_curl_tls_init
	# Our own pages never redirect, so a redirect is refused: with -L and
	# --max-redirs 0 curl fails, where without -L it would save the page.
	if ! curl -sSL --max-redirs 0 --fail --proto '=https' --tlsv1.2 "${_CURL_TLS[@]+"${_CURL_TLS[@]}"}" \
		-o "${tmp_runit}" "${RUNIT_URL}"; then
		printf "\033[1;31m  !!  \033[0mfailed to download jb\n" >&2
		return 1
	fi

	if [[ -n ${want_sum} ]]; then
		local got
		if command -v sha256sum >/dev/null 2>&1; then
			got=$(sha256sum <"${tmp_runit}")
		else
			got=$(shasum -a 256 <"${tmp_runit}")
		fi
		if [[ ${got%% *} != "${want_sum}" ]]; then
			printf "\033[1;31m  !!  \033[0m%s is not the file JRX_SHA256 names (got %s); nothing was installed\n" \
				"${RUNIT_URL}" "${got%% *}" >&2
			return 1
		fi
		_jb_ok "SHA-256 matches"
	fi

	local new_ver
	new_ver=$(grep '^_VERSION=' "${tmp_runit}" | cut -d'"' -f2)
	new_ver="${new_ver:-unknown}"
	if [[ -n ${want_ver} && ${new_ver} != "${want_ver}" ]]; then
		printf "\033[1;31m  !!  \033[0m%s is v%s, not v%s; nothing was installed\n" \
			"${RUNIT_URL}" "${new_ver}" "${want_ver}" >&2
		return 1
	fi

	local installed="${INSTALL_DIR}/just-runit"
	if [[ -x ${installed} ]]; then
		local cur_ver
		cur_ver=$(grep '^_VERSION=' "${installed}" | cut -d'"' -f2)
		cur_ver="${cur_ver:-unknown}"

		# With a hash the checked copy is always the one installed: the same
		# version number does not make the old file the same file.
		if [[ ${cur_ver} == "${new_ver}" && -z ${want_sum} && ${JRX_REINSTALL:-${JB_REINSTALL:-0}} != "1" ]]; then
			_jb_ok "already at v${cur_ver} — set JRX_REINSTALL=1 to force reinstall"
		else
			if [[ ${cur_ver} != "${new_ver}" ]]; then
				_jb_say "upgrading v${cur_ver} -> v${new_ver}"
			else
				_jb_say "reinstalling v${new_ver}"
			fi
			cp "${tmp_runit}" "${installed}"
			chmod +x "${installed}"
			_jb_ok "jb v${new_ver} installed"
		fi
	else
		_jb_say "installing v${new_ver}"
		cp "${tmp_runit}" "${installed}"
		chmod +x "${installed}"
		_jb_ok "jb v${new_ver} installed"
	fi

	# -- remove stale aliases from prior naming schemes -----------------------

	local stale
	for stale in jr jx jb just-buildit; do
		local stale_path="${INSTALL_DIR}/${stale}"
		if [[ -L ${stale_path} && "$(readlink -f "${stale_path}")" == "$(readlink -f "${INSTALL_DIR}/just-runit")" ]]; then
			rm -f "${stale_path}"
			_jb_warn "removed stale alias: ${stale}"
		fi
	done

	# -- `jb` and `just-buildit` are NOT created ------------------------------
	#
	# They used to symlink here, which put one token on three things: the
	# GitHub org, the PEP 517 build backend (`just-buildit`, the one that
	# actually builds), and this runner. The backend keeps the name; the
	# runner is `just-runit` and `jrx`. Both aliases are pruned above on
	# upgrade, so a box that installed them before stops carrying them.

	# -- jrx and jbx symlinks (runner shorthand, always created) --------------
	# jrx is the name; jbx is kept so existing calls work (just-bashit#308).

	ln -sf just-runit "${INSTALL_DIR}/jrx"
	ln -sf just-runit "${INSTALL_DIR}/jbx"
	_jb_ok "jrx, jbx -> just-runit"

	# -- PATH ------------------------------------------------------------------

	# This script is sourced, so this shell is the caller: it gets the
	# directory here. Every later shell gets it from update-path.sh, the one
	# implementation `jrx update-path` runs too -- ~/.bashrc, ~/.zshrc when
	# there is a zsh, and the Windows user Path. Run through the jrx just
	# installed (-n: fetched fresh, as install-uv below), so this file,
	# fetched alone, needs no copy of it. Fails soft: jrx works in this
	# shell either way, and `jrx update-path` can be run again.
	if [[ ":${PATH}:" != *":${INSTALL_DIR}:"* ]]; then
		_jb_say "adding ${INSTALL_DIR} to PATH (current shell)"
		export PATH="${INSTALL_DIR}:${PATH}"
	else
		_jb_ok "${INSTALL_DIR} already in PATH"
	fi
	if ! "${INSTALL_DIR}/just-runit" -n just-runit:update-path; then
		_jb_warn "PATH was not persisted for new shells; run: jrx update-path"
	fi

	# -- the jrx shell function -----------------------------------------------
	#
	# This script is SOURCED, so it can do what no child process can: define
	# `jrx` as a function in the caller's shell. A setup-system run through
	# it is then applied to this shell, rather than ending "open a new shell"
	# (jbx-shell.sh says how). Installed where setup-system's shell step puts
	# it, beside bashrc.sh, which sources it in every later shell -- the
	# directory is setup-system's PREFIX, spelled the same way; a test holds
	# the two spellings equal. Fails soft: without it, runs ask for a new
	# shell, as they always did.
	local jb_conf="${JRX_CONFIG_DIR:-${JB_CONFIG_DIR:-${XDG_CONFIG_HOME:-${HOME}/.config}/just-runit}}"
	local jbx_sh="${jb_conf}/jbx-shell.sh"
	mkdir -p "${jb_conf}"
	# Through the jrx just installed, which checks it.
	local jbx_src
	if jbx_src=$("${INSTALL_DIR}/just-runit" -f just-runit:jbx-shell) &&
		cp "${jbx_src}" "${jbx_sh}.new"; then
		mv -f "${jbx_sh}.new" "${jbx_sh}"
		# shellcheck source=/dev/null
		. "${jbx_sh}"
		_jb_ok "jrx runs as a shell function here: setup-system applies to this shell"
	else
		rm -f "${jbx_sh}.new"
		_jb_warn "jbx-shell.sh unavailable — setup-system will ask for a new shell"
	fi

	# -- uv (enables Python PEP 723 dep resolution) ---------------------------

	# Installed by pkg.sh's install-uv, the one installer get-jrx.sh,
	# setup-system and jrx's Python runner share, run through the jrx just
	# installed (-n: fetched fresh, so a cached older pkg.sh cannot answer).
	# It runs astral's install.sh, and refuses with the reason where it
	# cannot (no awk on a minimal Debian 13 WSL image, 2026-10-03). It
	# prints the directory uv landed in; put first on PATH here, because
	# this script is sourced and an installer's PATH change reaches only NEW
	# shells by itself. (Native Windows is get-jrx.ps1, which needs no uv.)
	# Success is claimed only when `uv` then resolves.
	if command -v uv >/dev/null 2>&1; then
		_jb_ok "uv found — Python PEP 723 support ready"
	else
		_jb_say "installing uv (Python PEP 723 support)"
		local uv_dir
		if uv_dir="$("${INSTALL_DIR}/just-runit" -n just-runit:pkg install-uv)" &&
			[[ -n ${uv_dir} ]]; then
			if [[ ":${PATH}:" != *":${uv_dir}:"* ]]; then
				export PATH="${uv_dir}:${PATH}"
			fi
			hash -r 2>/dev/null || true
		fi
		if command -v uv >/dev/null 2>&1; then
			_jb_ok "uv installed ($(uv --version 2>/dev/null))"
		else
			_jb_warn "uv was NOT installed — jrx setup-system installs it"
		fi
	fi

	# -- confirm ---------------------------------------------------------------

	printf '\n%b\n\n' "${GREEN}${BOLD}  just-runit is ready.${RESET}"
	printf '  %bjust-runit -h%b                              show help\n' \
		"${BOLD}" "${RESET}"
	printf '  %bjbx just-runit:datetime iso-8601-basic%b     quick test\n\n' \
		"${BOLD}" "${RESET}"

}

# Clean up either way, and end with the install's own status: a refused
# install that returned 0 let a CI step go on with the jrx already there.
if _jb_install "$@"; then
	unset -f _jb_install _jb_say _jb_ok _jb_warn _curl_tls_init
	unset _CURL_TLS _CURL_TLS_SET
else
	unset -f _jb_install _jb_say _jb_ok _jb_warn _curl_tls_init
	unset _CURL_TLS _CURL_TLS_SET
	false
fi
