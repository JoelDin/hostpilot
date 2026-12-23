# shellcheck shell=bash disable=SC2034  # globals are shared between the lib/*.sh files
# hostpilot - configuration (hostpilot.conf), inventory (hosts.conf) and target selection.
#
# hostpilot.conf is PARSED, never sourced: only whitelisted KEY=VALUE pairs are read.
# Every key can be overridden by an environment variable HOSTPILOT_<KEY>.

declare -A CFG=()
HP_CFG_KEYS=(
    DEFAULT_LINUX_USER DEFAULT_WINDOWS_USER DEFAULT_PORT SSH_CONNECT_TIMEOUT SSH_KEY
    SSH_KNOWN_HOSTS STRICT_HOST_KEYS PARALLEL DATA_DIR LINUX_BACKUP_PATHS WINDOWS_BACKUP_PATHS
    BACKUP_RETENTION LVM_SNAPSHOT LVM_SNAPSHOT_SIZE LOG_LINES
)

HP_CONFIG_DIR=''   # resolved config directory
HP_CONF_FILE=''    # <dir>/hostpilot.conf
HP_HOSTS_FILE=''   # <dir>/hosts.conf
HP_SECRETS_FILE='' # <dir>/secrets
HP_CONFIG_OVERRIDE=${HP_CONFIG_OVERRIDE:-}  # set by -c/--config
HP_WIN_PASSWORD='' # kept in memory only, never exported globally

# Inventory (filled by inventory_load). HOST_NAMES keeps file order.
HOST_NAMES=()
declare -A HOST_ADDR=() HOST_OS=() HOST_USER=() HOST_PORT=() HOST_TAGS=() HOST_LINENO=()
INV_ERRORS=()
INV_WARNINGS=()

# Result of resolve_targets.
TARGETS=()

cfg() { printf '%s' "${CFG[$1]-}"; }

config_defaults() {
    CFG=(
        [DEFAULT_LINUX_USER]=root
        [DEFAULT_WINDOWS_USER]=Administrator
        [DEFAULT_PORT]=22
        [SSH_CONNECT_TIMEOUT]=5
        [SSH_KEY]=''
        [SSH_KNOWN_HOSTS]=''
        [STRICT_HOST_KEYS]=accept-new
        [PARALLEL]=8
        [DATA_DIR]=''
        [LINUX_BACKUP_PATHS]='/etc /home /var/www'
        [WINDOWS_BACKUP_PATHS]='C:\Users\Administrator\Documents'
        [BACKUP_RETENTION]=7
        [LVM_SNAPSHOT]=auto
        [LVM_SNAPSHOT_SIZE]=1G
        [LOG_LINES]=100
    )
}

# Find the config directory (does not need to exist yet).
# Order: -c DIR, $HOSTPILOT_CONFIG_DIR, <install dir>/config (if it holds a real config),
# ${XDG_CONFIG_HOME:-~/.config}/hostpilot
config_find_dir() {
    if [[ -n $HP_CONFIG_OVERRIDE ]]; then
        printf '%s' "$HP_CONFIG_OVERRIDE"
    elif [[ -n ${HOSTPILOT_CONFIG_DIR:-} ]]; then
        printf '%s' "$HOSTPILOT_CONFIG_DIR"
    elif [[ -f $HP_ROOT/config/hostpilot.conf || -f $HP_ROOT/config/hosts.conf ]]; then
        printf '%s' "$HP_ROOT/config"
    else
        printf '%s' "${XDG_CONFIG_HOME:-$HOME/.config}/hostpilot"
    fi
}

config_set_paths() {
    HP_CONFIG_DIR=$(config_find_dir)
    HP_CONF_FILE="$HP_CONFIG_DIR/hostpilot.conf"
    HP_HOSTS_FILE="$HP_CONFIG_DIR/hosts.conf"
    HP_SECRETS_FILE="$HP_CONFIG_DIR/secrets"
}

# Strip optional surrounding quotes, or an inline " # comment" from unquoted values.
# No escape processing: backslashes are literal (Windows paths).
_cfg_value() {
    local v
    v=$(hp_trim "$1")
    if [[ ${#v} -ge 2 && ${v:0:1} == '"' && ${v: -1} == '"' ]]; then
        v=${v:1:${#v}-2}
    elif [[ ${#v} -ge 2 && ${v:0:1} == "'" && ${v: -1} == "'" ]]; then
        v=${v:1:${#v}-2}
    elif [[ ${v:0:1} == '"' || ${v:0:1} == "'" ]]; then
        # quoted value followed by a comment: KEY="a b"   # comment
        local q=${v:0:1} rest=${v:1}
        if [[ $rest == *"$q"* ]]; then
            v=${rest%%"$q"*}
        fi
    else
        v=${v%%[[:space:]]#*}
        v=$(hp_trim "$v")
    fi
    printf '%s' "$v"
}

_cfg_known_key() {
    local k
    for k in "${HP_CFG_KEYS[@]}"; do
        [[ $k == "$1" ]] && return 0
    done
    return 1
}

# Parse a KEY=VALUE file into CFG (whitelisted keys only).
# config_parse_file FILE -> 0 ok, 1 errors (printed)
config_parse_file() {
    local file=$1 line key val n=0 rc=0
    [[ -r $file ]] || { err "cannot read $file"; return 1; }
    while IFS= read -r line || [[ -n $line ]]; do
        n=$((n + 1))
        line=$(hp_trim "${line%$'\r'}")
        [[ -z $line || ${line:0:1} == '#' ]] && continue
        line=${line#export }
        if [[ ! $line =~ ^([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=(.*)$ ]]; then
            err "$file:$n: expected KEY=VALUE"
            rc=1
            continue
        fi
        key=${BASH_REMATCH[1]}
        val=$(_cfg_value "${BASH_REMATCH[2]}")
        if ! _cfg_known_key "$key"; then
            warn "$file:$n: unknown setting '$key' ignored"
            continue
        fi
        CFG[$key]=$val
    done <"$file"
    return "$rc"
}

# Validate CFG values; print errors.
config_validate() {
    local rc=0
    _cv_int() {
        local k=$1 min=$2 max=$3 v=${CFG[$1]}
        if ! hp_is_int "$v" || ((v < min || v > max)); then
            err "setting $k='$v' must be an integer between $min and $max"
            rc=1
        fi
    }
    _cv_int DEFAULT_PORT 1 65535
    _cv_int SSH_CONNECT_TIMEOUT 1 300
    _cv_int PARALLEL 1 256
    _cv_int BACKUP_RETENTION 0 100000
    _cv_int LOG_LINES 1 100000
    case ${CFG[STRICT_HOST_KEYS]} in
        accept-new | yes | no) ;;
        *) err "setting STRICT_HOST_KEYS must be accept-new, yes or no"; rc=1 ;;
    esac
    case ${CFG[LVM_SNAPSHOT]} in
        auto | yes | no) ;;
        *) err "setting LVM_SNAPSHOT must be auto, yes or no"; rc=1 ;;
    esac
    if [[ ! ${CFG[LVM_SNAPSHOT_SIZE]} =~ ^[0-9]+[KMGTkmgt]?$ ]]; then
        err "setting LVM_SNAPSHOT_SIZE must look like 512M or 1G"
        rc=1
    fi
    if [[ -z ${CFG[DEFAULT_LINUX_USER]} || -z ${CFG[DEFAULT_WINDOWS_USER]} ]]; then
        err "DEFAULT_LINUX_USER / DEFAULT_WINDOWS_USER cannot be empty"
        rc=1
    fi
    unset -f _cv_int
    return "$rc"
}

# Load settings: defaults < hostpilot.conf < HOSTPILOT_* env vars.
config_load() {
    local k ev
    config_defaults
    config_set_paths
    if [[ -f $HP_CONF_FILE ]]; then
        config_parse_file "$HP_CONF_FILE" || return 1
    fi
    for k in "${HP_CFG_KEYS[@]}"; do
        ev="HOSTPILOT_$k"
        [[ -n ${!ev+x} ]] && CFG[$k]=${!ev}
    done
    [[ -z ${CFG[DATA_DIR]} ]] && CFG[DATA_DIR]="${XDG_DATA_HOME:-$HOME/.local/share}/hostpilot"
    CFG[DATA_DIR]=${CFG[DATA_DIR]/#\~/$HOME}
    CFG[SSH_KEY]=${CFG[SSH_KEY]/#\~/$HOME}
    CFG[SSH_KNOWN_HOSTS]=${CFG[SSH_KNOWN_HOSTS]/#\~/$HOME}
    [[ -n ${HP_PARALLEL_OVERRIDE:-} ]] && CFG[PARALLEL]=$HP_PARALLEL_OVERRIDE
    config_validate || return 1
    if [[ -n ${CFG[SSH_KEY]} && ! -r ${CFG[SSH_KEY]} ]]; then
        err "SSH_KEY '${CFG[SSH_KEY]}' is not readable"
        return 1
    fi
    return 0
}

# Windows password: $HOSTPILOT_WINDOWS_PASSWORD, else WINDOWS_PASSWORD in <config>/secrets
# (file must not be readable by group/others). Never logged, never exported globally.
config_load_secrets() {
    local mode line
    if [[ -n ${HOSTPILOT_WINDOWS_PASSWORD:-} ]]; then
        HP_WIN_PASSWORD=$HOSTPILOT_WINDOWS_PASSWORD
        return 0
    fi
    [[ -f $HP_SECRETS_FILE ]] || return 0
    mode=$(hp_file_mode "$HP_SECRETS_FILE") || mode=777
    # Windows Git Bash emulates file modes (chmod has no effect): there the file is protected
    # by the NTFS permissions of the user profile instead.
    if [[ ${mode: -2} != 00 ]] && ! hp_is_msys; then
        err "$HP_SECRETS_FILE has permissions $mode; it must be private: chmod 600 '$HP_SECRETS_FILE'"
        return 1
    fi
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        if [[ $line =~ ^[[:space:]]*WINDOWS_PASSWORD[[:space:]]*=(.*)$ ]]; then
            HP_WIN_PASSWORD=$(_cfg_value "${BASH_REMATCH[1]}")
        fi
    done <"$HP_SECRETS_FILE"
    return 0
}

# ---------------------------------------------------------------- inventory

hp_valid_name() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }
# Words with a meaning in target expressions cannot be host names.
hp_reserved_name() { [[ ${1,,} == all || ${1,,} == linux || ${1,,} == windows ]]; }
hp_valid_tags() { [[ -z $1 || $1 =~ ^[A-Za-z0-9._-]+(,[A-Za-z0-9._-]+)*$ ]]; }
# Normalize a tag list: spaces around commas are dropped ("a, b" -> "a,b"); spaces inside a
# tag are kept so that hp_valid_tags rejects them ("a b" stays invalid).
hp_norm_tags() {
    local in=$1 t out=''
    local -a parts
    IFS=',' read -r -a parts <<<"$in"
    for t in "${parts[@]}"; do
        t=$(hp_trim "$t")
        out+="${out:+,}$t"
    done
    [[ $in =~ ,[[:space:]]*$ ]] && out+=,
    printf '%s' "$out"
}
hp_valid_address() { [[ $1 =~ ^[A-Za-z0-9.:_%-]+$ && ${1:0:1} != - ]]; }

inventory_reset() {
    HOST_NAMES=()
    HOST_ADDR=() HOST_OS=() HOST_USER=() HOST_PORT=() HOST_TAGS=() HOST_LINENO=()
    INV_ERRORS=()
    INV_WARNINGS=()
}

# Parse hosts.conf. Fills HOST_* and INV_ERRORS. Returns 1 when there are errors.
# Format: name | address | os [| user [| port [| tags]]]   (3-field legacy format accepted)
inventory_load() {
    local file=${1:-$HP_HOSTS_FILE} line n=0 i
    local -a f
    local name addr os user port tags
    inventory_reset
    if [[ ! -f $file ]]; then
        INV_ERRORS+=("inventory file not found: $file (run 'hostpilot init')")
        return 1
    fi
    while IFS= read -r line || [[ -n $line ]]; do
        n=$((n + 1))
        line=$(hp_trim "${line%$'\r'}")
        [[ -z $line || ${line:0:1} == '#' ]] && continue
        IFS='|' read -r -a f <<<"$line|"
        for i in "${!f[@]}"; do f[i]=$(hp_trim "${f[i]}"); done
        if ((${#f[@]} < 3)); then
            INV_ERRORS+=("line $n: expected at least 3 fields 'name | address | os', got: $line")
            continue
        fi
        if ((${#f[@]} > 6)); then
            INV_ERRORS+=("line $n: too many fields (max 6: name | address | os | user | port | tags)")
            continue
        fi
        name=${f[0]} addr=${f[1]} os=${f[2],,} user=${f[3]:-} port=${f[4]:-} tags=${f[5]:-}
        tags=$(hp_norm_tags "$tags")
        if [[ -z $name ]] || ! hp_valid_name "$name"; then
            INV_ERRORS+=("line $n: invalid host name '$name' (letters, digits, . _ - only)")
            continue
        fi
        if hp_reserved_name "$name"; then
            INV_ERRORS+=("line $n: '$name' cannot be a host name (reserved word in target expressions: all, linux, windows)")
            continue
        fi
        if [[ -n ${HOST_OS[$name]+x} ]]; then
            INV_ERRORS+=("line $n: duplicate host name '$name' (first defined on line ${HOST_LINENO[$name]})")
            continue
        fi
        if [[ -z $addr ]]; then
            INV_ERRORS+=("line $n: host '$name' has an empty address")
            continue
        fi
        if ! hp_valid_address "$addr"; then
            INV_ERRORS+=("line $n: host '$name' has an invalid address '$addr'")
            continue
        fi
        if [[ $os != linux && $os != windows ]]; then
            INV_ERRORS+=("line $n: host '$name' has os '$os' (must be linux or windows)")
            continue
        fi
        if [[ -n $user && ! $user =~ ^[A-Za-z0-9._\\@-]+$ ]]; then
            INV_ERRORS+=("line $n: host '$name' has an invalid user '$user'")
            continue
        fi
        if [[ -n $port ]] && { ! hp_is_int "$port" || ((port < 1 || port > 65535)); }; then
            INV_ERRORS+=("line $n: host '$name' has an invalid port '$port'")
            continue
        fi
        if ! hp_valid_tags "$tags"; then
            INV_ERRORS+=("line $n: host '$name' has invalid tags '$tags' (comma separated words, no spaces inside a tag)")
            continue
        fi
        if [[ -z $user ]]; then
            if [[ $os == linux ]]; then user=${CFG[DEFAULT_LINUX_USER]}; else user=${CFG[DEFAULT_WINDOWS_USER]}; fi
        fi
        [[ -z $port ]] && port=${CFG[DEFAULT_PORT]}
        HOST_NAMES+=("$name")
        HOST_ADDR[$name]=$addr
        HOST_OS[$name]=$os
        HOST_USER[$name]=$user
        HOST_PORT[$name]=$port
        HOST_TAGS[$name]=$tags
        HOST_LINENO[$name]=$n
    done <"$file"
    if ((${#HOST_NAMES[@]} == 0 && ${#INV_ERRORS[@]} == 0)); then
        INV_WARNINGS+=("no hosts defined in $file")
    fi
    ((${#INV_ERRORS[@]} == 0))
}

host_exists() { [[ -n ${HOST_OS[$1]+x} ]]; }

# Count hosts per OS: sets INV_COUNT_LINUX / INV_COUNT_WINDOWS.
inventory_counts() {
    local h
    INV_COUNT_LINUX=0 INV_COUNT_WINDOWS=0
    for h in "${HOST_NAMES[@]}"; do
        if [[ ${HOST_OS[$h]} == linux ]]; then
            INV_COUNT_LINUX=$((INV_COUNT_LINUX + 1))
        else
            INV_COUNT_WINDOWS=$((INV_COUNT_WINDOWS + 1))
        fi
    done
}

inventory_summary() {
    inventory_counts
    printf '%s: %d linux, %d windows' "$(hp_plural "${#HOST_NAMES[@]}" host)" "$INV_COUNT_LINUX" "$INV_COUNT_WINDOWS"
}

# All distinct tags, sorted.
inventory_tags() {
    local h t
    local -A seen=()
    for h in "${HOST_NAMES[@]}"; do
        local IFS=,
        for t in ${HOST_TAGS[$h]}; do
            [[ -n $t ]] && seen[$t]=1
        done
    done
    ((${#seen[@]})) && printf '%s\n' "${!seen[@]}" | sort
    return 0
}

host_has_tag() {
    local t
    local IFS=,
    for t in ${HOST_TAGS[$1]}; do
        [[ $t == "$2" ]] && return 0
    done
    return 1
}

# " (did you mean tag:lab?)" for an unknown target token, or nothing.
_target_hint() {
    local tok=$1 h t
    local -a near=()
    while IFS= read -r t; do
        [[ -n $t && $t == "$tok" ]] && { printf ' (did you mean tag:%s?)' "$t"; return 0; }
    done < <(inventory_tags)
    for h in "${HOST_NAMES[@]}"; do
        if [[ ${h,,} == "${tok,,}" ]] || { ((${#tok} >= 2)) && [[ ${h,,} == *"${tok,,}"* ]]; }; then
            near+=("$h")
        fi
    done
    if ((${#near[@]})); then
        ((${#near[@]} > 3)) && near=("${near[@]:0:3}")
        printf ' (did you mean %s?)' "$(hp_join ' or ' "${near[@]}")"
    fi
    return 0
}

# Resolve a target expression into TARGETS (inventory order, no duplicates).
# Expression: comma separated list of: all | linux | windows | tag:NAME | host name | address
# resolve_targets EXPR -> 0 ok, 2 error (unknown token / empty selection)
resolve_targets() {
    local expr=$1 tok h matched rc=0
    local -A pick=()
    local -a toks
    TARGETS=()
    expr=$(hp_trim "$expr")
    if [[ -z $expr ]]; then
        err "empty target expression"
        return 2
    fi
    IFS=',' read -r -a toks <<<"$expr"
    for tok in "${toks[@]}"; do
        tok=$(hp_trim "$tok")
        [[ -z $tok ]] && continue
        matched=0
        case $tok in
            all)
                for h in "${HOST_NAMES[@]}"; do pick[$h]=1; matched=1; done ;;
            linux | windows)
                for h in "${HOST_NAMES[@]}"; do
                    [[ ${HOST_OS[$h]} == "$tok" ]] && { pick[$h]=1; matched=1; }
                done
                if ((!matched)); then
                    err "no $tok hosts in the inventory"
                    rc=2
                    matched=1
                fi ;;
            tag:*)
                for h in "${HOST_NAMES[@]}"; do
                    host_has_tag "$h" "${tok#tag:}" && { pick[$h]=1; matched=1; }
                done
                if ((!matched)); then
                    err "no host has tag '${tok#tag:}'"
                    rc=2
                    matched=1
                fi ;;
            *)
                if host_exists "$tok"; then
                    pick[$tok]=1
                    matched=1
                else
                    for h in "${HOST_NAMES[@]}"; do
                        [[ ${HOST_ADDR[$h]} == "$tok" ]] && { pick[$h]=1; matched=1; }
                    done
                fi
                if ((!matched)); then
                    err "unknown host '$tok' (not a name or address in $HP_HOSTS_FILE)$(_target_hint "$tok")"
                    rc=2
                fi ;;
        esac
    done
    ((rc)) && return "$rc"
    for h in "${HOST_NAMES[@]}"; do
        [[ -n ${pick[$h]+x} ]] && TARGETS+=("$h")
    done
    if ((${#TARGETS[@]} == 0)); then
        err "target expression '$expr' selects no hosts"
        return 2
    fi
    return 0
}

# Append a host line to hosts.conf.
# inventory_add NAME ADDRESS OS [USER] [PORT] [TAGS]
inventory_add() {
    local name=$1 addr=$2 os=${3,,} user=${4:-} port=${5:-} tags=${6:-}
    local file=$HP_HOSTS_FILE line
    hp_valid_name "$name" || { err "invalid host name '$name' (letters, digits, . _ - only)"; return 2; }
    hp_reserved_name "$name" && { err "'$name' cannot be a host name: it is a reserved word in target expressions (all, linux, windows)"; return 2; }
    hp_valid_address "$addr" || { err "invalid address '$addr'"; return 2; }
    [[ $os == linux || $os == windows ]] || { err "os must be linux or windows"; return 2; }
    if [[ -n $user && ! $user =~ ^[A-Za-z0-9._\\@-]+$ ]]; then err "invalid user '$user'"; return 2; fi
    if [[ -n $port ]] && { ! hp_is_int "$port" || ((port < 1 || port > 65535)); }; then
        err "invalid port '$port'"; return 2
    fi
    tags=$(hp_norm_tags "$tags")
    hp_valid_tags "$tags" || { err "invalid tags '$tags' (comma separated words, no spaces inside a tag)"; return 2; }
    if [[ -f $file ]]; then
        inventory_load "$file" >/dev/null 2>&1
        if host_exists "$name"; then err "host '$name' already exists (line ${HOST_LINENO[$name]})"; return 1; fi
    elif [[ $DRY_RUN -ne 1 ]]; then
        mkdir -p "$(dirname "$file")" || return 1
        printf '# name | address | os | user | port | tags\n' >"$file" || return 1
        chmod 600 "$file"
    fi
    local -a fields=("$name" "$addr" "$os" "$user" "$port" "$tags")
    while ((${#fields[@]} > 3)) && [[ -z ${fields[-1]} ]]; do
        unset 'fields[-1]'
    done
    printf -v line '%-14s | %-15s | %-7s' "${fields[0]}" "${fields[1]}" "${fields[2]}"
    local i
    for ((i = 3; i < ${#fields[@]}; i++)); do
        line+=" | ${fields[i]}"
    done
    line=$(hp_trim "$line")
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '[dry-run] would add this line to %s:\n  %s\n' "$file" "$line"
        return 0
    fi
    # ensure the file ends with a newline before appending
    if [[ -s $file && $(tail -c1 "$file" | od -An -c | tr -d ' ') != '\n' ]]; then
        printf '\n' >>"$file"
    fi
    printf '%s\n' "$line" >>"$file" || return 1
    inventory_load "$file" >/dev/null 2>&1
    return 0
}

# Remove the line defining NAME from hosts.conf (comments and other lines untouched).
inventory_remove() {
    local name=$1 file=$HP_HOSTS_FILE tmp
    inventory_load "$file" >/dev/null 2>&1
    host_exists "$name" || { err "unknown host '$name'"; return 1; }
    local lineno=${HOST_LINENO[$name]}
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '[dry-run] would remove line %d of %s:\n  %s\n' "$lineno" "$file" "$(sed -n "${lineno}p" "$file")"
        return 0
    fi
    tmp=$(mktemp "$file.XXXXXX") || return 1
    if ! awk -v n="$lineno" 'NR != n' "$file" >"$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    chmod --reference="$file" "$tmp" 2>/dev/null || chmod 600 "$tmp"
    mv -f "$tmp" "$file" || return 1
    inventory_load "$file" >/dev/null 2>&1
    return 0
}

# Create the config dir from the examples (never overwrite).
config_init() {
    local dir=$HP_CONFIG_DIR f created=0
    if [[ $DRY_RUN -eq 1 ]]; then
        for f in hostpilot.conf hosts.conf; do
            if [[ -e $dir/$f ]]; then msg "exists, would keep: $dir/$f"; else msg "[dry-run] would create $dir/$f"; fi
        done
        return 0
    fi
    mkdir -p "$dir" || { err "cannot create $dir"; return 1; }
    chmod 700 "$dir" 2>/dev/null
    for f in hostpilot.conf hosts.conf; do
        if [[ -e $dir/$f ]]; then
            msg "exists, kept: $dir/$f"
        else
            cp "$HP_ROOT/config/$f.example" "$dir/$f" || return 1
            chmod 600 "$dir/$f"
            msg "created: $dir/$f"
            created=1
        fi
    done
    mkdir -p "${CFG[DATA_DIR]}" 2>/dev/null
    if ((created)); then
        msg ""
        msg "Next steps:"
        msg "  1. Make sure you can SSH to your servers with a key, see:"
        msg "       $(hp_doc_path linux-setup.md)"
        msg "       $(hp_doc_path windows-setup.md)"
        msg "  2. Add them: hostpilot hosts add NAME ADDRESS linux|windows [--tags a,b]"
        msg "     (or edit $dir/hosts.conf)"
        msg "  3. Run: hostpilot hosts check && hostpilot status"
    fi
    return 0
}
