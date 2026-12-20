# shellcheck shell=bash disable=SC2034  # globals are shared between the lib/*.sh files
# hostpilot - common helpers: output, colors, dependency checks, small utilities.
# Sourced by the hostpilot entrypoint; do not execute directly.

HP_VERSION="1.1.0"

# Global runtime flags (set by the CLI / TUI, read by the engine).
ASSUME_YES=${ASSUME_YES:-0}   # skip confirmations
DRY_RUN=${DRY_RUN:-0}         # print what would run, execute nothing
QUIET=${QUIET:-0}             # less chatter on stderr
HP_JSON=${HP_JSON:-0}         # machine readable output where supported
HP_COLOR=0

C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_BOLD='' C_DIM='' C_RESET=''

# Enable colors only when stdout is a TTY and NO_COLOR is unset.
hp_color_init() {
    local force_off=${1:-0}
    if [[ $force_off -eq 0 && -t 1 && -z ${NO_COLOR:-} && ${TERM:-dumb} != dumb ]]; then
        HP_COLOR=1
        C_RED=$'\e[31m' C_GREEN=$'\e[32m' C_YELLOW=$'\e[33m' C_BLUE=$'\e[34m'
        C_BOLD=$'\e[1m' C_DIM=$'\e[2m' C_RESET=$'\e[0m'
    else
        HP_COLOR=0
        C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_BOLD='' C_DIM='' C_RESET=''
    fi
}

# Messages go to stderr so stdout stays clean for reports / JSON.
msg()  { [[ $QUIET -eq 1 ]] || printf '%s\n' "$*" >&2; }
info() { [[ $QUIET -eq 1 ]] || printf '%s==>%s %s\n' "$C_BLUE$C_BOLD" "$C_RESET" "$*" >&2; }
ok()   { [[ $QUIET -eq 1 ]] || printf '%sOK%s  %s\n' "$C_GREEN" "$C_RESET" "$*" >&2; }
warn() { printf '%swarning:%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
err()  { printf '%serror:%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
# die MESSAGE [EXIT_CODE]
die()  { err "$1"; exit "${2:-1}"; }

hp_have() { command -v "$1" >/dev/null 2>&1; }

# Unicode box characters only on UTF-8 locales.
hp_utf8() {
    local l=${LC_ALL:-${LC_CTYPE:-${LANG:-}}}
    [[ ${l^^} == *UTF-8* || ${l^^} == *UTF8* ]]
}

# Check required local tools; print install hints for the missing ones.
# hp_require_deps CMD...
hp_require_deps() {
    local missing=() c
    for c in "$@"; do
        hp_have "$c" || missing+=("$c")
    done
    ((${#missing[@]} == 0)) && return 0
    for c in "${missing[@]}"; do
        case $c in
            ssh|scp) err "'$c' not found. Install the OpenSSH client (apt install openssh-client / dnf install openssh-clients)." ;;
            dialog)  err "'dialog' not found. Install it (apt install dialog / dnf install dialog) or use the CLI (hostpilot --help)." ;;
            sshpass) err "'sshpass' not found but a Windows password is configured. Install it (apt install sshpass / dnf install sshpass) or switch to SSH keys." ;;
            iconv|base64|sha256sum|timeout|gzip|tar) err "'$c' not found. Install coreutils/glibc-common/gzip/tar." ;;
            *) err "'$c' not found." ;;
        esac
    done
    return 1
}

hp_check_bash() {
    if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
        printf 'error: hostpilot needs bash >= 4.4 (found %s)\n' "$BASH_VERSION" >&2
        exit 1
    fi
}

# Trim leading/trailing whitespace. hp_trim "  x  " -> "x"
hp_trim() {
    local s=$1
    s=${s#"${s%%[![:space:]]*}"}
    s=${s%"${s##*[![:space:]]}"}
    printf '%s' "$s"
}

hp_is_int() { [[ $1 =~ ^[0-9]+$ ]]; }

# Timestamps (bash builtin printf %T, no fork).
hp_ts()       { printf '%(%Y%m%d-%H%M%S)T' -1; }
hp_date()     { printf '%(%Y-%m-%d)T' -1; }
hp_time()     { printf '%(%H%M%S)T' -1; }
hp_iso_now()  { printf '%(%Y-%m-%dT%H:%M:%S%z)T' -1; }
hp_epoch()    { printf '%(%s)T' -1; }

hp_user() { printf '%s' "${USER:-$(id -un 2>/dev/null || echo unknown)}"; }

# Quote a string for a POSIX shell (single quotes). Used for remote command lines.
hp_shquote() {
    local s=$1
    printf "'%s'" "${s//\'/\'\\\'\'}"
}

# Quote a list of args for a POSIX shell, space separated (safe words stay bare).
hp_shquote_args() {
    local a out=''
    for a in "$@"; do
        if [[ $a =~ ^[A-Za-z0-9_./:=@,+-]+$ ]]; then
            out+="$a "
        else
            out+="$(hp_shquote "$a") "
        fi
    done
    printf '%s' "${out% }"
}

# Escape a string for JSON and print it quoted: hp_json_str 'a"b' -> "a\"b"
hp_json_str() {
    local s=$1 out='' i c code
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/\\r}
    s=${s//$'\t'/\\t}
    s=${s//$'\b'/\\b}
    s=${s//$'\f'/\\f}
    if [[ $s == *[$'\x01'-$'\x1f\x7f']* ]]; then
        for ((i = 0; i < ${#s}; i++)); do
            c=${s:i:1}
            if [[ $c == [$'\x01'-$'\x1f\x7f'] ]]; then
                printf -v code '\\u%04x' "'$c"
                out+=$code
            else
                out+=$c
            fi
        done
        s=$out
    fi
    printf '"%s"' "$s"
}

# Join args with a separator: hp_join , a b c -> a,b,c
hp_join() {
    local sep=$1 out='' first=1 x
    shift
    for x in "$@"; do
        if ((first)); then out=$x; first=0; else out+="$sep$x"; fi
    done
    printf '%s' "$out"
}

# Human readable size from bytes.
hp_human_size() {
    local b=${1:-0}
    if ((b >= 1073741824)); then
        printf '%d.%01dG' $((b / 1073741824)) $(((b % 1073741824) * 10 / 1073741824))
    elif ((b >= 1048576)); then
        printf '%d.%01dM' $((b / 1048576)) $(((b % 1048576) * 10 / 1048576))
    elif ((b >= 1024)); then
        printf '%dK' $((b / 1024))
    else
        printf '%dB' "$b"
    fi
}

# "1 host", "2 hosts": hp_plural N WORD [PLURAL]
hp_plural() {
    if (($1 == 1)); then printf '%d %s' "$1" "$2"; else printf '%d %s' "$1" "${3:-${2}s}"; fi
}

# Shorten a path for display: /home/me/x -> ~/x
hp_tilde() {
    local p=$1
    if [[ -n ${HOME:-} && $HOME != / && $p == "$HOME"/* ]]; then p="~${p#"$HOME"}"; fi
    printf '%s' "$p"
}

# Where a documentation file is: the source tree (docs/), an installed copy
# (PREFIX/share/doc/hostpilot) or, as a last resort, its path in the repository.
hp_doc_path() {
    local f
    for f in "$HP_ROOT/docs/$1" "${HP_ROOT%/*}/doc/hostpilot/$1"; do
        [[ -f $f ]] && { printf '%s' "$f"; return 0; }
    done
    printf 'docs/%s in the hostpilot repository' "$1"
}

# Milliseconds since the epoch (no fork on bash >= 5).
hp_now_ms() {
    local t=${EPOCHREALTIME:-}
    if [[ -n $t ]]; then
        t=${t//[.,]/}
        printf '%d' $((10#$t / 1000))
    else
        date +%s%3N
    fi
}

# Ask a y/N question on the terminal. Honors ASSUME_YES and refuses when no TTY.
# With DRY_RUN=1 it answers yes without asking: every caller must honour DRY_RUN
# itself (print what would happen, change nothing).
# hp_confirm "Question" -> 0 yes, 1 answered no, 2 refused (no terminal)
hp_confirm() {
    local q=$1 ans
    [[ $ASSUME_YES -eq 1 || $DRY_RUN -eq 1 ]] && return 0
    if [[ ! -t 0 ]]; then
        err "refusing to continue without confirmation: no terminal. Re-run with --yes to confirm."
        return 2
    fi
    printf '%s%s%s [y/N] ' "$C_BOLD" "$q" "$C_RESET" >&2
    if ! read -r ans; then
        printf '\n' >&2
        return 1
    fi
    [[ ${ans,,} == y || ${ans,,} == yes ]]
}

# Temp files/dirs registered here are removed on exit.
HP_TMP_PATHS=()
# hp_mktemp_dir VARNAME  (not via $(...): the registration must happen in this shell)
hp_mktemp_dir() {
    local _d
    _d=$(mktemp -d "${TMPDIR:-/tmp}/hostpilot.XXXXXX") || return 1
    HP_TMP_PATHS+=("$_d")
    printf -v "$1" '%s' "$_d"
}
hp_cleanup() {
    local p
    for p in "${HP_TMP_PATHS[@]}"; do
        [[ -n $p && -e $p ]] && rm -rf -- "$p"
    done
    HP_TMP_PATHS=()
}
