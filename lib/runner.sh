# shellcheck shell=bash disable=SC2034  # globals are shared between the lib/*.sh files
# hostpilot - parallel runner: fan an action out over hosts, collect results, report.
#
# run_on_hosts FN HOST...
#   * probes all hosts (TCP to the SSH port, in parallel) unless RUN_NO_PROBE=1 or DRY_RUN=1,
#   * runs "FN HOST" for every reachable host as a background job, at most PARALLEL at a time,
#     stdout -> $RUN_DIR/HOST.out, stderr -> same file (or HOST.err when RUN_SPLIT_STDERR=1),
#     exit code -> $RUN_DIR/HOST.rc
#   * a per-host function can call runner_mark_unreachable HOST to be counted as unreachable.
# Then runner_report prints per-host sections + summary and runner_exit_code gives
# 0 all ok / 1 something failed / 3 nothing reachable.

RUN_DIR=''
RUN_HOSTS=()
RUN_NO_PROBE=${RUN_NO_PROBE:-0}
RUN_SPLIT_STDERR=${RUN_SPLIT_STDERR:-0}
RUN_LIVE=${RUN_LIVE:-1}      # 0: no live per-host lines (e.g. the quick status table)
RUN_JSON_EXPECT=${RUN_JSON_EXPECT:-0}  # 1: the per-host function must print a JSON object
                                       #    (a host without one is reported as failed)
RUN_JSON_REBOOT=${RUN_JSON_REBOOT:-0}  # 1: add "reboot_required" / "rebooted" (update apply)
RUN_OK=0 RUN_FAILED=0 RUN_UNREACH=0
declare -A RUN_STATE=() RUN_RC=() _RUN_SHOWN=()
_RUN_DONE=0

runner_mark_unreachable() { : >"$RUN_DIR/$1.unreachable"; }

_runner_progress() {
    local done_n=$1 total=$2
    [[ -n ${HP_PROGRESS_FD:-} ]] || return 0
    local pct=100
    ((total > 0)) && pct=$((done_n * 100 / total))
    printf 'XXX\n%d\nFinished %d of %d host(s)...\nXXX\n' "$pct" "$done_n" "$total" 1>&"$HP_PROGRESS_FD"
    return 0
}

# Live progress: one line per finished host on stderr.
#
# FORMAT (stable: the MCP server parses it, keep it in sync with mcp/.../cli_runner.py):
#   "  [I/N] HOST STATUS (S.Ds)"      two leading spaces, then e.g.
#   "  [2/5] web01 OK (3.2s)"
#   "  [3/5] db01 FAILED (exit 1) (0.4s)"
#   "  [4/5] win01 FAILED (ssh error 255) (5.0s)"
#   "  [5/5] old01 UNREACHABLE (1.0s)"
#   "  [1/1] web01 DRY-RUN (0.0s)"
# I = hosts finished so far, N = hosts in the run, HOST = inventory name (no spaces),
# STATUS = OK | DRY-RUN | UNREACHABLE | FAILED (exit RC) | FAILED (ssh error 255),
# duration in seconds with one decimal. A regex that matches every line:
#   ^  \[(\d+)/(\d+)\] (\S+) (.+) \((\d+)\.(\d)s\)$
# Colors only when stdout is a terminal (never under NO_COLOR or when piped).
#
# When: stderr is a terminal and the run has more than one host (HOSTPILOT_PROGRESS=auto),
# always with HOSTPILOT_PROGRESS=1 (also without a terminal, for one host, and for the quick
# 'status' table), never with HOSTPILOT_PROGRESS=0, never in the TUI (it has its own gauge)
# and never with --quiet.
_runner_live_on() {
    [[ $QUIET -ne 1 && -z ${HP_PROGRESS_FD:-} ]] || return 1
    case ${HOSTPILOT_PROGRESS:-auto} in
        1) return 0 ;;
        0) return 1 ;;
        *) [[ $RUN_LIVE -eq 1 && -t 2 ]] && ((${#RUN_HOSTS[@]} > 1)) ;;
    esac
}

# Print a line for every host that finished since the last call.
_runner_live() {
    local total=${#RUN_HOSTS[@]} h rc label ms c='' r='' t
    _runner_live_on || return 0
    for h in "${RUN_HOSTS[@]}"; do
        [[ -n ${_RUN_SHOWN[$h]+x} || ! -e $RUN_DIR/$h.rc ]] && continue
        _RUN_SHOWN[$h]=1
        _RUN_DONE=$((_RUN_DONE + 1))
        rc=$(cat "$RUN_DIR/$h.rc" 2>/dev/null)
        hp_is_int "$rc" || rc=1
        if [[ -e $RUN_DIR/$h.unreachable ]]; then
            label=UNREACHABLE c=$C_YELLOW
        elif ((rc == 0)); then
            if [[ $DRY_RUN -eq 1 ]]; then label=DRY-RUN c=$C_BLUE; else label=OK c=$C_GREEN; fi
        else
            label="FAILED (exit $rc)" c=$C_RED
            ((rc == 255)) && label="FAILED (ssh error 255)"
        fi
        [[ -n $c ]] && r=$C_RESET
        ms=$(cat "$RUN_DIR/$h.ms" 2>/dev/null)
        hp_is_int "$ms" || ms=0
        t=$(printf ' (%d.%ds)' $((ms / 1000)) $(((ms % 1000) / 100)))
        printf '  [%d/%d] %s %s%s%s%s\n' "$_RUN_DONE" "$total" "$h" "$c" "$label" "$r" "$t" >&2
    done
    return 0
}

# Run "FN HOST" in the background with output, exit code and duration in RUN_DIR.
_runner_start() {
    local fn=$1 h=$2
    {
        local t0 rc
        t0=$(hp_now_ms)
        if [[ $RUN_SPLIT_STDERR -eq 1 ]]; then
            "$fn" "$h" </dev/null >"$RUN_DIR/$h.out" 2>"$RUN_DIR/$h.err"
        else
            "$fn" "$h" </dev/null >"$RUN_DIR/$h.out" 2>&1
        fi
        rc=$?
        printf '%d\n' $(($(hp_now_ms) - t0)) >"$RUN_DIR/$h.ms"
        printf '%d\n' "$rc" >"$RUN_DIR/$h.rc"
    } &
}

# Ctrl-C / kill while hosts run: stop the jobs, close the run log with an audit line
# (result=interrupted), then exit (the EXIT trap removes temp files).
# A per-host job can register a local file to delete if the run is interrupted
# (e.g. a partial backup archive): runner_cleanup_on_interrupt PATH
runner_cleanup_on_interrupt() {
    [[ -n $RUN_DIR && -d $RUN_DIR ]] && printf '%s\n' "$1" >>"$RUN_DIR/interrupt-cleanup"
    return 0
}

_runner_interrupted() {
    local code=$1 p f i
    # stop the jobs and their children (ssh, scp)
    for p in $(jobs -p); do
        pkill -TERM -P "$p" 2>/dev/null
        kill "$p" 2>/dev/null
    done
    for ((i = 0; i < 20; i++)); do
        [[ -z $(jobs -pr) ]] && break
        sleep 0.1
    done
    if [[ -f $RUN_DIR/interrupt-cleanup ]]; then
        while IFS= read -r f; do
            [[ -n $f ]] && rm -f -- "$f"
        done <"$RUN_DIR/interrupt-cleanup"
    fi
    printf '\n' >&2
    err "interrupted; the run was stopped (exit $code). Commands already started on the hosts may still be running there."
    if declare -F log_end >/dev/null && [[ -n ${HP_LOG_ACTION:-} ]]; then
        log_end interrupted "$code"
    fi
    exit "$code"
}

_runner_count_done() {
    local n=0 h
    for h in "${RUN_HOSTS[@]}"; do
        [[ -e $RUN_DIR/$h.rc ]] && n=$((n + 1))
    done
    printf '%d' "$n"
}

run_on_hosts() {
    local fn=$1
    shift
    local h running=0 total=$# limit=${CFG[PARALLEL]:-8}
    local -a todo=()
    RUN_HOSTS=("$@")
    RUN_STATE=() RUN_RC=() _RUN_SHOWN=()
    RUN_OK=0 RUN_FAILED=0 RUN_UNREACH=0 _RUN_DONE=0
    hp_mktemp_dir RUN_DIR || { err "cannot create a temporary directory"; return 1; }

    # Ctrl-C / TERM: stop the jobs we started, log the interruption, exit.
    trap '_runner_interrupted 130' INT
    trap '_runner_interrupted 143' TERM

    _runner_progress 0 "$total"
    if [[ $RUN_NO_PROBE -eq 1 || $DRY_RUN -eq 1 ]]; then
        todo=("$@")
    else
        local t0 probe_ms
        t0=$(hp_now_ms)
        probe_hosts "$@"
        probe_ms=$(($(hp_now_ms) - t0))
        for h in "$@"; do
            if [[ ${REACH[$h]} == 1 ]]; then
                todo+=("$h")
            else
                hp_unreach_msg "$h" "${REACH_WHY[$h]:-}" >"$RUN_DIR/$h.out"
                : >"$RUN_DIR/$h.unreachable"
                printf '%d\n' "$probe_ms" >"$RUN_DIR/$h.ms"
                printf '255\n' >"$RUN_DIR/$h.rc"
            fi
        done
        _runner_progress "$(_runner_count_done)" "$total"
        _runner_live
    fi

    for h in "${todo[@]}"; do
        _runner_start "$fn" "$h"
        running=$((running + 1))
        if ((running >= limit)); then
            wait -n
            running=$((running - 1))
            _runner_progress "$(_runner_count_done)" "$total"
            _runner_live
        fi
    done
    while ((running > 0)); do
        wait -n
        running=$((running - 1))
        _runner_progress "$(_runner_count_done)" "$total"
        _runner_live
    done
    wait
    _runner_live
    trap 'exit 130' INT
    trap 'exit 143' TERM
    _runner_progress "$total" "$total"
    _runner_collect
    return 0
}

# Hints for an ssh failure (exit 255), appended to the host's output.
_runner_ssh_hint() {
    local h=$1 text='' f
    for f in "$RUN_DIR/$h.err" "$RUN_DIR/$h.out"; do
        [[ -s $f ]] && text+=$(tr -d '\r' <"$f")
    done
    if [[ $text == *"Permission denied"* ]]; then
        if [[ ${HOST_OS[$h]} == windows ]]; then
            printf 'hint: login refused. If this host uses a password, set it in the menu (Help & settings > Set Windows password for this session) or in HOSTPILOT_WINDOWS_PASSWORD; for keys see %s\n' "$(hp_doc_path windows-setup.md)"
        else
            printf 'hint: login refused for user %s. Install your SSH key on the host (section 4 of %s)\n' "${HOST_USER[$h]}" "$(hp_doc_path linux-setup.md)"
        fi
    elif [[ $text == *"Host key verification failed"* || $text == *"REMOTE HOST IDENTIFICATION HAS CHANGED"* ]]; then
        printf 'hint: the host key changed or is unknown (STRICT_HOST_KEYS=%s). Check it, then: ssh-keygen -R %s\n' "${CFG[STRICT_HOST_KEYS]}" "${HOST_ADDR[$h]}"
    else
        [[ -z ${text//[[:space:]]/} ]] &&
            printf 'SSH connection failed: no SSH server on that port, or it closed the connection.\n'
        printf 'hint: debug with: ssh -v -p %s %s@%s\n' "${HOST_PORT[$h]}" "${HOST_USER[$h]}" "${HOST_ADDR[$h]}"
    fi
}

_runner_collect() {
    local h rc
    RUN_OK=0 RUN_FAILED=0 RUN_UNREACH=0
    for h in "${RUN_HOSTS[@]}"; do
        rc=$(cat "$RUN_DIR/$h.rc" 2>/dev/null)
        hp_is_int "$rc" || rc=1
        RUN_RC[$h]=$rc
        if ((rc == 255)) && [[ ! -e $RUN_DIR/$h.unreachable && $DRY_RUN -ne 1 ]]; then
            _runner_ssh_hint "$h" >>"$RUN_DIR/$h.out"
        fi
        if [[ -e $RUN_DIR/$h.unreachable ]]; then
            RUN_STATE[$h]=UNREACHABLE
            RUN_UNREACH=$((RUN_UNREACH + 1))
        elif ((rc == 0)); then
            if [[ $DRY_RUN -eq 1 ]]; then RUN_STATE[$h]=DRY-RUN; else RUN_STATE[$h]=OK; fi
            RUN_OK=$((RUN_OK + 1))
        else
            RUN_STATE[$h]=FAILED
            RUN_FAILED=$((RUN_FAILED + 1))
        fi
    done
}

# runner_summary [COLOR 0|1]: "3 ok, 1 failed, 0 unreachable" (counts colored only when > 0)
runner_summary() {
    local color=${1:-0} okc='' fc='' uc='' r=''
    if ((color)); then
        r=$C_RESET
        ((RUN_OK)) && okc=$C_GREEN
        ((RUN_FAILED)) && fc=$C_RED
        ((RUN_UNREACH)) && uc=$C_YELLOW
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '%s%d would run%s (dry run, nothing was executed)' "$okc" "$RUN_OK" "${okc:+$r}"
        ((RUN_FAILED)) && printf ', %s%d failed%s' "$fc" "$RUN_FAILED" "${fc:+$r}"
        return 0
    fi
    printf '%s%d ok%s, %s%d failed%s, %s%d unreachable%s' "$okc" "$RUN_OK" "${okc:+$r}" \
        "$fc" "$RUN_FAILED" "${fc:+$r}" "$uc" "$RUN_UNREACH" "${uc:+$r}"
}

runner_exit_code() {
    local total=${#RUN_HOSTS[@]}
    if ((total > 0 && RUN_UNREACH == total)); then
        return 3
    elif ((RUN_FAILED > 0 || RUN_UNREACH > 0)); then
        return 1
    fi
    return 0
}

# One-line header for a host section.
runner_header() {
    local h=$1 state=$2 color=${3:-0} rc=${RUN_RC[$1]:-} line='--' label c='' r=''
    hp_utf8 && line='──'
    case $state in
        OK) label=OK; ((color)) && c=$C_GREEN ;;
        DRY-RUN) label=DRY-RUN; ((color)) && c=$C_BLUE ;;
        FAILED)
            label="FAILED (exit $rc)"
            ((rc == 255)) && label="FAILED (ssh error 255)"
            ((rc == 3)) && label="UNSUPPORTED (exit 3)"
            ((color)) && c=$C_RED ;;
        UNREACHABLE) label=UNREACHABLE; ((color)) && c=$C_YELLOW ;;
        *) label=$state ;;
    esac
    ((color)) && r=$C_RESET
    printf '%s%s %s (%s, %s) %s %s %s%s\n' "$c" "$line" "$h" "${HOST_ADDR[$h]}" "${HOST_OS[$h]}" "$line" "$label" "$line" "$r"
}

# runner_report [COLOR 0|1] [ONLY_PROBLEMS 0|1]
runner_report() {
    local color=${1:-$HP_COLOR} only_bad=${2:-0} h out
    for h in "${RUN_HOSTS[@]}"; do
        if ((only_bad)) && [[ ${RUN_STATE[$h]} == OK || ${RUN_STATE[$h]} == DRY-RUN ]]; then
            continue
        fi
        runner_header "$h" "${RUN_STATE[$h]}" "$color"
        for out in "$RUN_DIR/$h.out" "$RUN_DIR/$h.err"; do
            [[ -s $out ]] || continue
            # strip CR (Windows) and make sure the section ends with a newline
            tr -d '\r' <"$out"
            [[ $(tail -c1 "$out" | od -An -tx1 | tr -d ' ') != 0a ]] && printf '\n'
        done
        printf '\n'
    done
    if ((color)); then
        printf '%sSummary:%s %s\n' "$C_BOLD" "$C_RESET" "$(runner_summary 1)"
    else
        printf 'Summary: %s\n' "$(runner_summary)"
    fi
}

# Extract the JSON object a remote script printed: the LAST line that starts with '{' and
# ends with '}' (invalid UTF-8 dropped), and only if that line is exactly one valid JSON
# object (HP_JSON_VALIDATE_AWK). Host output is untrusted: a line such as
# '{}},{"host":"other",...}' must never be spliced into the JSON array, and '{oops}' must not
# break it. Done by awk: the line can be megabytes long.
# Exit status: 0 printed, 1 no JSON line, 2 the last JSON-looking line is not valid JSON.
runner_host_json() {
    local h=$1 found
    [[ -s $RUN_DIR/$h.out ]] || return 1
    found=$(LC_ALL=C tr -d '\r' <"$RUN_DIR/$h.out" | _hp_utf8_clean | LC_ALL=C awk '
        { sub(/^[ \t]+/, ""); sub(/[ \t]+$/, "") }
        /^\{.*\}$/ { l = $0 }
        END { if (l != "") print l }')
    [[ -n $found ]] || return 1
    LC_ALL=C awk "$HP_JSON_VALIDATE_AWK" <<<"$found" || return 2
}

# The most useful error line of a host's output, for JSON: the first non-empty line of
# stderr (else stdout), skipping PowerShell position noise ("At line:1 char:1", "+ ...").
_runner_error_line() {
    local h=$1 f line
    for f in "$RUN_DIR/$h.err" "$RUN_DIR/$h.out"; do
        [[ -s $f ]] || continue
        while IFS= read -r line; do
            line=$(hp_trim "${line%$'\r'}")
            [[ -z $line || $line == "At line:"* || $line == "At "*":"*" char:"* || $line == "+ "* || $line == "+" ]] && continue
            [[ $line == "[dry-run]"* || $line == "{"*"}" ]] && continue
            # host text: drop invalid UTF-8 (a cut at 2000 may also split a character)
            printf '%s' "${line:0:2000}" | _hp_utf8_clean
            return 0
        done <"$f"
    done
}

# JSON CONTRACT (hostpilot >= 1.2; the MCP server depends on it). One array, one element
# per host, in inventory order:
#   {"host":"web01","address":"10.0.0.1","os":"linux",
#    "ok":true,                      true for status ok / would_run
#    "status":"ok|failed|unreachable|would_run",
#    "rc":0,                         exit code of the per-host job (255: ssh error or unreachable)
#    "duration_ms":812,              time spent on the host (unreachable: the probe time)
#    "data":{...}|null,              JSON printed by the remote script, when it has a JSON mode;
#                                    only a complete, valid JSON object (else null + output)
#    "output":"...",                 stdout + stderr as text (control chars stripped); "" when data
#    "error":"..."}                  most useful error line, "" when ok
# Kept from 1.1 for compatibility: "dry_run":true (would_run) and "exit_code" (failed).
# update apply adds two top-level fields: "reboot_required": true|false|null (null = unknown:
# unreachable, dry run, or no "Reboot required:" line) and "rebooted": true|false.
# A host whose job succeeded but printed no (valid) JSON although RUN_JSON_EXPECT=1 is
# "failed". Every string is escaped by hp_json_str / hp_json_text and data is validated, so
# whatever a host prints, the array has exactly one element per host, in order.
runner_json() {
    local h first=1
    printf '['
    for h in "${RUN_HOSTS[@]}"; do
        ((first)) || printf ','
        first=0
        runner_json_host "$h"
    done
    printf ']\n'
}

# One element of the array above (no newline).
runner_json_host() {
    local h=$1 state=${RUN_STATE[$1]} rc=${RUN_RC[$1]:-0} ms data='null' status ok error='' extra=''
    local out_files=("$RUN_DIR/$h.out" "$RUN_DIR/$h.err") output
    ms=$(cat "$RUN_DIR/$h.ms" 2>/dev/null)
    hp_is_int "$ms" || ms=0
    hp_is_int "$rc" || rc=1
    case $state in
        UNREACHABLE)
            status=unreachable ok=false
            error=$(_runner_error_line "$h")
            [[ -n $error ]] || error=unreachable ;;
        DRY-RUN)
            status=would_run ok=true extra=',"dry_run":true' ;;
        OK)
            status=ok ok=true
            local jrc=1
            if [[ $DRY_RUN -ne 1 ]]; then
                data=$(runner_host_json "$h")
                jrc=$?
            fi
            if ((jrc == 0)); then
                out_files=()
            else
                # not valid JSON: data stays null, the raw text is kept (escaped) in output
                data=null
                if [[ $RUN_JSON_EXPECT -eq 1 ]]; then
                    status=failed ok=false
                    if ((jrc == 2)); then
                        error="remote script returned invalid JSON"
                    else
                        error="remote script returned no JSON: $(_runner_error_line "$h")"
                        error=${error%: }
                    fi
                fi
            fi ;;
        *)
            status=failed ok=false extra=",\"exit_code\":$rc"
            error=$(_runner_error_line "$h")
            if [[ -z $error ]]; then
                if ((rc == 255)); then error="ssh error (exit 255)"; else error="failed with exit code $rc"; fi
            fi ;;
    esac
    if ((${#out_files[@]})); then output=$(hp_json_text "${out_files[@]}"); else output='""'; fi
    if [[ $RUN_JSON_REBOOT -eq 1 ]]; then
        local req=unknown rebooted=false
        [[ -f $RUN_DIR/$h.reboot ]] && read -r req rebooted <"$RUN_DIR/$h.reboot"
        case $req in yes) req=true ;; no) req=false ;; *) req=null ;; esac
        [[ $rebooted == true ]] || rebooted=false
        extra+=",\"reboot_required\":$req,\"rebooted\":$rebooted"
    fi
    printf '{"host":%s,"address":%s,"os":%s,"ok":%s,"status":"%s","rc":%d,"duration_ms":%d,"data":%s,"output":%s,"error":%s%s}' \
        "$(hp_json_str "$h")" "$(hp_json_str "${HOST_ADDR[$h]}")" "$(hp_json_str "${HOST_OS[$h]}")" \
        "$ok" "$status" "$rc" "$ms" "$data" "$output" "$(hp_json_str "$error")" "$extra"
}
