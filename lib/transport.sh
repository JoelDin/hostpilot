# shellcheck shell=bash disable=SC2034  # globals are shared between the lib/*.sh files
# hostpilot - transport: everything that talks to remote hosts goes through here.
#
#  * Reachability: plain TCP connect to the SSH port (ICMP is blocked by default on Windows).
#  * Linux:   ssh ... 'bash -s -- ARGS' with the script on stdin (sudo -n when needed).
#  * Windows: ssh ... 'powershell.exe ... -EncodedCommand <bootstrap>' where the bootstrap reads
#             the real script from stdin and runs it as a ScriptBlock with ARGS, so param()
#             blocks work and there is no command-line length or quoting problem.
#  * All ssh/scp option lists are built by ONE function (_hp_ssh_opts).
#  * In DRY_RUN mode nothing is executed: the command is printed instead.

PS_EXE_ARGS='powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -OutputFormat Text'
WIN_TEMP_DIR='C:/Windows/Temp'

# True when this host authenticates with a password through sshpass.
_hp_use_password() {
    [[ ${HOST_OS[$1]} == windows && -n $HP_WIN_PASSWORD ]]
}

# Common ssh/scp -o options for HOST into the array named by $2.
# _hp_ssh_opts HOST ARRAYNAME
_hp_ssh_opts() {
    local h=$1
    local -n _out=$2
    _out=(
        -o "ConnectTimeout=${CFG[SSH_CONNECT_TIMEOUT]}"
        -o "StrictHostKeyChecking=${CFG[STRICT_HOST_KEYS]}"
        -o "ServerAliveInterval=15"
        -o "ServerAliveCountMax=4"
        -o "LogLevel=ERROR"
        -o "User=${HOST_USER[$h]}"
    )
    if _hp_use_password "$h"; then
        _out+=(-o "BatchMode=no" -o "NumberOfPasswordPrompts=1"
            -o "PreferredAuthentications=publickey,password,keyboard-interactive")
    else
        _out+=(-o "BatchMode=yes")
    fi
    [[ -n ${CFG[SSH_KEY]} ]] && _out+=(-i "${CFG[SSH_KEY]}" -o "IdentitiesOnly=yes")
    [[ -n ${CFG[SSH_KNOWN_HOSTS]} ]] && _out+=(-o "UserKnownHostsFile=${CFG[SSH_KNOWN_HOSTS]}")
    return 0
}

# Build the full ssh command (array) for HOST running REMOTE_CMD.
# _hp_ssh_cmd HOST ARRAYNAME REMOTE_CMD
_hp_ssh_cmd() {
    local h=$1 remote=$3
    local -n _cmd=$2
    local -a opts
    _hp_ssh_opts "$h" opts
    _cmd=()
    _hp_use_password "$h" && _cmd+=(sshpass -e)
    _cmd+=(ssh -T "${opts[@]}" -p "${HOST_PORT[$h]}" -- "${HOST_ADDR[$h]}" "$remote")
}

# scp remote spec: [addr]:path for IPv6, addr:path otherwise.
_hp_scp_remote() {
    local addr=${HOST_ADDR[$1]}
    [[ $addr == *:* ]] && addr="[$addr]"
    printf '%s:%s' "$addr" "$2"
}

# Run an already built command array, injecting the password via the SSHPASS env var of
# that single child only (never on the command line, never exported to this shell).
_hp_exec() {
    local h=$1
    shift
    if _hp_use_password "$h"; then
        SSHPASS=$HP_WIN_PASSWORD "$@"
    else
        "$@"
    fi
}

# Dry-run plan lines: short and human. The full ssh/scp command line (options, key path) is
# only printed with HOSTPILOT_VERBOSE=1.
# _hp_dry_where HOST [ROOT] -> "web01 (linux, ssh root@10.0.0.1:22, as root through sudo -n)"
_hp_dry_where() {
    local h=$1 root=${2:-0} addr=${HOST_ADDR[$1]} extra=''
    [[ $addr == *:* ]] && addr="[$addr]"
    [[ $root -eq 1 && ${HOST_OS[$h]} == linux && ${HOST_USER[$h]} != root ]] && extra+=', as root through sudo -n'
    _hp_use_password "$h" && extra+=', password through sshpass'
    printf '%s (%s, ssh %s@%s:%s%s)' "$h" "${HOST_OS[$h]}" "${HOST_USER[$h]}" "$addr" "${HOST_PORT[$h]}" "$extra"
}
# _hp_dry TEXT CMD... : print "[dry-run] TEXT", plus the full command when verbose.
_hp_dry() {
    local text=$1 a out=''
    shift
    printf '[dry-run] %s\n' "$text"
    [[ ${HOSTPILOT_VERBOSE:-0} == 1 ]] || return 0
    for a in "$@"; do
        if [[ $a =~ ^[A-Za-z0-9_./:=@,+-]+$ ]]; then out+="$a "; else out+="$(hp_shquote "$a") "; fi
    done
    printf '[dry-run]   full command: %s\n' "${out% }"
}

# ------------------------------------------------------------------ reachability

# tcp_check HOST -> 0 if the SSH port accepts TCP connections within SSH_CONNECT_TIMEOUT.
# On failure TCP_WHY is set to: timeout | unresolved | refused
TCP_WHY=''
tcp_check() {
    local h=$1 e rc try
    TCP_WHY=''
    # Git Bash: a connect to a listening loopback port is occasionally refused when several
    # probes run at once (seen on Windows CI runners), so a refusal is retried once there.
    for try in 1 2; do
        # shellcheck disable=SC2016  # $1/$2 are expanded by the child bash
        e=$(hp_timeout "${CFG[SSH_CONNECT_TIMEOUT]}" "${BASH:-bash}" -c 'exec 3<>"/dev/tcp/$1/$2"' _ \
            "${HOST_ADDR[$h]}" "${HOST_PORT[$h]}" 2>&1 >/dev/null)
        rc=$?
        ((rc == 0)) && return 0
        ((rc == 124)) && break
        [[ $e == *"not known"* || $e == *"resolv"* || $e == *"No address"* ]] && break
        ((try == 1)) && hp_is_msys && { sleep 0.3; continue; }
        break
    done
    if ((rc == 124)); then
        TCP_WHY='timeout'
    elif [[ $e == *"not known"* || $e == *"resolv"* || $e == *"No address"* ]]; then
        TCP_WHY=unresolved
    else
        TCP_WHY=refused
    fi
    return 1
}

# Human explanation of a failed tcp_check: hp_unreach_msg HOST WHY
hp_unreach_msg() {
    local h=$1 why=${2:-} where
    where="TCP port ${HOST_PORT[$h]} on ${HOST_ADDR[$h]}"
    case $why in
        timeout) printf 'Unreachable: %s: no answer within %ss (host down or port filtered by a firewall?).\n' "$where" "${CFG[SSH_CONNECT_TIMEOUT]}" ;;
        unresolved) printf "Unreachable: the address '%s' could not be resolved (DNS).\n" "${HOST_ADDR[$h]}" ;;
        refused) printf 'Unreachable: %s: connection refused (is the SSH server running on that port?).\n' "$where" ;;
        *) printf 'Unreachable: %s: connection refused or timed out (%ss).\n' "$where" "${CFG[SSH_CONNECT_TIMEOUT]}" ;;
    esac
}

# Probe many hosts in parallel. Fills associative arrays REACH[host]=1|0 and
# REACH_WHY[host]=timeout|unresolved|refused (unreachable hosts only).
# probe_hosts HOST...
declare -A REACH=() REACH_WHY=()
probe_hosts() {
    local d h n=0
    REACH=() REACH_WHY=()
    (($#)) || return 0
    hp_mktemp_dir d || return 1
    for h in "$@"; do
        { if tcp_check "$h"; then : >"$d/$h.up"; else printf '%s' "$TCP_WHY" >"$d/$h.why"; fi; } &
        n=$((n + 1))
        if ((n >= 64)); then wait -n 2>/dev/null; n=$((n - 1)); fi
    done
    wait
    for h in "$@"; do
        if [[ -e $d/$h.up ]]; then
            REACH[$h]=1
        else
            REACH[$h]=0
            REACH_WHY[$h]=$(cat "$d/$h.why" 2>/dev/null)
        fi
    done
    rm -rf -- "$d"
    return 0
}

# ------------------------------------------------------------------ helpers

# Path of a remote script for HOST: remote/linux/NAME.sh or remote/windows/NAME.ps1
remote_script_path() {
    local h=$1 name=$2
    if [[ ${HOST_OS[$h]} == windows ]]; then
        printf '%s/remote/windows/%s.ps1' "$HP_ROOT" "$name"
    else
        printf '%s/remote/linux/%s.sh' "$HP_ROOT" "$name"
    fi
}

# Escape TEXT for the inside of a PowerShell single-quoted string (no quotes added).
# PowerShell also ends a '...' string at the typographic quotes U+2018-U+201B, so those are
# doubled too, like the ASCII quote: otherwise a value such as "x’;Remove-Item ..." would
# escape the string. _ps_sq TEXT
_ps_sq() {
    local s=$1
    s=${s//\'/\'\'}
    s=${s//‘/‘‘}
    s=${s//’/’’}
    s=${s//‚/‚‚}
    s=${s//‛/‛‛}
    printf '%s' "$s"
}

# Quote one argument for PowerShell: bare -Switch names stay bare, everything else '...'.
_ps_quote() {
    local a=$1
    if [[ $a =~ ^-[A-Za-z][A-Za-z0-9]*$ ]]; then
        printf '%s' "$a"
    else
        printf "'%s'" "$(_ps_sq "$a")"
    fi
}

# UTF-16LE base64 for powershell -EncodedCommand.
ps_encode() {
    printf '%s' "$1" | iconv -f UTF-8 -t UTF-16LE | hp_base64
}

# The bootstrap: read the script from stdin as UTF-8, run it as a ScriptBlock with ARGS,
# and turn its outcome into a process exit code.
# ps_bootstrap script|command [ARGS...]
#   script:  exit code = the script's exit code (scripts exit non-zero themselves on failure)
#   command: decided like 'powershell -Command': a native exit code ($LASTEXITCODE) or
#            the success ($?) of the LAST statement. Errors that were caught (try/catch)
#            or silenced (-ErrorAction SilentlyContinue) do not make the command fail.
#            ($Error is not used: it also records caught and silenced errors.)
ps_bootstrap() {
    local mode=$1 a args='' tail='' verdict
    shift
    for a in "$@"; do args+=" $(_ps_quote "$a")"; done
    # shellcheck disable=SC2016  # PowerShell code, expanded by PowerShell
    if [[ $mode == command ]]; then
        # one extra line after the command records $? of its last statement
        tail="+[Environment]::NewLine+'\$global:HpLastOk=\$?'"
        verdict='if(-not $global:HpLastOk){exit 1};exit 0'
    else
        verdict='if(-not $ok){exit 1};exit 0'
    fi
    printf '%s' "\$ProgressPreference='SilentlyContinue';" \
        "\$r=New-Object System.IO.StreamReader([Console]::OpenStandardInput(),(New-Object System.Text.UTF8Encoding(\$false)));" \
        "\$s=\$r.ReadToEnd()$tail;" \
        "\$global:LASTEXITCODE=0;\$global:HpLastOk=\$true;" \
        "try{& ([ScriptBlock]::Create(\$s))$args;\$ok=\$?}" \
        "catch{[Console]::Error.WriteLine(\$_.Exception.Message);exit 1};" \
        "if(\$LASTEXITCODE){exit \$LASTEXITCODE};" \
        "$verdict"
}

# Remote command string for Linux: [sudo -n] bash -s -- 'ARG'...
_linux_bash_cmd() {
    local h=$1 root=$2
    shift 2
    local cmd='bash -s'
    if [[ $root -eq 1 && ${HOST_USER[$h]} != root ]]; then
        cmd='sudo -n bash -s'
    fi
    (($#)) && cmd+=" -- $(hp_shquote_args "$@")"
    printf '%s' "$cmd"
}

# ------------------------------------------------------------------ execution

# Run SCRIPT_TEXT (from stdin of this function's caller: a file path) on HOST.
# remote_exec_file HOST NEEDS_ROOT FILE [ARGS...]
# Linux: file is a bash script; Windows: a PowerShell script.
# stdout/stderr of the remote side pass through; returns the remote exit code
# (255 = ssh connection/authentication error).
remote_exec_file() {
    local h=$1 root=$2 file=$3
    shift 3
    local -a cmd
    local remote
    if [[ ! -r $file ]]; then
        printf 'hostpilot: remote script not found: %s\n' "$file" >&2
        return 1
    fi
    if [[ ${HOST_OS[$h]} == windows ]]; then
        remote="$PS_EXE_ARGS -EncodedCommand $(ps_encode "$(ps_bootstrap script "$@")")"
    else
        remote=$(_linux_bash_cmd "$h" "$root" "$@")
    fi
    _hp_ssh_cmd "$h" cmd "$remote"
    if [[ $DRY_RUN -eq 1 ]]; then
        _hp_dry "would run on $(_hp_dry_where "$h" "$root") with script on stdin: ${file#"$HP_ROOT"/}$( (($#)) && printf ' (args: %s)' "$*")" "${cmd[@]}"
        return 0
    fi
    if [[ ${HOST_OS[$h]} == windows ]]; then
        _hp_exec "$h" "${cmd[@]}" <"$file"
    else
        # Wrap in { ... } so bash parses the whole script before running it: commands in the
        # script can never swallow the rest of the script from stdin.
        { printf '{\n'; cat -- "$file"; printf '\n}\n'; } | _hp_exec "$h" "${cmd[@]}"
    fi
}

# remote_script HOST NAME NEEDS_ROOT [ARGS...]  -> runs remote/<os>/NAME.(sh|ps1)
remote_script() {
    local h=$1 name=$2 root=$3
    shift 3
    remote_exec_file "$h" "$root" "$(remote_script_path "$h" "$name")" "$@"
}

# Run an ad-hoc command: bash on Linux, PowerShell on Windows. Sent on stdin (no quoting issues).
# remote_command HOST NEEDS_ROOT COMMAND
remote_command() {
    local h=$1 root=$2 command=$3
    local -a cmd
    local remote
    if [[ ${HOST_OS[$h]} == windows ]]; then
        remote="$PS_EXE_ARGS -EncodedCommand $(ps_encode "$(ps_bootstrap command)")"
    else
        remote=$(_linux_bash_cmd "$h" "$root")
    fi
    _hp_ssh_cmd "$h" cmd "$remote"
    if [[ $DRY_RUN -eq 1 ]]; then
        _hp_dry "would run on $(_hp_dry_where "$h" "$root") with command on stdin: $command" "${cmd[@]}"
        return 0
    fi
    if [[ ${HOST_OS[$h]} == windows ]]; then
        printf '%s\n' "$command" | _hp_exec "$h" "${cmd[@]}"
    else
        printf '{\n%s\n}\n' "$command" | _hp_exec "$h" "${cmd[@]}"
    fi
}

# Run a raw remote command line (already quoted for the remote shell), stdin passes through.
# DESCRIPTION is what a dry run shows (default: the command line itself).
# remote_raw HOST REMOTE_CMDLINE [DESCRIPTION]
remote_raw() {
    local h=$1
    local -a cmd
    _hp_ssh_cmd "$h" cmd "$2"
    if [[ $DRY_RUN -eq 1 ]]; then
        _hp_dry "would run on $(_hp_dry_where "$h"): ${3:-$2}" "${cmd[@]}"
        return 0
    fi
    _hp_exec "$h" "${cmd[@]}"
}

# Run a PowerShell snippet on a Windows host (encoded, no stdin needed).
# remote_ps HOST SNIPPET [DESCRIPTION]   (DESCRIPTION: what a dry run shows)
remote_ps() {
    local h=$1
    remote_raw "$h" "$PS_EXE_ARGS -EncodedCommand $(ps_encode "\$ProgressPreference='SilentlyContinue';$2")" \
        "${3:-PowerShell: $2}" </dev/null
}

# _hp_scp HOST SRC DST  (one side already in host:path form)
_hp_scp() {
    local h=$1 src=$2 dst=$3
    local -a opts cmd=()
    _hp_ssh_opts "$h" opts
    _hp_use_password "$h" && cmd+=(sshpass -e)
    cmd+=(scp -q "${opts[@]}" -P "${HOST_PORT[$h]}" -- "$src" "$dst")
    if [[ $DRY_RUN -eq 1 ]]; then
        _hp_dry "would copy with scp ($(_hp_dry_where "$h")): $src -> $dst" "${cmd[@]}"
        return 0
    fi
    _hp_exec "$h" "${cmd[@]}" </dev/null
}

# Copy a local file to HOST. Windows paths use forward slashes: C:/Windows/Temp/x
remote_copy_to() { _hp_scp "$1" "$2" "$(_hp_scp_remote "$1" "$3")"; }
# Copy a remote file from HOST to a local path.
remote_copy_from() { _hp_scp "$1" "$(_hp_scp_remote "$1" "$2")" "$3"; }
