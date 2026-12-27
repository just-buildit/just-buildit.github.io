#!/bin/bash
# ############################################################################
# LIBRARY: toml.sh                                                           #
# PACKAGE: just-runit                                                       #
# ############################################################################
# Pure-bash parser for the TOML subset used by just-runit dependency files:#
#   [group.pm] sections with packages = [...] and cmd = [...] arrays.       #
# All parse functions read from stdin.                                       #
# ############################################################################

(return 0 2>/dev/null) || (echo "This file must be sourced." && exit)

# ---------------------------------------------------------------------------
# TOML_KNOWN_PMS — the package-manager section names this project knows.
#
# THE declaration. A manifest section is only recognised as a group when its
# second component is one of these, so a name added to install-deps but not
# to this list produces "no packages or cmd found" — a message about the
# manifest, for a bug in the code. That is how the winget section first
# failed.
#
# Other places restate it for a reader. Four of them are gated: an arm in
# install-deps' _do_install, the "Supported package managers" block of its
# --help, the "One of:" line in get-pkg-mgr's help, the manager table in
# docs/install-deps.md and the sections in template.toml — `every known
# package manager is installable and documented` in test/install-deps.bats
# derives the set from HERE and fails on any that disagrees, and its sibling
# fails on a _do_install arm this array omits. toml-discover-groups's own
# help below is prose about this array and is not gated.
# ---------------------------------------------------------------------------
TOML_KNOWN_PMS=(apt pacman brew dnf zypper apk winget)

# ---------------------------------------------------------------------------
# toml-strings
# ---------------------------------------------------------------------------
toml-strings() {

	local HELP
	IFS= read -r -d '' HELP <<-'EOF' || true
		Usage: toml-strings TEXT

		  Extract each double-quoted string value from TEXT, one per line.
		  Strips surrounding whitespace and skips empty quoted strings.

		Options:
		  -h  Show this message and exit.

		Arguments:
		  TEXT  Raw TOML fragment containing one or more double-quoted strings.

		Examples:
		  toml-strings '"curl", "wget"'   # prints: curl\nwget
		  toml-strings '"a", "", "b"'     # prints: a\nb  (empty string skipped)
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

	local s="${1:-}" val
	while [[ "$s" == *'"'* ]]; do
		s="${s#*\"}"
		val="${s%%\"*}"
		[[ -n "$val" ]] && printf '%s\n' "$val"
		s="${s#*\"}"
	done

}

# ---------------------------------------------------------------------------
# toml-get-array
# ---------------------------------------------------------------------------
toml-get-array() {

	local HELP
	IFS= read -r -d '' HELP <<-'EOF' || true
		Usage: toml-get-array GROUP SECTION KEY   (stdin: TOML content)

		  Print each value in KEY = [...] under [GROUP.SECTION], one per line.
		  Handles both inline ( key = ["a","b"] ) and multiline array syntax.
		  Reads TOML content from stdin.

		Options:
		  -h  Show this message and exit.

		Arguments:
		  GROUP    The top-level group name (e.g. "runtime", "dev").
		  SECTION  The package manager or sub-section (e.g. "apt", "pacman").
		  KEY      The array key to extract (e.g. "packages", "cmd").

		Examples:
		  printf '[runtime.apt]\npackages = ["curl"]\n' | toml-get-array runtime apt packages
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

	local group="${1:-}" section="${2:-}" key="${3:-}"
	local target="[${group}.${section}]"
	local in_section=0 in_array=0 line rest
	while IFS= read -r line; do
		# A TOML file checked out on Windows has CRLF endings, and `read`
		# strips only the newline. The section test below is an exact string
		# compare, so a trailing CR made "[dev.apt]" match nothing and this
		# function returned success with no output — a file that parsed to
		# silence rather than to an error.
		line="${line%$'\r'}"
		if [[ "$line" =~ ^\[.*\] ]]; then
			[[ "$line" == "$target" ]] && in_section=1 || in_section=0
			in_array=0
			continue
		fi
		[[ $in_section -eq 0 ]] && continue
		if [[ $in_array -eq 0 ]] && [[ "$line" =~ ^[[:space:]]*${key}[[:space:]]*= ]]; then
			[[ "$line" != *\[* ]] && continue
			rest="${line#*\[}"
			if [[ "$rest" == *\]* ]]; then
				toml-strings "${rest%%\]*}"
			else
				in_array=1
				toml-strings "$rest"
			fi
		elif [[ $in_array -eq 1 ]]; then
			if [[ "$line" == *\]* ]]; then
				toml-strings "${line%%\]*}"
				in_array=0
			else
				toml-strings "$line"
			fi
		fi
	done

}

# ---------------------------------------------------------------------------
# toml-records
#
# The general reader: every key of a TOML document, as records a caller can
# validate and apply, where the readers above each answer one question about
# a dependency file. The bash twin of Read-JbToml in toml.ps1; setup-system
# reads a machine file through each, and a test holds them to one key set.
#
# Pure bash, like the rest of this file: setup-system reads a machine file
# before its deps step has installed awk on a box that ships none.
# ---------------------------------------------------------------------------

# _toml_code LINE -- LINE without its comment: from the first # outside a
# quoted string. Quotes are "..." (with \" escapes) and '...'.
_toml_code() {
	local line="$1" out="" c q="" i
	for ((i = 0; i < ${#line}; i++)); do
		c="${line:i:1}"
		if [[ -n ${q} ]]; then
			out+="${c}"
			if [[ ${c} == "\\" && ${q} == '"' ]]; then
				out+="${line:i+1:1}"
				i=$((i + 1))
			elif [[ ${c} == "${q}" ]]; then
				q=""
			fi
			continue
		fi
		case "${c}" in
		'#') break ;;
		'"' | "'") q="${c}" ;;
		esac
		out+="${c}"
	done
	printf '%s' "${out}"
}

# _toml_trim TEXT -- TEXT without leading and trailing whitespace.
_toml_trim() {
	local t="$1"
	t="${t#"${t%%[![:space:]]*}"}"
	printf '%s' "${t%"${t##*[![:space:]]}"}"
}

# _toml_unquote TEXT -- a "basic" or 'literal' string's contents; anything
# else as it is.
_toml_unquote() {
	local t="$1"
	if [[ ${t} == \"*\" && ${#t} -ge 2 ]]; then
		t="${t:1:${#t}-2}"
		printf '%s' "${t//\\\"/\"}"
	elif [[ ${t} == \'*\' && ${#t} -ge 2 ]]; then
		printf '%s' "${t:1:${#t}-2}"
	else
		printf '%s' "${t}"
	fi
}

# _toml_header TEXT -- a table header's name (inside the brackets), its
# dot-separated segments unquoted and joined by dots: a."b c" is a.b c.
_toml_header() {
	local text="$1" seg="" out="" c q="" i
	for ((i = 0; i < ${#text}; i++)); do
		c="${text:i:1}"
		if [[ -n ${q} ]]; then
			[[ ${c} == "${q}" ]] && q="" || seg+="${c}"
			continue
		fi
		case "${c}" in
		'"' | "'") q="${c}" ;;
		.)
			out+="$(_toml_trim "${seg}")."
			seg=""
			;;
		*) seg+="${c}" ;;
		esac
	done
	printf '%s' "${out}$(_toml_trim "${seg}")"
}

toml-records() {

	local HELP
	IFS= read -r -d '' HELP <<-'EOF' || true
		Usage: toml-records   (stdin: TOML content)

		  Print every key of the document, one record per line:

		    TABLE<TAB>KEY<TAB>KIND<TAB>VALUE

		  TABLE is the header's dotted name, quotes removed ("" before the
		  first header); KEY is unquoted. KIND is s for a string, a for one
		  element of an array (one record each, in order), e for an empty
		  array, and r for anything else (a number, a boolean), its text as
		  written. Comments and blank lines produce nothing; CRLF is read as
		  LF.

		  A line that is neither a header nor KEY = VALUE, an array of tables
		  ([[x]]), or an array that never closes is an error: it is named on
		  stderr with its line number, and the status is 1.

		Options:
		  -h  Show this message and exit.

		Examples:
		  printf '[git]\n"pull.rebase" = "true"\n' | toml-records
		  # git<TAB>pull.rebase<TAB>s<TAB>true
		  printf '[setup]\nskip = ["pwsh", "claude"]\n' | toml-records
		  # setup<TAB>skip<TAB>a<TAB>pwsh
		  # setup<TAB>skip<TAB>a<TAB>claude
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

	local raw line table="" key value n=0 pending="" pending_key="" start=0
	local re_key='^("[^"]*"|'"'"'[^'"'"']*'"'"'|[A-Za-z0-9_.-]+)[[:space:]]*=[[:space:]]*(.*)$'
	while IFS= read -r raw || [[ -n ${raw} ]]; do
		n=$((n + 1))
		line="$(_toml_code "${raw%$'\r'}")"
		if [[ -n ${pending_key} ]]; then
			pending+=" ${line}"
			[[ ${line} == *\]* ]] || continue
			line="${pending}"
			key="${pending_key}"
			pending_key=""
		else
			line="$(_toml_trim "${line}")"
			[[ -z ${line} ]] && continue
			if [[ ${line} == '[['* ]]; then
				printf 'toml: line %d: an array of tables (%s) is not supported\n' \
					"${n}" "${line}" >&2
				return 1
			fi
			if [[ ${line} == '['*']' ]]; then
				table="$(_toml_header "${line:1:${#line}-2}")"
				continue
			fi
			if [[ ! ${line} =~ ${re_key} ]]; then
				printf 'toml: line %d: not a table header or KEY = VALUE: %s\n' \
					"${n}" "${line}" >&2
				return 1
			fi
			key="$(_toml_unquote "${BASH_REMATCH[1]}")"
			value="$(_toml_trim "${BASH_REMATCH[2]}")"
			if [[ ${value} == '['* && ${value} != *']'* ]]; then
				pending_key="${key}"
				pending="${value}"
				start=${n}
				continue
			fi
			line="${value}"
		fi
		value="$(_toml_trim "${line}")"
		if [[ ${value} == '['* ]]; then
			local inner="${value#\[}" got=0 el
			inner="${inner%%\]*}"
			while IFS= read -r el; do
				printf '%s\t%s\ta\t%s\n' "${table}" "${key}" "${el}"
				got=1
			done < <(toml-strings "${inner}")
			[[ ${got} -eq 1 ]] || printf '%s\t%s\te\t\n' "${table}" "${key}"
		elif [[ ${value} == \"* || ${value} == \'* ]]; then
			printf '%s\t%s\ts\t%s\n' "${table}" "${key}" "$(_toml_unquote "${value}")"
		else
			printf '%s\t%s\tr\t%s\n' "${table}" "${key}" "${value}"
		fi
	done
	if [[ -n ${pending_key} ]]; then
		printf 'toml: line %d: the array %s never closes\n' "${start}" "${pending_key}" >&2
		return 1
	fi
	return 0

}

# ---------------------------------------------------------------------------
# toml-get-packages
# ---------------------------------------------------------------------------
toml-get-packages() {

	local HELP
	IFS= read -r -d '' HELP <<-'EOF' || true
		Usage: toml-get-packages GROUP SECTION   (stdin: TOML content)

		  Print packages = [...] values from [GROUP.SECTION], one per line.
		  Reads TOML content from stdin.

		Options:
		  -h  Show this message and exit.

		Arguments:
		  GROUP    The top-level group name (e.g. "runtime", "dev").
		  SECTION  The package manager name (e.g. "apt", "pacman").

		Examples:
		  cat deps.toml | toml-get-packages runtime apt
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

	toml-get-array "${1:-}" "${2:-}" "packages"

}

# ---------------------------------------------------------------------------
# toml-get-cmd
# ---------------------------------------------------------------------------
toml-get-cmd() {

	local HELP
	IFS= read -r -d '' HELP <<-'EOF' || true
		Usage: toml-get-cmd GROUP SECTION   (stdin: TOML content)

		  Print cmd = [...] values from [GROUP.SECTION], one per line.
		  Reads TOML content from stdin.

		Options:
		  -h  Show this message and exit.

		Arguments:
		  GROUP    The top-level group name (e.g. "runtime", "dev").
		  SECTION  The package manager name (e.g. "apt", "pacman").

		Examples:
		  cat deps.toml | toml-get-cmd runtime apt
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

	toml-get-array "${1:-}" "${2:-}" "cmd"

}

# ---------------------------------------------------------------------------
# toml-get-tool-groups
# ---------------------------------------------------------------------------
toml-get-tool-groups() {

	local HELP
	IFS= read -r -d '' HELP <<-'EOF' || true
		Usage: toml-get-tool-groups TOOL   (stdin: TOML content)

		  Print comma-separated group names from [tools.TOOL].groups = [...].
		  Prints nothing if the key is absent. Reads TOML content from stdin.

		Options:
		  -h  Show this message and exit.

		Arguments:
		  TOOL  The tool name as it appears in [tools.TOOL] (e.g. "install-deps").

		Examples:
		  cat bootstrap.toml | toml-get-tool-groups install-deps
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

	local tool="${1:-}" g out=""
	while IFS= read -r g; do
		[[ -z "$g" ]] && continue
		out="${out:+${out},}${g}"
	done < <(toml-get-array "tools" "$tool" "groups")
	printf '%s' "$out"

}

# ---------------------------------------------------------------------------
# toml-discover-groups
# ---------------------------------------------------------------------------
toml-discover-groups() {

	local HELP
	IFS= read -r -d '' HELP <<-'EOF' || true
		Usage: toml-discover-groups [PM ...]   (stdin: TOML content)

		  Scan for [group.pm] headers where pm is a known package manager.
		  Print comma-separated group names in file order, deduplicated.
		  Pass custom PM names as arguments to override the built-in list.
		  Reads TOML content from stdin.

		Options:
		  -h  Show this message and exit.

		Arguments:
		  PM ...  Optional list of package manager names to recognise.
		          Defaults to TOML_KNOWN_PMS: apt pacman brew dnf zypper
		          apk winget.

		Examples:
		  cat deps.toml | toml-discover-groups
		  cat deps.toml | toml-discover-groups apt pacman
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

	local -a known
	if [[ $# -gt 0 ]]; then
		known=("$@")
	else
		known=("${TOML_KNOWN_PMS[@]}")
	fi
	local line inner group pm seen="" out="" k found
	while IFS= read -r line; do
		line="${line%$'\r'}"
		# Anchored at $, so a trailing CR fails the match outright and every
		# group in a CRLF file goes undiscovered.
		[[ "$line" =~ ^\[.*\..*\]$ ]] || continue
		inner="${line:1:${#line}-2}"
		group="${inner%%.*}"
		pm="${inner#*.}"
		[[ "$pm" == *.* ]] && continue
		found=0
		for k in "${known[@]}"; do [[ "$pm" == "$k" ]] && found=1 && break; done
		[[ $found -eq 0 ]] && continue
		[[ ",${seen}," == *",${group},"* ]] && continue
		seen="${seen:+${seen},}${group}"
		out="${out:+${out},}${group}"
	done
	printf '%s' "$out"

}

# ---------------------------------------------------------------------------
# The names before every library function was spelled with a dash. Scripts
# written for them keep working; new ones use the names above.
# ---------------------------------------------------------------------------
toml_strings() { toml-strings "$@"; }
toml_get_array() { toml-get-array "$@"; }
toml_get_packages() { toml-get-packages "$@"; }
toml_get_cmd() { toml-get-cmd "$@"; }
toml_get_tool_groups() { toml-get-tool-groups "$@"; }
toml_discover_groups() { toml-discover-groups "$@"; }
toml_records() { toml-records "$@"; }
