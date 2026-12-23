# shellcheck shell=bash disable=SC2034  # globals are shared between the lib/*.sh files
# hostpilot - the operations. Shared by the CLI and the TUI.
#
# Every public action_* function takes its options as arguments followed by host names
# (already resolved, see resolve_targets), runs through engine_run and returns the exit code:
#   0 all ok, 1 some failure (or aborted), 2 usage error / confirmation refused, 3 none reachable.

ENGINE_REPORT_FN=''   # optional custom report function (called with COLOR 0|1)
ENGINE_JSON_FN=''     # optional custom JSON printer (default: runner_json)

# Per-action parameters (globals so background per-host jobs can read them).
ACT_MONITOR=''
ACT_JSON=0
ACT_LOG_LINES=100
ACT_LOG_ERRORS=0
ACT_SVC_ACTION=''
ACT_SVC_NAME=''
ACT_UPDATE_MODE=''
ACT_UPDATE_REBOOT=0
ACT_POWER=''
ACT_CMD=''          # command for Linux hosts (bash)
ACT_CMD_WIN=''      # command for Windows hosts (PowerShell)
ACT_SUDO=0

# engine_run ACTION_ID DESCRIPTION DESTRUCTIVE FN HOST...
engine_run() {
    local action=$1 desc=$2 destructive=$3 fn=$4 rc=0 crc
    shift 4
    if (($# == 0)); then
        err "no target hosts selected"
        return 2
    fi
    if [[ $destructive -eq 1 ]]; then
        msg "$desc on $(hp_plural $# host): $(hp_join ', ' "$@")"
        hp_confirm "Proceed?"
        crc=$?
        if ((crc != 0)); then
            msg "Aborted, nothing was done."
            ((crc == 2)) && return 2
            return 1
        fi
    fi
    log_begin "$action" "$(hp_join , "$@")" "${HP_CMDLINE:-}"
    [[ $QUIET -eq 1 || $HP_JSON -eq 1 || $destructive -eq 1 || -n ${HP_PROGRESS_FD:-} ]] ||
        info "$desc: $(hp_plural $# host)..."
    # JSON: stderr apart from stdout, so the remote JSON and the error line are clean
    local split_saved=$RUN_SPLIT_STDERR
    [[ $HP_JSON -eq 1 ]] && RUN_SPLIT_STDERR=1
    run_on_hosts "$fn" "$@"
    RUN_SPLIT_STDERR=$split_saved
    runner_exit_code
    rc=$?
    local report=${ENGINE_REPORT_FN:-runner_report}
    if [[ $HP_JSON -eq 1 ]]; then
        "${ENGINE_JSON_FN:-runner_json}"
    elif [[ $QUIET -eq 1 ]]; then
        # --quiet (cron): only the hosts that failed or were unreachable, and the summary
        runner_report "$HP_COLOR" 1
    else
        "$report" "$HP_COLOR"
    fi
    "$report" 0 | log_write
    log_end "${RUN_OK}ok/${RUN_FAILED}failed/${RUN_UNREACH}unreachable" "$rc"
    if [[ -n $HP_LOG_FILE && $HP_JSON -ne 1 && $QUIET -ne 1 ]]; then
        if [[ -n ${HP_PROGRESS_FD:-} ]]; then
            # TUI text box: the path on its own line so it is not cut off
            printf '\nFull log:\n  %s\n' "$(hp_tilde "$HP_LOG_FILE")"
        else
            printf '%sLog: %s%s\n' "$C_DIM" "$(hp_tilde "$HP_LOG_FILE")" "$C_RESET"
        fi
    fi
    ENGINE_REPORT_FN='' ENGINE_JSON_FN='' RUN_JSON_EXPECT=0 RUN_JSON_REBOOT=0
    rm -rf -- "$RUN_DIR"
    return "$rc"
}

# Read a flat value from a one-line JSON object: _json_get JSON KEY  (strings unquoted)
_json_get() {
    local json=$1 key=$2 v re
    re='"'$key'"[[:space:]]*:[[:space:]]*("([^"\\]|\\.)*"|[^],}]*)'
    if [[ $json =~ $re ]]; then
        v=${BASH_REMATCH[1]}
        v=$(hp_trim "$v")
        if [[ ${v:0:1} == '"' ]]; then
            v=${v:1:${#v}-2}
            v=${v//\\\"/\"}
            v=${v//\\\\/\\}
        fi
        printf '%s' "$v"
        return 0
    fi
    return 1
}

# ------------------------------------------------------------------ status

_ph_status() {
    local h=$1 t0 t1 ms
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '[dry-run] would test TCP %s:%s\n' "${HOST_ADDR[$h]}" "${HOST_PORT[$h]}"
        return 0
    fi
    t0=$(hp_now_ms)
    if tcp_check "$h"; then
        t1=$(hp_now_ms)
        ms=$((t1 - t0))
        if [[ $ACT_JSON -eq 1 ]]; then
            printf '{"reachable":true,"port":%d,"latency_ms":%d}\n' "${HOST_PORT[$h]}" "$ms"
        else
            printf 'reachable (ssh port %s, %d ms)\n' "${HOST_PORT[$h]}" "$ms"
        fi
        printf '%d\n' "$ms" >"$RUN_DIR/$h.latency"
        return 0
    fi
    runner_mark_unreachable "$h"
    hp_unreach_msg "$h" "$TCP_WHY"
    return 255
}

# Column widths for NAME and ADDRESS: longest value (at least the header), at most 40.
# Sets _W_NAME and _W_ADDR.
_name_addr_widths() {
    local h
    _W_NAME=4 _W_ADDR=7
    for h in "$@"; do
        ((${#h} > _W_NAME)) && _W_NAME=${#h}
        ((${#HOST_ADDR[$h]} > _W_ADDR)) && _W_ADDR=${#HOST_ADDR[$h]}
    done
    ((_W_NAME > 40)) && _W_NAME=40
    ((_W_ADDR > 40)) && _W_ADDR=40
    return 0
}

_report_status() {
    local color=$1 h state ms c r wn wa
    _name_addr_widths "${RUN_HOSTS[@]}"
    wn=$_W_NAME wa=$_W_ADDR
    printf '%-*s  %-*s  %-8s %-6s %-12s %s\n' "$wn" NAME "$wa" ADDRESS OS PORT STATE LATENCY
    for h in "${RUN_HOSTS[@]}"; do
        state=${RUN_STATE[$h]} c='' r=''
        ms=$(cat "$RUN_DIR/$h.latency" 2>/dev/null)
        [[ -n $ms ]] && ms="$ms ms"
        if ((color)); then
            r=$C_RESET
            case $state in OK) c=$C_GREEN ;; UNREACHABLE) c=$C_RED ;; *) c=$C_YELLOW ;; esac
        fi
        [[ $state == OK ]] && state=online
        [[ $state == UNREACHABLE ]] && state=offline
        printf '%-*s  %-*s  %-8s %-6s %s%-12s%s %s\n' "$wn" "$h" "$wa" "${HOST_ADDR[$h]}" "${HOST_OS[$h]}" \
            "${HOST_PORT[$h]}" "$c" "$state" "$r" "${ms:--}"
    done
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '\n%s (dry run, nothing was checked)\n' "$(hp_plural "$RUN_OK" host)"
    else
        printf '\n%d online, %d offline\n' "$RUN_OK" "$((RUN_UNREACH + RUN_FAILED))"
    fi
}

_ph_health() {
    local h=$1
    if [[ ${HOST_OS[$h]} == windows ]]; then
        remote_script "$h" health 0 -Json
    else
        remote_script "$h" health 0 --json
    fi
}

# Dashboard table from health JSON + details for hosts with problems.
_report_health() {
    local color=$1 h j state cpu mem disk up reboot fsvc c r wn wa
    _name_addr_widths "${RUN_HOSTS[@]}"
    wn=$_W_NAME wa=$_W_ADDR
    printf '%-*s  %-*s  %-8s %-12s %6s %6s %6s %-12s %-7s %s\n' \
        "$wn" NAME "$wa" ADDRESS OS STATE CPU% MEM% DISK% UPTIME REBOOT FAILED-SVC
    for h in "${RUN_HOSTS[@]}"; do
        state=${RUN_STATE[$h]} c='' r=''
        cpu=- mem=- disk=- up=- reboot=- fsvc=-
        if [[ $state == OK ]] && j=$(runner_host_json "$h"); then
            cpu=$(_json_get "$j" cpu_percent) || cpu=-
            mem=$(_json_get "$j" mem_percent) || mem=-
            disk=$(_json_get "$j" disk_percent) || disk=-
            up=$(_json_get "$j" uptime) || up=-
            reboot=$(_json_get "$j" reboot_required) || reboot=-
            fsvc=$(_json_get "$j" failed_services) || fsvc=-
            [[ $reboot == true ]] && reboot=YES
            [[ $reboot == false ]] && reboot=no
            [[ $cpu == null ]] && cpu=-
            [[ $mem == null ]] && mem=-
            [[ $disk == null ]] && disk=-
            [[ $fsvc == null ]] && fsvc=-
            local st
            st=$(_json_get "$j" status) || st=ok
            state=${st,,}
            [[ $state == ok ]] && state=online
        elif [[ $state == OK ]]; then
            state=no-data
        elif [[ $state == UNREACHABLE ]]; then
            state=offline
        elif [[ $state == DRY-RUN ]]; then
            state=dry-run
        else
            state=error
        fi
        if ((color)); then
            r=$C_RESET
            case $state in online) c=$C_GREEN ;; offline | error | critical) c=$C_RED ;; *) c=$C_YELLOW ;; esac
        fi
        printf '%-*s  %-*s  %-8s %s%-12s%s %6s %6s %6s %-12s %-7s %s\n' "$wn" "$h" "$wa" "${HOST_ADDR[$h]}" \
            "${HOST_OS[$h]}" "$c" "$state" "$r" "$cpu" "$mem" "$disk" "${up:0:12}" "$reboot" "$fsvc"
    done
    printf '\n'
    if ((RUN_FAILED + RUN_UNREACH > 0)); then
        printf 'Problems:\n\n'
        runner_report "$color" 1
    else
        if ((color)); then
            printf '%sSummary:%s %s\n' "$C_BOLD" "$C_RESET" "$(runner_summary 1)"
        else
            printf 'Summary: %s\n' "$(runner_summary)"
        fi
    fi
}

# action_status DEEP HOST...
action_status() {
    local deep=$1
    shift
    ACT_JSON=$HP_JSON
    if [[ $deep -eq 1 ]]; then
        RUN_SPLIT_STDERR=$HP_JSON RUN_JSON_EXPECT=1
        [[ $HP_JSON -eq 1 ]] || ENGINE_REPORT_FN=_report_health
        # health always runs in JSON mode so the dashboard table can be built
        engine_run status-deep "Health check" 0 _ph_health "$@"
        local rc=$?
        RUN_SPLIT_STDERR=0
        return "$rc"
    fi
    # the quick check is one table: no live per-host lines
    RUN_NO_PROBE=1 RUN_SPLIT_STDERR=$HP_JSON RUN_LIVE=0 RUN_JSON_EXPECT=$HP_JSON
    [[ $HP_JSON -eq 1 ]] || ENGINE_REPORT_FN=_report_status
    engine_run status "Reachability check" 0 _ph_status "$@"
    local rc=$?
    RUN_NO_PROBE=0 RUN_SPLIT_STDERR=0 RUN_LIVE=1
    return "$rc"
}

# ------------------------------------------------------------------ monitoring

_ph_monitor() {
    local h=$1 flag=()
    if [[ $ACT_JSON -eq 1 ]]; then
        if [[ ${HOST_OS[$h]} == windows ]]; then flag=(-Json); else flag=(--json); fi
    fi
    remote_script "$h" "$ACT_MONITOR" 0 "${flag[@]}"
}

# action_monitor cpu|memory|disk|sysinfo|health HOST...
action_monitor() {
    local type=$1 rc
    shift
    case $type in
        cpu | memory | disk | sysinfo | health) ;;
        *) err "unknown monitor type '$type' (cpu, memory, disk, sysinfo, health)"; return 2 ;;
    esac
    ACT_MONITOR=$type ACT_JSON=$HP_JSON RUN_SPLIT_STDERR=$HP_JSON RUN_JSON_EXPECT=$HP_JSON
    engine_run "monitor-$type" "Monitoring $type" 0 _ph_monitor "$@"
    rc=$?
    RUN_SPLIT_STDERR=0
    return "$rc"
}

# ------------------------------------------------------------------ logs

_ph_logs() {
    local h=$1
    if [[ ${HOST_OS[$h]} == windows ]]; then
        local a=(-Lines "$ACT_LOG_LINES")
        [[ $ACT_LOG_ERRORS -eq 1 ]] && a+=(-ErrorsOnly)
        [[ $ACT_JSON -eq 1 ]] && a+=(-Json)
        remote_script "$h" logs 0 "${a[@]}"
    else
        local a=(-n "$ACT_LOG_LINES")
        [[ $ACT_LOG_ERRORS -eq 1 ]] && a+=(--errors)
        [[ $ACT_JSON -eq 1 ]] && a+=(--json)
        remote_script "$h" logs 0 "${a[@]}"
    fi
}

# action_logs LINES ERRORS_ONLY HOST...
action_logs() {
    local lines=$1 errors=$2
    shift 2
    if ! hp_is_int "$lines" || ((lines < 1 || lines > 10000)); then
        err "lines must be a number between 1 and 10000"
        return 2
    fi
    ACT_LOG_LINES=$lines ACT_LOG_ERRORS=$errors ACT_JSON=$HP_JSON RUN_JSON_EXPECT=$HP_JSON
    engine_run logs "Collecting logs (last $lines$( ((errors)) && printf ', errors only'))" 0 _ph_logs "$@"
}

# ------------------------------------------------------------------ services

_ph_services() {
    local h=$1 root=0 json=0
    [[ $ACT_SVC_ACTION == start || $ACT_SVC_ACTION == stop || $ACT_SVC_ACTION == restart ]] && root=1
    # list and status have a JSON mode; start/stop/restart report as text
    [[ $ACT_JSON -eq 1 && $root -eq 0 ]] && json=1
    if [[ ${HOST_OS[$h]} == windows ]]; then
        local a=(-Action "$ACT_SVC_ACTION")
        [[ -n $ACT_SVC_NAME ]] && a+=(-Name "$ACT_SVC_NAME")
        ((json)) && a+=(-Json)
        remote_script "$h" services "$root" "${a[@]}"
    else
        local a=("$ACT_SVC_ACTION")
        [[ -n $ACT_SVC_NAME ]] && a+=("$ACT_SVC_NAME")
        ((json)) && a+=(--json)
        remote_script "$h" services "$root" "${a[@]}"
    fi
}

# action_services list|status|start|stop|restart [NAME] HOST...  (NAME required except for list)
action_services() {
    local sub=$1 name=''
    shift
    case $sub in
        list) ;;
        status | start | stop | restart)
            name=$1
            shift
            if [[ -z $name || ! $name =~ ^[A-Za-z0-9][A-Za-z0-9@._:+\ -]*$ ]]; then
                err "services $sub needs a valid service name"
                return 2
            fi ;;
        *) err "unknown services action '$sub' (list, status, start, stop, restart)"; return 2 ;;
    esac
    ACT_SVC_ACTION=$sub ACT_SVC_NAME=$name ACT_JSON=$HP_JSON
    local destructive=0
    [[ $sub == start || $sub == stop || $sub == restart ]] && destructive=1
    ((destructive)) || RUN_JSON_EXPECT=$HP_JSON
    local desc="Service $sub"
    [[ -n $name ]] && desc+=" \"$name\""
    engine_run "services-$sub" "$desc" "$destructive" _ph_services "$@"
}

# ------------------------------------------------------------------ updates

_ph_update() {
    local h=$1 rc root=0
    [[ $ACT_UPDATE_MODE == apply ]] && root=1
    local -a json=()
    if [[ $ACT_UPDATE_MODE == check && $ACT_JSON -eq 1 ]]; then
        if [[ ${HOST_OS[$h]} == windows ]]; then json=(-Json); else json=(--json); fi
    fi
    if [[ ${HOST_OS[$h]} == windows ]]; then
        remote_script "$h" update "$root" -Mode "$ACT_UPDATE_MODE" "${json[@]}"
    else
        remote_script "$h" update "$root" "$ACT_UPDATE_MODE" "${json[@]}"
    fi
    rc=$?
    [[ $ACT_UPDATE_MODE == apply ]] || return "$rc"
    # Did the update leave the host needing a reboot? update.sh / update.ps1 always end with
    # a "Reboot required:   yes (...)" or "... no" line (read back from this job's output).
    local req=unknown rebooted=false line
    if [[ $DRY_RUN -ne 1 && -n ${RUN_DIR:-} && -f $RUN_DIR/$h.out ]]; then
        while IFS= read -r line; do
            line=${line%$'\r'}
            [[ $line =~ ^Reboot\ required:[[:space:]]+(yes|no) ]] && req=${BASH_REMATCH[1]}
        done <"$RUN_DIR/$h.out"
    fi
    if ((rc == 0)); then
        if [[ $ACT_UPDATE_REBOOT -eq 1 ]]; then
            printf '\n--reboot given: rebooting %s now.\n' "$h"
            remote_script "$h" reboot 1
            rc=$?
            ((rc == 0)) && [[ $DRY_RUN -ne 1 ]] && rebooted=true
        elif [[ $ACT_UPDATE_REBOOT -eq 2 ]]; then
            if [[ $DRY_RUN -eq 1 ]]; then
                printf '[dry-run] then, only if the update reports "Reboot required: yes", reboot %s:\n' "$h"
                remote_script "$h" reboot 1
            elif [[ $req == yes ]]; then
                printf '\n--reboot-if-required: a reboot is required, rebooting %s now.\n' "$h"
                remote_script "$h" reboot 1
                rc=$?
                ((rc == 0)) && rebooted=true
            elif [[ $req == no ]]; then
                printf '\n--reboot-if-required: no reboot required, %s keeps running.\n' "$h"
            else
                printf '\nwarning: could not tell whether %s needs a reboot; it was NOT rebooted.\n' "$h"
            fi
        fi
    fi
    # for the JSON element (runner_json_host): "<yes|no|unknown> <true|false>"
    [[ -n ${RUN_DIR:-} ]] && printf '%s %s\n' "$req" "$rebooted" >"$RUN_DIR/$h.reboot"
    return "$rc"
}

# action_update check|apply REBOOT HOST...
#   REBOOT (apply only): 0 never reboot, 1 always reboot after a successful update (--reboot),
#   2 reboot only the hosts whose update reports that a reboot is required (--reboot-if-required)
action_update() {
    local mode=$1 reboot=$2
    shift 2
    case $mode in
        check)
            ACT_UPDATE_MODE=check ACT_UPDATE_REBOOT=0 ACT_JSON=$HP_JSON RUN_JSON_EXPECT=$HP_JSON
            engine_run update-check "Checking for updates" 0 _ph_update "$@" ;;
        apply)
            ACT_UPDATE_MODE=apply ACT_UPDATE_REBOOT=$reboot RUN_JSON_REBOOT=1
            local what=''
            ((reboot == 1)) && what=' and REBOOTING'
            ((reboot == 2)) && what=' and REBOOTING the hosts that require it'
            engine_run update-apply "Installing all pending updates$what" 1 _ph_update "$@" ;;
        *) err "update mode must be 'check' or 'apply'"; return 2 ;;
    esac
}

# ------------------------------------------------------------------ power

_ph_power() { remote_script "$1" "$ACT_POWER" 1; }

# action_power reboot|shutdown HOST...
action_power() {
    local what=$1
    shift
    case $what in
        reboot) ACT_POWER=reboot; engine_run reboot "REBOOT" 1 _ph_power "$@" ;;
        shutdown) ACT_POWER=shutdown; engine_run shutdown "SHUT DOWN (power off)" 1 _ph_power "$@" ;;
        *) err "power action must be reboot or shutdown"; return 2 ;;
    esac
}

# ------------------------------------------------------------------ custom command

_ph_run() {
    if [[ ${HOST_OS[$1]} == windows ]]; then
        remote_command "$1" 0 "$ACT_CMD_WIN"
    else
        remote_command "$1" "$ACT_SUDO" "$ACT_CMD"
    fi
}

# Text for the confirmation line: what runs, and as whom.
_run_desc() {
    local sudo=$1 h as=''
    shift
    if ((sudo)); then
        for h in "$@"; do
            [[ ${HOST_OS[$h]} == linux && ${HOST_USER[$h]} != root ]] && { as=' (Linux: as root through sudo -n)'; break; }
        done
    fi
    printf 'Running command%s: %s' "$as" "$ACT_CMD"
}

# action_run SUDO(0|1) COMMAND HOST...
# COMMAND is a script: bash on Linux (as the SSH user, or root through sudo -n with SUDO=1),
# PowerShell on Windows.
action_run() {
    local sudo=$1 command=$2
    shift 2
    if [[ -z ${command//[[:space:]]/} ]]; then
        err "empty command"
        return 2
    fi
    ACT_SUDO=$sudo ACT_CMD=$command ACT_CMD_WIN=$command
    engine_run run "$(_run_desc "$sudo" "$@")" 1 _ph_run "$@"
}

# action_run_argv SUDO N ARG1..ARGN HOST...
# Runs ONE program with N arguments, each passed literally (never re-split or interpreted by
# a shell): quoted for bash on Linux, '& 'prog' 'arg'...' on Windows.
action_run_argv() {
    local sudo=$1 n=$2 a win=''
    shift 2
    if ! hp_is_int "$n" || ((n < 1 || n > $#)); then
        err "action_run_argv: bad argument count"
        return 2
    fi
    local -a argv=("${@:1:n}")
    shift "$n"
    for a in "${argv[@]:1}"; do win+=" $(_ps_quote "$a")"; done
    ACT_SUDO=$sudo
    ACT_CMD=$(hp_shquote_args "${argv[@]}")
    ACT_CMD_WIN="& '$(_ps_sq "${argv[0]}")'$win"
    engine_run run "$(_run_desc "$sudo" "$@")" 1 _ph_run "$@"
}
