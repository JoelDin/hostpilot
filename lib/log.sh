# shellcheck shell=bash disable=SC2034  # globals are shared between the lib/*.sh files
# hostpilot - run logs and audit log.
#
#   $DATA_DIR/logs/YYYY-mm-dd/HHMMSS_<action>.log   full output of one invocation
#   $DATA_DIR/logs/audit.log                        one line per invocation:
#     <ISO time> user=U action=A targets=T result=R rc=N [ids=I,...] [actor=X [client=Y]] log=PATH
#   ids= lists the backups a backup-verify / backup-delete worked on (HP_LOG_IDS).
#   actor/client come from HOSTPILOT_ACTOR / HOSTPILOT_ACTOR_CLIENT (e.g. the MCP server sets
#   actor=mcp client=<assistant>); log= is always last (the path may contain spaces).
# Passwords are never written: nothing secret is ever passed to these functions.

HP_LOG_FILE=''
HP_LOG_ACTION=''
HP_LOG_TARGETS=''
HP_LOG_IDS=''      # optional: comma separated backup ids, for the audit line (ids=)

log_dir() { printf '%s/logs' "${CFG[DATA_DIR]}"; }

# log_begin ACTION TARGETS_CSV [ARGS...]
log_begin() {
    local action=$1 targets=$2 dir safe
    shift 2
    HP_LOG_ACTION=$action
    HP_LOG_TARGETS=$targets
    HP_LOG_FILE=''
    HP_LOG_IDS=''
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
        if [[ -n $(hp_actor) ]]; then
            printf 'Actor:   %s%s\n' "$(hp_actor)" "$( [[ -n $(hp_actor_client) ]] && printf ' (client %s)' "$(hp_actor_client)")"
        fi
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
    local who='' actor client ids
    ids=${HP_LOG_IDS//[^A-Za-z0-9._:,-]/_}
    [[ -n $ids ]] && who+=" ids=$ids"
    actor=$(hp_actor) client=$(hp_actor_client)
    [[ -n $actor ]] && who+=" actor=$actor"
    [[ -n $client ]] && who+=" client=$client"
    printf '%s user=%s action=%s targets=%s result=%s rc=%s%s log=%s\n' \
        "$(hp_iso_now)" "$(hp_user)" "${HP_LOG_ACTION// /_}" "${HP_LOG_TARGETS:--}" \
        "${result// /}" "$rc" "$who" "${HP_LOG_FILE:--}" >>"$audit" 2>/dev/null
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

# Parse audit lines (stdin) into the _AH_* arrays (one entry per line, same index).
_AH_TIME=() _AH_USER=() _AH_ACTOR=() _AH_CLIENT=() _AH_ACTION=() _AH_TARGETS=() _AH_RESULT=()
_AH_RC=() _AH_LOG=() _AH_IDS=()
_log_parse_audit() {
    local line k v rest
    local -A f
    local -a words
    _AH_TIME=() _AH_USER=() _AH_ACTOR=() _AH_CLIENT=() _AH_ACTION=() _AH_TARGETS=() _AH_RESULT=()
    _AH_RC=() _AH_LOG=() _AH_IDS=()
    while IFS= read -r line; do
        line=${line%$'\r'}
        [[ -n $line ]] || continue
        f=()
        # log= is the last field and may contain spaces
        rest=$line v=''
        if [[ $line == *" log="* ]]; then
            v=${line#* log=}
            rest=${line%% log=*}
        fi
        f[log]=$v
        read -r -a words <<<"$rest"
        for k in "${words[@]:1}"; do
            [[ $k == *=* ]] || continue
            f[${k%%=*}]=${k#*=}
        done
        _AH_TIME+=("${words[0]:-}")
        _AH_USER+=("${f[user]:-}")
        _AH_ACTOR+=("${f[actor]:-}")
        _AH_CLIENT+=("${f[client]:-}")
        _AH_ACTION+=("${f[action]:-}")
        _AH_TARGETS+=("${f[targets]:-}")
        _AH_RESULT+=("${f[result]:-}")
        _AH_RC+=("${f[rc]:-}")
        _AH_LOG+=("${f[log]:-}")
        _AH_IDS+=("${f[ids]:-}")
    done
}

# The last N audit records as a JSON array (oldest first):
#   [{"time":"2026-12-20T19:48:29+0100","user":"me","actor":"mcp","client":"claude-code",
#     "action":"update-check","targets":["web01","web02"],"result":"2ok/0failed/0unreachable",
#     "ok":2,"failed":0,"unreachable":0,"rc":0,"ids":[],"log":"/path/run.log"}]
# ids: the backup ids of a backup-verify / backup-delete record ([] otherwise).
# actor/client are "" when not set; ok/failed/unreachable are 0 unless the result is
# "Nok/Nfailed/Nunreachable" ("Ndeleted" counts as N ok); rc is null when not a number.
_log_history_json() {
    local i k first=1 t ok fa un rc log ids
    local -a tg ia
    printf '['
    for i in "${!_AH_TIME[@]}"; do
        ((first)) || printf ','
        first=0
        ok=0 fa=0 un=0
        if [[ ${_AH_RESULT[i]} =~ ^([0-9]+)ok/([0-9]+)failed/([0-9]+)unreachable$ ]]; then
            ok=${BASH_REMATCH[1]} fa=${BASH_REMATCH[2]} un=${BASH_REMATCH[3]}
        elif [[ ${_AH_RESULT[i]} =~ ^([0-9]+)deleted$ ]]; then
            ok=${BASH_REMATCH[1]}
        fi
        rc=${_AH_RC[i]}
        hp_is_int "$rc" || rc=null
        tg=()
        if [[ -n ${_AH_TARGETS[i]} && ${_AH_TARGETS[i]} != - ]]; then
            IFS=',' read -r -a tg <<<"${_AH_TARGETS[i]}"
        fi
        t=''
        for k in "${tg[@]}"; do t+="${t:+,}$(hp_json_str "$k")"; done
        ia=() ids=''
        [[ -n ${_AH_IDS[i]:-} ]] && IFS=',' read -r -a ia <<<"${_AH_IDS[i]}"
        for k in "${ia[@]}"; do [[ -n $k ]] && ids+="${ids:+,}$(hp_json_str "$k")"; done
        log=${_AH_LOG[i]}
        [[ $log == - ]] && log=''
        printf '{"time":%s,"user":%s,"actor":%s,"client":%s,"action":%s,"targets":[%s],"result":%s,"ok":%d,"failed":%d,"unreachable":%d,"rc":%s,"ids":[%s],"log":%s}' \
            "$(hp_json_str "${_AH_TIME[i]}")" "$(hp_json_str "${_AH_USER[i]}")" "$(hp_json_str "${_AH_ACTOR[i]}")" \
            "$(hp_json_str "${_AH_CLIENT[i]}")" "$(hp_json_str "${_AH_ACTION[i]}")" "$t" \
            "$(hp_json_str "${_AH_RESULT[i]}")" "$((10#$ok))" "$((10#$fa))" "$((10#$un))" "$rc" "$ids" "$(hp_json_str "$log")"
    done
    printf ']\n'
}

# Show the last N audit lines (newest last) as a table, unchanged with RAW=1, or as a JSON
# array with HP_JSON=1. The ACTOR column only appears when some line has an actor.
# log_history [N] [RAW 0|1]
log_history() {
    local n=${1:-20} raw=${2:-0} audit ts v i
    audit="$(log_dir)/audit.log"
    if [[ ! -s $audit ]]; then
        if [[ $HP_JSON -eq 1 ]]; then printf '[]\n'; return 0; fi
        msg "No history yet ($audit is empty)."
        return 0
    fi
    if ((raw)); then
        tail -n "$n" -- "$audit"
        return 0
    fi
    _log_parse_audit < <(tail -n "$n" -- "$audit")
    if [[ $HP_JSON -eq 1 ]]; then
        _log_history_json
        return 0
    fi
    local -a c_time=() c_user=() c_actor=() c_act=() c_tgt=() c_res=() c_rc=()
    local has_actor=0
    for i in "${!_AH_TIME[@]}"; do
        # 2026-12-20T19:48:29+0100 -> 2026-12-20 19:48:29
        ts=${_AH_TIME[i]}
        ts=${ts%[+-][0-9][0-9][0-9][0-9]}
        c_time+=("${ts/T/ }")
        c_user+=("${_AH_USER[i]:--}")
        v=${_AH_ACTOR[i]}
        [[ -n $v ]] && has_actor=1
        [[ -n $v && -n ${_AH_CLIENT[i]} ]] && v+=" (${_AH_CLIENT[i]})"
        c_actor+=("${v:--}")
        c_act+=("${_AH_ACTION[i]:--}")
        v=${_AH_TARGETS[i]:--}
        ((${#v} > 32)) && v="${v:0:29}..."
        c_tgt+=("$v")
        c_res+=("$(_log_result_text "${_AH_RESULT[i]:--}")")
        c_rc+=("${_AH_RC[i]:--}")
    done
    local wu=4 wx=5 wa=6 wt=7 wr=6
    for i in "${!c_time[@]}"; do
        ((${#c_user[i]} > wu)) && wu=${#c_user[i]}
        ((${#c_actor[i]} > wx)) && wx=${#c_actor[i]}
        ((${#c_act[i]} > wa)) && wa=${#c_act[i]}
        ((${#c_tgt[i]} > wt)) && wt=${#c_tgt[i]}
        ((${#c_res[i]} > wr)) && wr=${#c_res[i]}
    done
    if ((has_actor)); then
        printf '%-19s  %-*s  %-*s  %-*s  %-*s  %-*s  %s\n' TIME "$wu" USER "$wx" ACTOR "$wa" ACTION "$wt" TARGETS "$wr" RESULT RC
        for i in "${!c_time[@]}"; do
            printf '%-19s  %-*s  %-*s  %-*s  %-*s  %-*s  %s\n' "${c_time[i]}" "$wu" "${c_user[i]}" "$wx" "${c_actor[i]}" \
                "$wa" "${c_act[i]}" "$wt" "${c_tgt[i]}" "$wr" "${c_res[i]}" "${c_rc[i]}"
        done
    else
        printf '%-19s  %-*s  %-*s  %-*s  %-*s  %s\n' TIME "$wu" USER "$wa" ACTION "$wt" TARGETS "$wr" RESULT RC
        for i in "${!c_time[@]}"; do
            printf '%-19s  %-*s  %-*s  %-*s  %-*s  %s\n' "${c_time[i]}" "$wu" "${c_user[i]}" "$wa" "${c_act[i]}" \
                "$wt" "${c_tgt[i]}" "$wr" "${c_res[i]}" "${c_rc[i]}"
        done
    fi
    printf '\nAudit log: %s\n(hostpilot history --raw shows the full lines, with the path of each run log)\n' "$(hp_tilde "$audit")"
}
