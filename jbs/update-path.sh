#!/bin/bash
# ############################################################################
# EXECUTABLE: update-path.sh                                                 #
# PACKAGE: just-runit                                                       #
# ############################################################################
# Put ~/.local/bin on PATH for good, in every shell this user has. That is   #
# where get-jrx.sh installs jrx and where tools such as just-makeit's `jm`,   #
# uv and pipx link their commands; it is on PATH by default almost nowhere.  #
#                                                                            #
#   bash      ~/.bashrc                                                      #
#   zsh       ~/.zshrc, when zsh is installed or ~/.zshrc exists, and always #
#             on macOS, where zsh is the login shell and reads no ~/.bashrc  #
#                                                                            #
# (Native Windows is update-path.ps1, which edits the USER Path in the      #
# registry; there is no bash there.)                                         #
#                                                                            #
# An rc file is left alone when it already has an uncommented line naming   #
# .local/bin, or sources just-runit's own bashrc.sh or profile.sh (which    #
# put it on PATH): a user's own line is never rewritten. Otherwise a marked  #
# block is appended, and a later run finds it and changes nothing.           #
#                                                                            #
# Run through the jrx function (jbx-shell.sh), the calling shell gets the    #
# directory too, at once: the function exports JRX_RELOAD_MARKER, and this    #
# appends `path DIR` there.                                                  #
#                                                                            #
# Prints one line per place: what it wrote there, or why it wrote nothing.   #
#                                                                            #
# Environment:                                                               #
#   JRX_UPDATE_PATH_DIR  the directory (default ~/.local/bin; tests)          #
#   JRX_UNAME_S          what `uname -s` says (tests)                         #
#                                                                            #
# Example:                                                                   #
#   jrx update-path                                                          #
# ############################################################################
# shellcheck disable=SC2016  # rc-file and PowerShell text: their $, not ours
set -euo pipefail
IFS=$'\n\t'

_UP_DIR="${JRX_UPDATE_PATH_DIR:-${JB_UPDATE_PATH_DIR:-${HOME}/.local/bin}}"
_UP_BEGIN='# >>> just-runit update-path >>>'
_UP_END='# <<< just-runit update-path <<<'
# As releases up to 0.25 wrote them; _up_rc renames them in place.
_UP_OLD_BEGIN='# >>> just-bashit update-path >>>'
_UP_OLD_END='# <<< just-bashit update-path <<<'

_up_say() { printf 'update-path: %s\n' "$*"; }

# _up_tilde PATH -- PATH with a leading $HOME shown as ~.
_up_tilde() {
	# shellcheck disable=SC2088  # a ~ to print, not to expand
	case "$1" in
	"${HOME}"/*) printf '~/%s\n' "${1#"${HOME}"/}" ;;
	*) printf '%s\n' "$1" ;;
	esac
}

# _up_block -- the lines the block holds. POSIX sh, so bash and zsh read it
# alike; $HOME is left for the shell, so the line survives a moved home.
_up_block() {
	local dir="${_UP_DIR}"
	[[ ${dir} == "${HOME}/"* ]] && dir='${HOME}/'"${dir#"${HOME}"/}"
	printf '%s\n' "${_UP_BEGIN}"
	printf 'case ":${PATH}:" in *":%s:"*) ;; *) export PATH="%s:${PATH}" ;; esac\n' \
		"${dir}" "${dir}"
	printf '%s\n' "${_UP_END}"
}

# _up_covered FILE -- the first line of FILE that already puts the directory
# on PATH (an uncommented line naming it, or sourcing just-runit's
# bashrc.sh / profile.sh), with its number; nothing when there is none.
_up_covered() {
	local line n=0 name="${_UP_DIR#"${HOME}"/}"
	[[ -f $1 ]] || return 0
	while IFS= read -r line || [[ -n ${line} ]]; do
		n=$((n + 1))
		[[ ${line} == "${_UP_BEGIN}" ]] && return 0
		[[ ${line} =~ ^[[:space:]]*# ]] && continue
		if [[ ${line} == *"${name}"* ||
			${line} =~ just-(runit|bashit)/(bashrc|profile)\.sh ]]; then
			printf '%s: %s\n' "${n}" "${line}"
			return 0
		fi
	done <"$1"
}

# _up_rename FILE -- the old markers' lines under their new names, every other
# line as it was. Written through FILE, so a symlinked one stays a link.
_up_rename() {
	local l out=""
	while IFS= read -r l || [[ -n ${l} ]]; do
		case "${l}" in
		"${_UP_OLD_BEGIN}") l="${_UP_BEGIN}" ;;
		"${_UP_OLD_END}") l="${_UP_END}" ;;
		esac
		out+="${l}"$'\n'
	done <"$1"
	printf '%s' "${out}" >"$1"
}

# _up_rc FILE -- ensure FILE puts the directory on PATH; say what happened.
_up_rc() {
	local file="$1" shown covered
	shown="$(_up_tilde "${file}")"
	if [[ -f ${file} ]] && grep -qxF "${_UP_BEGIN}" "${file}"; then
		_up_say "${shown}: already has the just-runit block -- unchanged"
		return 0
	fi
	if [[ -f ${file} ]] && grep -qxF "${_UP_OLD_BEGIN}" "${file}"; then
		_up_rename "${file}"
		_up_say "${shown}: the block's markers now say just-runit"
		return 0
	fi
	covered="$(_up_covered "${file}")"
	if [[ -n ${covered} ]]; then
		_up_say "${shown}: line ${covered%%: *} already covers it -- unchanged"
		return 0
	fi
	{
		[[ -s ${file} ]] && printf '\n'
		_up_block
	} >>"${file}"
	_up_say "${shown}: appended"
	_up_block | sed 's/^/    /'
}

# _up_this_shell -- the directory on the calling shell's PATH now, through
# the jrx function's reload marker, when there is one to write.
_up_this_shell() {
	local marker="${JRX_RELOAD_MARKER:-${JB_RELOAD_MARKER:-}}"
	if [[ -n ${marker} ]]; then
		mkdir -p "${marker%/*}"
		printf 'path %s\n' "${_UP_DIR}" >>"${marker}"
		_up_say "this shell: jrx puts $(_up_tilde "${_UP_DIR}") on PATH when this exits"
	else
		case ":${PATH}:" in
		*":${_UP_DIR}:"*) ;;
		*) _up_say "this shell: open a new one to see it (not run through the jrx function)" ;;
		esac
	fi
}

_up_main() {
	local rc=0 os
	os="${JRX_UNAME_S:-${JB_UNAME_S:-$(uname -s 2>/dev/null || echo unknown)}}"
	_up_rc "${HOME}/.bashrc"
	if [[ ${os} == Darwin || -f "${HOME}/.zshrc" ]] || command -v zsh >/dev/null 2>&1; then
		_up_rc "${HOME}/.zshrc"
	fi
	_up_this_shell
	return "${rc}"
}

_up_main "$@"
