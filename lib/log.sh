# shellcheck shell=bash disable=SC2034  # globals are shared between the lib/*.sh files
# hostpilot - run logs and audit log.
#
#   $DATA_DIR/logs/YYYY-mm-dd/HHMMSS_<action>.log   full output of one invocation
#   $DATA_DIR/logs/audit.log                        one line per invocation
# Passwords are never written: nothing secret is ever passed to these functions.

HP_LOG_FILE=''
HP_LOG_ACTION=''
HP_LOG_TARGETS=''

log_dir() { printf '%s/logs' "${CFG[DATA_DIR]}"; }

# log_begin ACTION TARGETS_CSV [ARGS...]
log_begin() {
    local action=$1 targets=$2 dir safe
    shift 2
    HP_LOG_ACTION=$action
    HP_LOG_TARGETS=$targets
    HP_LOG_FILE=''
    [[ $DRY_RUN -eq 1 ]] && return 0
    dir="$(log_dir)/$(hp_date)"
    if ! mkdir -p "$dir" 2>/dev/null; then
        warn "cannot create log directory $dir; continuing without a run log"
        return 0
    fi
    chmod 700 "$(log_dir)" 2>/dev/null
    safe=${action//[^A-Za-z0-9._-]/_}
    HP_LOG_FILE="$dir/$(hp_time)_$safe.log"
    # two runs of the same action in the same second: add a suffix
    local i=1 base=${HP_LOG_FILE%.log}
    while [[ -e $HP_LOG_FILE ]]; do HP_LOG_FILE="${base}_$i.log"; i=$((i + 1)); done
    {
        printf 'hostpilot %s run log\n' "$HP_VERSION"
        printf 'Date:    %s\n' "$(hp_iso_now)"
        printf 'User:    %s@%s\n' "$(hp_user)" "$(hostname 2>/dev/null || echo localhost)"
        printf 'Action:  %s\n' "$action"
        printf 'Targets: %s\n' "$targets"
        (($#)) && printf 'Args:    %s\n' "$*"
        printf '%s\n\n' '------------------------------------------------------------'
    } >"$HP_LOG_FILE" 2>/dev/null || HP_LOG_FILE=''
    [[ -n $HP_LOG_FILE ]] && chmod 600 "$HP_LOG_FILE" 2>/dev/null
    return 0
}

# Append stdin to the current run log.
log_write() {
    if [[ -n $HP_LOG_FILE ]]; then
        cat >>"$HP_LOG_FILE"
    else
        cat >/dev/null
    fi
}

# log_end RESULT_TEXT EXIT_CODE  -> appends footer + one audit line
log_end() {
    local result=$1 rc=$2 audit
    [[ $DRY_RUN -eq 1 ]] && return 0
    if [[ -n $HP_LOG_FILE ]]; then
        printf '\nFinished: %s  exit=%s\n' "$(hp_iso_now)" "$rc" >>"$HP_LOG_FILE"
    fi
    audit="$(log_dir)/audit.log"
    mkdir -p "$(log_dir)" 2>/dev/null || return 0
    printf '%s user=%s action=%s targets=%s result=%s rc=%s log=%s\n' \
        "$(hp_iso_now)" "$(hp_user)" "${HP_LOG_ACTION// /_}" "${HP_LOG_TARGETS:--}" \
        "${result// /}" "$rc" "${HP_LOG_FILE:--}" >>"$audit" 2>/dev/null
    chmod 600 "$audit" 2>/dev/null
    return 0
}

# "3ok/1failed/0unreachable" -> "3 ok, 1 failed" (zero counts left out)
_log_result_text() {
    local r=$1 out=''
    if [[ $r =~ ^([0-9]+)ok/([0-9]+)failed/([0-9]+)unreachable$ ]]; then
        ((BASH_REMATCH[1])) && out+="${BASH_REMATCH[1]} ok"
        ((BASH_REMATCH[2])) && out+="${out:+, }${BASH_REMATCH[2]} failed"
        ((BASH_REMATCH[3])) && out+="${out:+, }${BASH_REMATCH[3]} unreachable"
        printf '%s' "${out:--}"
    elif [[ $r =~ ^([0-9]+)deleted$ ]]; then
        printf '%s deleted' "${BASH_REMATCH[1]}"
    else
        printf '%s' "$r"
    fi
}

# Show the last N audit lines (newest last) as a table, or unchanged with RAW=1.
# log_history [N] [RAW 0|1]
log_history() {
    local n=${1:-20} raw=${2:-0} audit line ts k v i
    audit="$(log_dir)/audit.log"
    if [[ ! -s $audit ]]; then
        msg "No history yet ($audit is empty)."
        return 0
    fi
    if ((raw)); then
        tail -n "$n" -- "$audit"
        return 0
    fi
    local -a c_time=() c_user=() c_act=() c_tgt=() c_res=() c_rc=()
    local -A f
    local -a words
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        f=()
        ts=${line%% *}
        read -r -a words <<<"$line"
        for k in "${words[@]}"; do
            [[ $k == *=* ]] || continue
            v=${k#*=}
            f[${k%%=*}]=$v
        done
        # 2026-12-20T19:48:29+0100 -> 2026-12-20 19:48:29
        ts=${ts%[+-][0-9][0-9][0-9][0-9]}
        c_time+=("${ts/T/ }")
        c_user+=("${f[user]:--}")
        c_act+=("${f[action]:--}")
        v=${f[targets]:--}
        ((${#v} > 32)) && v="${v:0:29}..."
        c_tgt+=("$v")
        c_res+=("$(_log_result_text "${f[result]:--}")")
        c_rc+=("${f[rc]:--}")
    done < <(tail -n "$n" -- "$audit")
    local wu=4 wa=6 wt=7 wr=6
    for i in "${!c_time[@]}"; do
        ((${#c_user[i]} > wu)) && wu=${#c_user[i]}
        ((${#c_act[i]} > wa)) && wa=${#c_act[i]}
        ((${#c_tgt[i]} > wt)) && wt=${#c_tgt[i]}
        ((${#c_res[i]} > wr)) && wr=${#c_res[i]}
    done
    printf '%-19s  %-*s  %-*s  %-*s  %-*s  %s\n' TIME "$wu" USER "$wa" ACTION "$wt" TARGETS "$wr" RESULT RC
    for i in "${!c_time[@]}"; do
        printf '%-19s  %-*s  %-*s  %-*s  %-*s  %s\n' "${c_time[i]}" "$wu" "${c_user[i]}" "$wa" "${c_act[i]}" \
            "$wt" "${c_tgt[i]}" "$wr" "${c_res[i]}" "${c_rc[i]}"
    done
    printf '\nAudit log: %s\n(hostpilot history --raw shows the full lines, with the path of each run log)\n' "$(hp_tilde "$audit")"
}
