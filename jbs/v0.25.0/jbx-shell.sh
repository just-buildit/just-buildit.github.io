# shellcheck shell=sh
# ############################################################################
# LIBRARY: jbx-shell.sh                                                      #
# PACKAGE: just-runit                                                       #
# ############################################################################
# `jrx` and `jbx` shell FUNCTIONS that apply what setup-system changed to   #
# the shell that ran it (jrx is the name; jbx its alias, just-bashit#308).   #
# Instead of telling you to open a new one.                                  #
#                                                                            #
# Why a function: jrx runs setup-system as a child process, and no child can #
# change its parent's environment -- that is Unix, not a choice. A function  #
# runs IN the caller's shell, so it can source what the child wrote.         #
#                                                                            #
# The handshake. The function exports JRX_CALLER_APPLIES=1 for the child,    #
# and JRX_RELOAD_MARKER, the marker's path (jb_reload_marker below). Whatever #
# jrx runs -- setup-system, or ANY script -- may append to that file what    #
# the shell now lacks, one directive per line:                               #
#                                                                            #
#   path DIR       put DIR first on PATH, once                               #
#   profile FILE   source FILE (POSIX: every shell)                          #
#   bashrc FILE    source FILE when this shell is bash (it is bash-only)     #
#                                                                            #
# A third-party script writes `path` lines only, and only when the variable  #
# is set (`[ -n "${JRX_RELOAD_MARKER:-${JB_RELOAD_MARKER:-}}" ] && echo "path $d" >>"$_"`):        #
# profile and bashrc name just-runit's own files, which are written to be   #
# sourced again (PATH entries are added once; a live ssh-agent is adopted,   #
# never a second one started). The user's own ~/.profile is not -- Debian's #
# stock one prepends ~/bin unconditionally -- so it is never re-run.         #
# Append (>>), never truncate: more than one writer may share one call.      #
#                                                                            #
# The function removes the marker before the call and after it, and a run   #
# started any other way (bash setup-system.sh, a script) has neither         #
# variable, writes no marker, and prints the "open a new shell" hint         #
# instead, so a stale marker cannot be applied to some later shell. In       #
# PowerShell, get-jrx.ps1's jrx function sets both too, with a marker of its  #
# own, and applies the `path` lines to $env:PATH.                            #
#                                                                            #
# POSIX sh on purpose -- no `local`, no [[ ]], no arrays -- so it works the  #
# same in bash, zsh, dash and busybox ash, on every distro. Installed by     #
# get-jrx.sh (which sources it at once) and by setup-system's shell step;     #
# bashrc.sh sources it in every later shell.                                 #
#                                                                            #
# Example:                                                                   #
#   . ~/.local/share/just-bashit/jbx-shell.sh                                #
#   jrx setup-system          # "jrx: applied to this shell: ..."            #
# ############################################################################

# Where setup-system leaves the marker. One derivation, read by both sides:
# setup-system calls jb_reload_marker too (it sources this file).
jb_reload_marker() {
	printf '%s\n' "${XDG_STATE_HOME:-${HOME}/.local/state}/just-bashit/reload"
}

# _jbx_call NAME [ARGS...] -- run the installed NAME with the handshake.
_jbx_call() {
	_jbx_name=$1
	shift
	_jbx_mark=$(jb_reload_marker)
	rm -f "${_jbx_mark}"
	# Its directory exists, so a script can append with a bare >>.
	mkdir -p "${_jbx_mark%/*}" 2>/dev/null
	# Both names, so a runner from before the rename still applies it.
	JRX_CALLER_APPLIES=1 JRX_RELOAD_MARKER="${_jbx_mark}" JB_CALLER_APPLIES=1 JB_RELOAD_MARKER="${_jbx_mark}" command "${_jbx_name}" "$@" # jb-compat
	_jbx_rc=$?
	if [ -f "${_jbx_mark}" ]; then
		_jbx_done=""
		while IFS=' ' read -r _jbx_kind _jbx_arg; do
			case "${_jbx_kind}" in
			profile)
				# shellcheck disable=SC1090  # the path is the marker's
				[ -r "${_jbx_arg}" ] && . "${_jbx_arg}" &&
					_jbx_done="${_jbx_done} ${_jbx_arg##*/}"
				;;
			bashrc)
				if [ -n "${BASH_VERSION:-}" ] && [ -r "${_jbx_arg}" ]; then
					# shellcheck disable=SC1090
					. "${_jbx_arg}" && _jbx_done="${_jbx_done} ${_jbx_arg##*/}"
				fi
				;;
			path)
				case ":${PATH}:" in
				*":${_jbx_arg}:"*) ;;
				*)
					PATH="${_jbx_arg}${PATH:+:${PATH}}"
					export PATH
					_jbx_done="${_jbx_done} PATH+=${_jbx_arg}"
					;;
				esac
				;;
			esac
		done <"${_jbx_mark}"
		rm -f "${_jbx_mark}"
		# Commands found before the run may now resolve elsewhere.
		hash -r 2>/dev/null || true
		if [ -n "${_jbx_done}" ]; then
			printf '%s: applied to this shell:%s\n' "${_jbx_name}" "${_jbx_done}" >&2
		fi
	fi
	unset _jbx_name _jbx_mark _jbx_done _jbx_kind _jbx_arg
	return "${_jbx_rc}"
}

jbx() { _jbx_call jbx "$@"; }

# An install from before jrx existed has only jbx: run that one. The PATH
# is searched by hand: `command -v jrx` finds this function itself. It is
# walked with ${%%}, not split on IFS, which zsh does not do unasked.
jrx() {
	if (
		_jbx_p="${PATH}:"
		while [ -n "${_jbx_p}" ]; do
			_jbx_d=${_jbx_p%%:*}
			[ -x "${_jbx_d:-.}/jrx" ] && exit 0
			_jbx_p=${_jbx_p#*:}
		done
		exit 1
	); then
		_jbx_call jrx "$@"
	else
		_jbx_call jbx "$@"
	fi
}
