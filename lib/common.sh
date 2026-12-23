# shellcheck shell=bash disable=SC2034  # globals are shared between the lib/*.sh files
# hostpilot - common helpers: output, colors, dependency checks, small utilities.
# Sourced by the hostpilot entrypoint; do not execute directly.

HP_VERSION="1.2.0"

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
            sha256) err "no SHA-256 tool found (sha256sum, shasum or openssl). Install coreutils or perl (shasum)." ;;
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

# Milliseconds since the epoch (no fork on bash >= 5). Bash 4.4 falls back to date(1):
# GNU date has %N; BSD/macOS date does not, so there the precision is one second.
hp_now_ms() {
    local t=${EPOCHREALTIME:-}
    if [[ -n $t ]]; then
        t=${t//[.,]/}
        printf '%d' $((10#$t / 1000))
        return 0
    fi
    t=$(date +%s%3N 2>/dev/null)
    if [[ $t =~ ^[0-9]+$ ]]; then
        printf '%s' "$t"
    else
        printf '%d' $(($(printf '%(%s)T' -1) * 1000))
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

# ------------------------------------------------------------------ portability
# hostpilot runs on Linux, macOS (bash >= 4.4 from Homebrew) and Windows Git Bash (MSYS2).
# GNU-only tools and options are wrapped here; on Linux the GNU tool is always used first,
# so behaviour there is unchanged.

# True on Windows Git Bash / MSYS2 / Cygwin (file modes are emulated there).
hp_is_msys() { [[ ${OSTYPE:-} == msys* || ${OSTYPE:-} == cygwin* ]]; }

# Absolute, symlink-free path of an existing file (portable 'readlink -f').
hp_realpath() {
    local p=$1 d l n=0
    while [[ -L $p ]] && ((n++ < 40)); do
        d=$(cd -P -- "$(dirname -- "$p")" && pwd) || return 1
        l=$(readlink -- "$p") || return 1
        [[ $l == /* ]] && p=$l || p=$d/$l
    done
    d=$(cd -P -- "$(dirname -- "$p")" && pwd) || return 1
    printf '%s/%s' "${d%/}" "$(basename -- "$p")"
}

# hp_timeout SECONDS CMD [ARGS...]: run CMD, kill it (TERM) after SECONDS; exit code 124 on
# timeout like GNU timeout. Uses timeout(1) or gtimeout (Homebrew coreutils) when present,
# otherwise a pure bash watchdog. The watchdog never holds the caller's stdout/stderr open.
hp_timeout() {
    local secs=$1
    shift
    if [[ -z ${_HP_TIMEOUT_BIN+x} ]]; then
        _HP_TIMEOUT_BIN=''
        if hp_have timeout && timeout 5 true 2>/dev/null; then
            _HP_TIMEOUT_BIN="timeout"
        elif hp_have gtimeout; then
            _HP_TIMEOUT_BIN=gtimeout
        fi
    fi
    if [[ -n $_HP_TIMEOUT_BIN ]]; then
        "$_HP_TIMEOUT_BIN" "$secs" "$@"
        return
    fi
    _hp_watchdog "$secs" "$@"
}

# _hp_watchdog SECONDS CMD...: the pure bash fallback of hp_timeout. The watchdog subshell
# reports through its own exit status: 0 only if it fired (it sent TERM to CMD), 1 if it was
# cancelled. Once it fires it ignores TERM, so cancelling it after CMD ends can never turn a
# timeout into a plain "killed by TERM" (143). The caller always waits for it: no kill -0 race.
_hp_watchdog() {
    local secs=$1 pid w rc wrc
    shift
    "$@" &
    pid=$!
    (
        sleep "$secs" &
        s=$!
        trap 'kill "$s" 2>/dev/null; exit 1' TERM
        wait "$s"
        trap '' TERM
        kill -TERM "$pid" 2>/dev/null && exit 0
        exit 1
    ) </dev/null >/dev/null 2>&1 &
    w=$!
    wait "$pid"
    rc=$?
    kill -TERM "$w" 2>/dev/null
    wait "$w" 2>/dev/null
    wrc=$?
    ((wrc == 0)) && rc=124
    return "$rc"
}

# SHA-256 of a file, hex only: sha256sum, else shasum -a 256 (macOS), else openssl.
hp_sha256() {
    local out
    if hp_have sha256sum; then
        out=$(sha256sum -- "$1") || return 1
    elif hp_have shasum; then
        out=$(shasum -a 256 -- "$1") || return 1
    elif hp_have openssl; then
        out=$(openssl dgst -sha256 -r "$1") || return 1
    else
        return 1
    fi
    # First field only: sha256sum may prefix it with '\' (odd file names) and Git Bash
    # marks binary mode as "<hex> *file". Always print the bare lowercase hex digest.
    out=${out%%[[:space:]]*}
    out=${out#\\}
    out=${out#\*}
    out=${out,,}
    [[ $out =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s' "$out"
}
hp_have_sha256() { hp_have sha256sum || hp_have shasum || hp_have openssl; }

# Size of a file in bytes (GNU stat, BSD stat, else wc -c).
hp_file_size() {
    local s
    s=$(stat -c %s -- "$1" 2>/dev/null) || s=$(stat -f %z -- "$1" 2>/dev/null) || s=$(wc -c <"$1" 2>/dev/null)
    s=${s//[[:space:]]/}
    hp_is_int "$s" || s=0
    printf '%s' "$s"
}

# Permission bits of a file in octal (e.g. 600): GNU stat, BSD stat, else parsed from ls -ld.
hp_file_mode() {
    local m p i v d=0 out=''
    m=$(stat -c %a -- "$1" 2>/dev/null) && hp_is_int "$m" && { printf '%s' "$m"; return 0; }
    m=$(stat -f %Lp -- "$1" 2>/dev/null) && hp_is_int "$m" && { printf '%s' "$m"; return 0; }
    p=$(ls -ld -- "$1" 2>/dev/null) || return 1
    p=${p:1:9}
    ((${#p} == 9)) || return 1
    for ((i = 0; i < 9; i++)); do
        v=0
        case ${p:i:1} in r) v=4 ;; w) v=2 ;; x | s | t) v=1 ;; esac
        d=$((d + v))
        if ((i % 3 == 2)); then out+="$d"; d=0; fi
    done
    printf '%s' "$out"
}

# base64 on one line (GNU base64 wraps at 76 columns, BSD base64 does not).
hp_base64() { base64 | tr -d '\n\r'; }

# Print the contents of FILE... as ONE quoted JSON string: CR removed, ANSI escape sequences
# and other control characters (except tab and newline) stripped, invalid UTF-8 dropped,
# trailing newlines removed. Streams through sed/tr/awk, so it is fast for large outputs.
# hp_json_text FILE...   (missing / empty files are skipped)
hp_json_text() {
    local f esc=$'\033' tab=$'\t'
    local -a files=()
    for f in "$@"; do [[ -s $f ]] && files+=("$f"); done
    if ((${#files[@]} == 0)); then
        printf '""'
        return 0
    fi
    cat -- "${files[@]}" | LC_ALL=C tr -d '\r' |
        LC_ALL=C sed -e "s#${esc}\[[0-9;?]*[ -/]*[@-~]##g" -e "s#${esc}][^${esc}]*${esc}\\\\##g" |
        LC_ALL=C tr -d '\000-\010\013\014\016-\037\177' | _hp_utf8_clean |
        LC_ALL=C sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e "s/${tab}/\\\\t/g" |
        LC_ALL=C awk 'BEGIN { printf "\"" }
            { line[NR] = $0 }
            END { n = NR; while (n > 0 && line[n] == "") n--
                  for (i = 1; i <= n; i++) { if (i > 1) printf "\\n"; printf "%s", line[i] }
                  printf "\"" }'
}

# Drop invalid UTF-8 (JSON must be valid UTF-8) when iconv is available. glibc's iconv still
# lets through code points above U+10FFFF (F4 90.., and the old 5/6-byte forms F5..FD), which
# strict decoders such as Python's reject: sed removes those sequences (bytes, C locale).
_hp_utf8_clean() {
    if hp_have iconv; then
        iconv -c -f UTF-8 -t UTF-8 2>/dev/null |
            LC_ALL=C sed $'s/\xf4[\x90-\xbf][\x80-\xbf]*//g; s/[\xf5-\xff][\x80-\xbf]*//g'
    else
        cat
    fi
}

# Strict JSON validator (RFC 8259) for ONE line, as an awk program: the line is printed if it
# is exactly one complete JSON object, nothing before or after it. It tracks strings and
# escapes, so a host printing '{}},{"host":"x"...' or '{oops}' is rejected instead of being
# spliced into the per-host JSON. Lone UTF-16 surrogate escapes (\ud800-\udfff unpaired) and
# raw control characters in strings are rejected too (strict decoders choke on them).
# Nesting deeper than 200 levels is rejected. Exit status: 0 valid, 1 invalid.
# Usage: LC_ALL=C awk "$HP_JSON_VALIDATE_AWK" <<<"$line"
# shellcheck disable=SC2016  # awk program
HP_JSON_VALIDATE_AWK='
function bad() { fail = 1; return 0 }
function ws(   c) {
    while (p <= n) { c = substr(s, p, 1); if (c == " " || c == "\t") p++; else break }
}
function hex4(h,   i, v, d) {
    if (h !~ /^[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]$/) return -1
    v = 0
    for (i = 1; i <= 4; i++) { d = index("0123456789abcdef", tolower(substr(h, i, 1))) - 1; v = v * 16 + d }
    return v
}
function str(   c, cp, lo) {
    p++
    while (p <= n) {
        if (match(substr(s, p, 512), plain)) { p += RLENGTH; if (p > n) break; continue }
        c = substr(s, p, 1)
        if (c == "\"") { p++; return 1 }
        if (c == "\\") {
            c = substr(s, p + 1, 1)
            if (c == "u") {
                cp = hex4(substr(s, p + 2, 4))
                if (cp < 0) return bad()
                if (cp >= 55296 && cp <= 56319) {
                    if (substr(s, p + 6, 2) != "\\u") return bad()
                    lo = hex4(substr(s, p + 8, 4))
                    if (lo < 56320 || lo > 57343) return bad()
                    p += 12
                } else if (cp >= 56320 && cp <= 57343) {
                    return bad()
                } else p += 6
                continue
            }
            if (c == "" || index("\"\\/bfnrt", c) == 0) return bad()
            p += 2
            continue
        }
        return bad()
    }
    return bad()
}
function num() {
    if (match(substr(s, p, 512), /^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][-+]?[0-9]+)?/) && RLENGTH > 0) {
        p += RLENGTH
        return 1
    }
    return bad()
}
function lit(w) {
    if (substr(s, p, length(w)) != w) return bad()
    p += length(w)
    return 1
}
function val(d,   c) {
    if (d > 200) return bad()
    ws()
    c = substr(s, p, 1)
    if (c == "{") return obj(d)
    if (c == "[") return arr(d)
    if (c == "\"") return str()
    if (c == "t") return lit("true")
    if (c == "f") return lit("false")
    if (c == "n") return lit("null")
    if (c == "-" || (c >= "0" && c <= "9")) return num()
    return bad()
}
function obj(d,   c) {
    p++
    ws()
    if (substr(s, p, 1) == "}") { p++; return 1 }
    while (1) {
        ws()
        if (substr(s, p, 1) != "\"" || !str()) return bad()
        ws()
        if (substr(s, p, 1) != ":") return bad()
        p++
        if (!val(d + 1)) return bad()
        ws()
        c = substr(s, p, 1)
        p++
        if (c == "}") return 1
        if (c != ",") return bad()
    }
}
function arr(d,   c) {
    p++
    ws()
    if (substr(s, p, 1) == "]") { p++; return 1 }
    while (1) {
        if (!val(d + 1)) return bad()
        ws()
        c = substr(s, p, 1)
        p++
        if (c == "]") return 1
        if (c != ",") return bad()
    }
}
BEGIN {
    ctl = ""
    for (i = 1; i < 32; i++) ctl = ctl sprintf("%c", i)
    plain = "^[^\"\\\\" ctl "]+"
}
{
    s = $0
    n = length(s)
    p = 1
    fail = 0
    ws()
    if (substr(s, p, 1) != "{" || !obj(0) || fail) exit 1
    ws()
    if (p <= n) exit 1
    print s
    exit 0
}'

# Who is acting, for the audit log: HOSTPILOT_ACTOR (e.g. "mcp") and HOSTPILOT_ACTOR_CLIENT
# (e.g. "claude-code"). Only [A-Za-z0-9._:@/+-] are kept (others become _), max 64 chars,
# so a value can never break the space separated key=value audit line.
hp_audit_word() {
    local v=$1
    v=${v//[^A-Za-z0-9._:@\/+-]/_}
    printf '%s' "${v:0:64}"
}
hp_actor() { hp_audit_word "${HOSTPILOT_ACTOR:-}"; }
hp_actor_client() { [[ -n ${HOSTPILOT_ACTOR:-} ]] && hp_audit_word "${HOSTPILOT_ACTOR_CLIENT:-}"; return 0; }
