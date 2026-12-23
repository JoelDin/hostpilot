# shellcheck shell=bash disable=SC2034  # globals are shared between the lib/*.sh files
# hostpilot - command line interface: argument parsing, help texts, dispatch.

# ------------------------------------------------------------------ help texts

cli_help_main() {
    cat <<EOF
hostpilot $HP_VERSION - agentless fleet management for Linux and Windows servers over SSH

Usage:
  hostpilot                          interactive menu (needs 'dialog' or 'whiptail')
  hostpilot COMMAND [OPTIONS]

Commands:
  init                               create a config directory from the examples
  hosts [list|check|add|remove]      show, validate and edit the inventory
  status   [-t EXPR] [--deep]        which hosts are online (--deep: health dashboard)
  monitor  TYPE [-t EXPR]            TYPE: cpu, memory, disk, sysinfo, health
  logs     [-t EXPR] [-n LINES]      recent system logs (--errors: errors only)
  services ACTION [NAME] -t EXPR     list | status | start | stop | restart
  update   check|apply -t EXPR       pending updates / install them (--reboot[-if-required])
  reboot   -t EXPR                   reboot hosts
  shutdown -t EXPR                   power hosts off
  run      -t EXPR -- COMMAND        run a command (bash on Linux, PowerShell on Windows)
  backup   SUBCOMMAND                create | list | verify | restore | delete | prune
  history  [-n N] [--raw]            the last N actions from the audit log
  version                            print the version
  help [COMMAND]                     help for a command (same as COMMAND --help)

Global options:
  -t, --targets EXPR   hosts to act on: all, linux, windows, tag:NAME, a host name or an
                       address; combine with commas (tag:prod,win-ad01)
  -y, --yes            do not ask for confirmation (required for destructive commands
                       when there is no terminal, e.g. cron)
  -n, --dry-run        show what would run on each host, change nothing
  -j, --parallel N     run on at most N hosts at the same time (default: PARALLEL)
  -c, --config DIR     use DIR instead of the default config directory
  -q, --quiet          for cron: no progress or log lines; per host output is shown
                       only for hosts that failed or were unreachable, followed by the
                       one-line summary (JSON output is unchanged)
      --json           JSON on stdout (every command that acts on hosts, hosts list,
                       history and the backup subcommands); see JSON OUTPUT below
      --no-color       disable colors (also: NO_COLOR=1)
  -h, --help           help

Exit codes: 0 all ok, 1 a host failed, 2 usage/config error, 3 no host reachable.

JSON OUTPUT (--json): commands that act on hosts print ONE array, one object per host:
  {"host","address","os","ok","status":"ok|failed|unreachable|would_run","rc",
   "duration_ms","data":{...}|null,"output","error"}
  data is set when the remote script has a JSON mode (status, monitor, logs, services
  list/status, update check, backup create); output is the text otherwise. With
  --dry-run every host is "would_run" and output says exactly what would run.

Environment: HOSTPILOT_PROGRESS=1 progress lines on stderr even without a terminal,
  HOSTPILOT_VERBOSE=1 the full ssh/scp command lines in --dry-run plans,
  HOSTPILOT_ACTOR / HOSTPILOT_ACTOR_CLIENT recorded in the audit log (actor=, client=),
  HOSTPILOT_CONFIG_DIR, HOSTPILOT_<SETTING>, NO_COLOR.

Examples:
  hostpilot status
  hostpilot status --deep -t tag:prod
  hostpilot monitor disk -t linux --json
  hostpilot update apply -t web01,web02 --yes
  hostpilot run -t tag:web -- systemctl is-active nginx
  hostpilot backup create -t db01

Config: $(config_find_dir)
EOF
}

cli_help() {
    case ${1:-} in
        init) cat <<'EOF'
Usage: hostpilot init [-c DIR]

Create the configuration directory with hostpilot.conf and hosts.conf copied from the
examples. Existing files are never overwritten.

Config directory search order:
  1. -c/--config DIR
  2. $HOSTPILOT_CONFIG_DIR
  3. config/ next to the hostpilot script, if it contains hostpilot.conf or hosts.conf
  4. ${XDG_CONFIG_HOME:-~/.config}/hostpilot
EOF
            ;;
        hosts) cat <<'EOF'
Usage:
  hostpilot hosts [list] [-t EXPR] [--json] show the inventory (only the hosts EXPR selects)
  hostpilot hosts check                    validate hosts.conf and hostpilot.conf
  hostpilot hosts add NAME ADDRESS OS [--user USER] [--port PORT] [--tags a,b]
  hostpilot hosts remove NAME

The inventory (hosts.conf) has one host per line:
  name | address | os | user | port | tags
user, port and tags are optional; os is linux or windows.

Examples:
  hostpilot hosts add web01 192.168.56.10 linux --tags web,prod
  hostpilot hosts add dc01 192.168.56.30 windows --user Administrator
  hostpilot hosts remove web01
EOF
            ;;
        status) cat <<'EOF'
Usage: hostpilot status [-t EXPR] [--deep] [--json]

Without --deep: checks, in parallel, that the SSH port of every host answers (TCP).
With --deep: logs in and shows a health dashboard (CPU, memory, worst disk, uptime,
pending reboot, failed services).
Default targets: all hosts.

Examples:
  hostpilot status
  hostpilot status --deep -t linux
  hostpilot status --json | jq '.[] | select(.ok == false) | .host'
EOF
            ;;
        monitor) cat <<'EOF'
Usage: hostpilot monitor TYPE [-t EXPR] [--json]

TYPE:
  cpu       usage over ~1 second, load average, cores
  memory    total / used / available, swap or pagefile
  disk      usage of every real filesystem
  sysinfo   hostname, OS, kernel/build, uptime, CPU model, IP addresses
  health    one-line health summary
Default targets: all hosts.

Examples:
  hostpilot monitor cpu
  hostpilot monitor disk -t tag:db --json
EOF
            ;;
        logs) cat <<'EOF'
Usage: hostpilot logs [-t EXPR] [-n LINES] [--errors] [--json]

Show the most recent system log entries (journal / syslog on Linux, System and
Application event logs on Windows).
  -n, --lines N   number of entries per host (default: LOG_LINES from hostpilot.conf)
  --errors        only errors and worse
  --json          per host data: {"source","levels","entries":[{"time","level","unit","message"}]}
(In this command -n means --lines; use --dry-run for a dry run.)
Default targets: all hosts.

Examples:
  hostpilot logs -t web01 -n 50
  hostpilot logs -t linux --errors
EOF
            ;;
        services) cat <<'EOF'
Usage: hostpilot services ACTION [NAME] [-t EXPR] [--json]

ACTION:
  list              services and their state
  status NAME       state of one service
  start NAME        start a service        (asks for confirmation)
  stop NAME         stop a service         (asks for confirmation)
  restart NAME      restart a service      (asks for confirmation)
list/status default to all hosts; start/stop/restart need -t.
--json data: list {"manager","running","failed","services":[{"name","state","description"}]},
status {"name","active","enabled","description"}; start/stop/restart report text.
On Linux, non-root users need passwordless sudo for start/stop/restart.

Examples:
  hostpilot services list -t web01
  hostpilot services restart nginx -t tag:web --yes
  hostpilot services status Spooler -t windows
EOF
            ;;
        update) cat <<'EOF'
Usage: hostpilot update check|apply -t EXPR [--reboot | --reboot-if-required] [--json]

  check     list pending updates, changes nothing (default targets: all)
  apply     install all pending updates non-interactively (needs -t, asks to confirm)
  --reboot  with apply: reboot each host after a successful update
  --reboot-if-required
            with apply: reboot only the hosts whose update reports that a reboot is
            required (the "Reboot required: yes" line); the others keep running
            --json elements of apply get "reboot_required" (true/false/null) and "rebooted"
  --json    check: per host data {"manager","pending","security","reboot_required",
            "packages":[{"name","current","available","security"}]}
Linux: apt, dnf, yum, zypper and pacman are supported. Windows: PSWindowsUpdate if
installed, otherwise the built-in Windows Update Agent API. Hosts never reboot unless
--reboot or --reboot-if-required is given.

Examples:
  hostpilot update check
  hostpilot update apply -t tag:staging --yes
  hostpilot update apply -t web01 --reboot
  hostpilot update apply -t tag:prod --reboot-if-required --yes
EOF
            ;;
        reboot | shutdown) cat <<EOF
Usage: hostpilot ${1} -t EXPR [--yes] [--json]

${1^} the selected hosts. Always asks for confirmation unless --yes is given; refuses
to run without a terminal unless --yes is given. Use --dry-run to preview.

Examples:
  hostpilot ${1} -t web01
  hostpilot ${1} -t tag:lab --yes
EOF
            ;;
        run) cat <<'EOF'
Usage: hostpilot run -t EXPR [--sudo] [--json] -- 'SCRIPT'
       hostpilot run -t EXPR [--sudo] [--json] -- PROGRAM ARG...

Run a command on each selected host and show the output per host.
Linux hosts run it with bash as the SSH user (--sudo: as root through 'sudo -n').
Windows hosts run it with PowerShell. Put the command after '--'.

  One argument after '--' is a script: pipes, ';', '&&', variables and quotes in it
  are interpreted on the remote host.
  Several arguments run ONE program; every argument is passed literally, exactly as
  your local shell split it (a '|' or ';' inside an argument is just text).

Examples:
  hostpilot run -t linux -- uptime
  hostpilot run -t tag:web --sudo -- 'systemctl reload nginx && echo reloaded'
  hostpilot run -t linux -- grep -c 'a|b' /etc/hosts
  hostpilot run -t windows -- 'Get-Service sshd | Select-Object Status,Name'
EOF
            ;;
        backup) cat <<'EOF'
Usage:
  hostpilot backup create  -t EXPR [--paths "P1 P2"]   back up hosts (into DATA_DIR/backups)
  hostpilot backup list    [-t EXPR]                   list local backups
  hostpilot backup verify  [ID...]                     check SHA-256 + gzip integrity
  hostpilot backup restore ID [--target HOST] [--to DIR]
  hostpilot backup delete  ID...
  hostpilot backup prune   [-t EXPR] [--keep N]        keep only the newest N per host
Every subcommand accepts --json (restore prints one object, the others an array).

ID is a backup id from 'backup list' (web01_20260120-151000), a file path, or
HOST:latest (a bare host name also means its newest backup, except for delete). Linux backups stream a tar.gz over SSH (from an LVM snapshot when
possible, see LVM_SNAPSHOT); Windows backups use the built-in tar.exe and scp.
Paths come from LINUX_BACKUP_PATHS / WINDOWS_BACKUP_PATHS unless --paths is given
(Windows: separate paths with ';').

restore writes to / (C:\ on Windows) by default and asks twice. Restoring into a
staging directory with --to is safer and recommended; --target restores onto
another host with the same OS.

Examples:
  hostpilot backup create -t tag:prod
  hostpilot backup restore web01:latest --to /root/restore
  hostpilot backup prune --keep 3 --yes
EOF
            ;;
        history | logs-local) cat <<'EOF'
Usage: hostpilot history [-n N] [--raw] [--json]

Show the last N (default 20) entries of the audit log as a table: when, who, what,
on which hosts, the result and the exit code. Actions run with HOSTPILOT_ACTOR set
(e.g. by the MCP server) show an ACTOR column.
  --raw   print the audit lines unchanged (for grep / scripts), with the run log path
  --json  array of {"time","user","actor","client","action","targets":[],"result",
          "ok","failed","unreachable","rc","log"}
EOF
            ;;
        version) printf 'Usage: hostpilot version\n' ;;
        tui) printf 'Usage: hostpilot [tui]\n\nStart the interactive menu (needs dialog or whiptail).\n' ;;
        '' | help) cli_help_main ;;
        *) err "no help for unknown command '$1'"; return 2 ;;
    esac
}

# ------------------------------------------------------------------ helpers

_cli_usage() {
    err "$1"
    printf "Run 'hostpilot %s--help' for usage.\n" "${2:+$2 }" >&2
    exit 2
}

# Load config + inventory (+ secrets) or exit 2.
cli_load() {
    local e
    config_load || exit 2
    if ! inventory_load "$HP_HOSTS_FILE"; then
        for e in "${INV_ERRORS[@]}"; do err "$e"; done
        if [[ ! -f $HP_HOSTS_FILE ]]; then
            exit 2
        fi
        err "fix $HP_HOSTS_FILE (see 'hostpilot hosts check')"
        exit 2
    fi
    config_load_secrets || exit 2
}

# Resolve -t into TARGETS. cli_targets DEFAULT_ALL(0|1) COMMAND
cli_targets() {
    local default_all=$1 cmd=$2
    if [[ -z $O_TARGETS ]]; then
        if ((default_all)); then
            O_TARGETS=all
        else
            _cli_usage "'$cmd' needs target hosts: -t EXPR (e.g. -t web01, -t linux, -t tag:prod, -t all)" "$cmd"
        fi
    fi
    if ((${#HOST_NAMES[@]} == 0)); then
        err "No hosts yet: hostpilot hosts add NAME ADDRESS linux|windows  (inventory: $HP_HOSTS_FILE)"
        exit 2
    fi
    resolve_targets "$O_TARGETS" || exit 2
}

# Check local tools needed to talk to TARGETS.
cli_deps_remote() {
    local h need_win=0
    for h in "${TARGETS[@]}"; do
        [[ ${HOST_OS[$h]} == windows ]] && need_win=1
    done
    hp_require_deps ssh || exit 1
    if ((need_win)); then
        hp_require_deps iconv base64 || exit 1
        if [[ -n $HP_WIN_PASSWORD ]]; then hp_require_deps sshpass || exit 1; fi
    fi
}

# Local tools for backups: gzip and a SHA-256 tool (sha256sum, shasum or openssl).
cli_deps_backup() {
    hp_require_deps gzip || exit 1
    hp_have_sha256 || { hp_require_deps sha256; exit 1; }
}

# Reject options that make no sense for the command.
cli_check_opts() {
    local cmd=$1 allowed=" $2 " o
    for o in "${O_USED[@]}"; do
        if [[ $allowed != *" $o "* ]]; then
            _cli_usage "option $o is not valid for '$cmd'" "$cmd"
        fi
    done
}

# cli_hosts_list [HOST...]  (default: the whole inventory)
cli_hosts_list() {
    local h
    local -a names=("${HOST_NAMES[@]}")
    (($#)) && names=("$@")
    if [[ $HP_JSON -eq 1 ]]; then
        local first=1
        printf '['
        for h in "${names[@]}"; do
            ((first)) || printf ','
            first=0
            printf '{"name":%s,"address":%s,"os":%s,"user":%s,"port":%d,"tags":%s}' \
                "$(hp_json_str "$h")" "$(hp_json_str "${HOST_ADDR[$h]}")" "$(hp_json_str "${HOST_OS[$h]}")" \
                "$(hp_json_str "${HOST_USER[$h]}")" "${HOST_PORT[$h]}" "$(hp_json_str "${HOST_TAGS[$h]}")"
        done
        printf ']\n'
        return 0
    fi
    if ((${#HOST_NAMES[@]} == 0)); then
        msg "No hosts in $HP_HOSTS_FILE. Add one with: hostpilot hosts add NAME ADDRESS linux|windows"
        return 0
    fi
    local wu=4
    _name_addr_widths "${names[@]}"
    for h in "${names[@]}"; do ((${#HOST_USER[$h]} > wu)) && wu=${#HOST_USER[$h]}; done
    printf '%-*s  %-*s  %-8s %-*s  %-6s %s\n' "$_W_NAME" NAME "$_W_ADDR" ADDRESS OS "$wu" USER PORT TAGS
    for h in "${names[@]}"; do
        printf '%-*s  %-*s  %-8s %-*s  %-6s %s\n' "$_W_NAME" "$h" "$_W_ADDR" "${HOST_ADDR[$h]}" "${HOST_OS[$h]}" \
            "$wu" "${HOST_USER[$h]}" "${HOST_PORT[$h]}" "${HOST_TAGS[$h]:--}"
    done
    printf '\n%s  (%s)\n' "$(inventory_summary)" "$HP_HOSTS_FILE"
}

cli_hosts_check() {
    local rc=0 e
    config_set_paths
    msg "Config dir: $HP_CONFIG_DIR"
    if [[ -f $HP_CONF_FILE ]]; then
        if config_load; then
            ok "$HP_CONF_FILE"
        else
            rc=2
        fi
    else
        config_load >/dev/null 2>&1
        msg "    $HP_CONF_FILE not found, using defaults"
    fi
    if inventory_load "$HP_HOSTS_FILE"; then
        ok "$HP_HOSTS_FILE: $(inventory_summary)"
    else
        for e in "${INV_ERRORS[@]}"; do err "$HP_HOSTS_FILE: $e"; done
        rc=2
    fi
    for e in "${INV_WARNINGS[@]}"; do warn "$e"; done
    if [[ -n ${CFG[SSH_KEY]} && ! -r ${CFG[SSH_KEY]} ]]; then rc=2; fi
    if [[ -f $HP_SECRETS_FILE ]]; then
        config_load_secrets || rc=2
    fi
    if ((rc == 0)); then ok "configuration is valid"; fi
    return "$rc"
}

# ------------------------------------------------------------------ main

cli_main() {
    local cmd='' sub='' a
    local -a pos=()
    O_TARGETS='' O_DEEP=0 O_LINES='' O_ERRORS=0 O_REBOOT=0 O_SUDO=0 O_PATHS='' O_KEEP=''
    O_TO='' O_RTARGET='' O_USER='' O_PORT='' O_TAGS='' O_HELP=0 O_NOCOLOR=0 O_RAW=0 O_USED=()
    HP_CMDLINE=$(hp_shquote_args "$@")

    _need_val() { [[ $# -ge 2 && -n $2 ]] || _cli_usage "option $1 needs a value" "$cmd"; }

    while (($#)); do
        a=$1
        case $a in
            --) shift; pos+=("$@"); break ;;
            -c | --config) _need_val "$@"; HP_CONFIG_OVERRIDE=$2; shift ;;
            --config=*) HP_CONFIG_OVERRIDE=${a#*=} ;;
            -y | --yes) ASSUME_YES=1 ;;
            --dry-run) DRY_RUN=1 ;;
            -n)
                if [[ $cmd == logs || $cmd == history || $cmd == logs-local ]]; then
                    _need_val "$@"; O_LINES=$2; O_USED+=(--lines); shift
                else
                    DRY_RUN=1
                fi ;;
            --lines) _need_val "$@"; O_LINES=$2; O_USED+=(--lines); shift ;;
            --lines=*) O_LINES=${a#*=}; O_USED+=(--lines) ;;
            -q | --quiet) QUIET=1 ;;
            --no-color) O_NOCOLOR=1 ;;
            -j | --parallel)
                _need_val "$@"
                if ! hp_is_int "$2" || (($2 < 1)); then _cli_usage "--parallel needs a positive number" "$cmd"; fi
                HP_PARALLEL_OVERRIDE=$2; shift ;;
            -t | --targets | --target)
                _need_val "$@"
                if [[ $cmd == backup && ${pos[0]:-} == restore ]]; then O_RTARGET=$2; O_USED+=(--target)
                else O_TARGETS=$2; O_USED+=(-t); fi
                shift ;;
            --targets=* | --target=*)
                if [[ $cmd == backup && ${pos[0]:-} == restore ]]; then O_RTARGET=${a#*=}; O_USED+=(--target)
                else O_TARGETS=${a#*=}; O_USED+=(-t); fi ;;
            --deep) O_DEEP=1; O_USED+=(--deep) ;;
            --json) HP_JSON=1; O_USED+=(--json) ;;
            --errors) O_ERRORS=1; O_USED+=(--errors) ;;
            --reboot) [[ $O_REBOOT -eq 2 ]] && _cli_usage "use --reboot or --reboot-if-required, not both" "$cmd"
                O_REBOOT=1; O_USED+=(--reboot) ;;
            --reboot-if-required) [[ $O_REBOOT -eq 1 ]] && _cli_usage "use --reboot or --reboot-if-required, not both" "$cmd"
                O_REBOOT=2; O_USED+=(--reboot-if-required) ;;
            --sudo) O_SUDO=1; O_USED+=(--sudo) ;;
            --paths) _need_val "$@"; O_PATHS=$2; O_USED+=(--paths); shift ;;
            --keep) _need_val "$@"; O_KEEP=$2; O_USED+=(--keep); shift ;;
            --to) _need_val "$@"; O_TO=$2; O_USED+=(--to); shift ;;
            --user) _need_val "$@"; O_USER=$2; O_USED+=(--user); shift ;;
            --port) _need_val "$@"; O_PORT=$2; O_USED+=(--port); shift ;;
            --tags) _need_val "$@"; O_TAGS=$2; O_USED+=(--tags); shift ;;
            --raw) O_RAW=1; O_USED+=(--raw) ;;
            -h | --help) O_HELP=1 ;;
            -V | --version) [[ -z $cmd ]] && cmd=version ;;
            -?*) _cli_usage "unknown option '$a'" "$cmd" ;;
            *)
                if [[ -z $cmd ]]; then cmd=$a; else pos+=("$a"); fi ;;
        esac
        shift
    done
    unset -f _need_val

    hp_color_init "$O_NOCOLOR"
    if ((O_HELP)); then
        cli_help "$cmd"
        return
    fi

    case $cmd in
        '' | tui)
            cli_check_opts tui ''
            ((${#pos[@]} == 0)) || _cli_usage "unexpected argument '${pos[0]}'"
            config_load || exit 2
            config_load_secrets || exit 2
            tui_main
            return ;;
        help)
            cli_check_opts help ''
            cli_help "${pos[0]:-}"; return ;;
        version)
            cli_check_opts version ''
            ((${#pos[@]} == 0)) || _cli_usage "unexpected argument '${pos[0]}'" version
            printf 'hostpilot %s\n' "$HP_VERSION"; return 0 ;;
        init)
            cli_check_opts init ''
            config_defaults
            config_set_paths
            # DATA_DIR: $HOSTPILOT_DATA_DIR, else an existing hostpilot.conf, else the default
            if [[ -n ${HOSTPILOT_DATA_DIR:-} ]]; then
                CFG[DATA_DIR]=$HOSTPILOT_DATA_DIR
            elif [[ -f $HP_CONF_FILE ]]; then
                config_parse_file "$HP_CONF_FILE" >/dev/null 2>&1
            fi
            [[ -n ${CFG[DATA_DIR]} ]] || CFG[DATA_DIR]="${XDG_DATA_HOME:-$HOME/.local/share}/hostpilot"
            CFG[DATA_DIR]=${CFG[DATA_DIR]/#\~/$HOME}
            config_init
            return ;;
        history | logs-local)
            cli_check_opts history '--lines --raw --json'
            config_load || exit 2
            [[ -z $O_LINES ]] && O_LINES=20
            hp_is_int "$O_LINES" || _cli_usage "-n needs a number" history
            log_history "$O_LINES" "$O_RAW"
            return ;;
        hosts)
            sub=${pos[0]:-list}
            case $sub in
                list)
                    cli_check_opts hosts '--json -t'
                    cli_load
                    if [[ -n $O_TARGETS ]]; then
                        resolve_targets "$O_TARGETS" || exit 2
                        cli_hosts_list "${TARGETS[@]}"
                    else
                        cli_hosts_list
                    fi ;;
                check)
                    cli_check_opts hosts ''
                    cli_hosts_check ;;
                add)
                    cli_check_opts hosts '--user --port --tags'
                    ((${#pos[@]} == 4)) || _cli_usage "usage: hostpilot hosts add NAME ADDRESS OS [--user U] [--port P] [--tags a,b]" hosts
                    config_load || exit 2
                    inventory_add "${pos[1]}" "${pos[2]}" "${pos[3]}" "$O_USER" "$O_PORT" "$O_TAGS" || return $?
                    [[ $DRY_RUN -eq 1 ]] || ok "added ${pos[1]} to $HP_HOSTS_FILE" ;;
                remove | rm)
                    cli_check_opts hosts ''
                    ((${#pos[@]} == 2)) || _cli_usage "usage: hostpilot hosts remove NAME" hosts
                    config_load || exit 2
                    inventory_load "$HP_HOSTS_FILE" >/dev/null 2>&1
                    host_exists "${pos[1]}" || { err "unknown host '${pos[1]}'"; return 1; }
                    if [[ $DRY_RUN -eq 1 ]]; then
                        inventory_remove "${pos[1]}"
                        return
                    fi
                    local crc
                    hp_confirm "Remove '${pos[1]}' (${HOST_ADDR[${pos[1]}]}) from the inventory?"
                    crc=$?
                    ((crc == 0)) || return $((crc == 2 ? 2 : 1))
                    inventory_remove "${pos[1]}" || return 1
                    ok "removed ${pos[1]}" ;;
                *) _cli_usage "unknown hosts subcommand '$sub' (list, check, add, remove)" hosts ;;
            esac
            return ;;
        status)
            cli_check_opts status '-t --deep --json'
            ((${#pos[@]} == 0)) || _cli_usage "unexpected argument '${pos[0]}'" status
            cli_load
            cli_targets 1 status
            ((O_DEEP)) && cli_deps_remote
            action_status "$O_DEEP" "${TARGETS[@]}"
            return ;;
        monitor)
            cli_check_opts monitor '-t --json'
            ((${#pos[@]} == 1)) || _cli_usage "usage: hostpilot monitor cpu|memory|disk|sysinfo|health [-t EXPR]" monitor
            case ${pos[0]} in
                cpu | memory | disk | sysinfo | health) ;;
                mem) pos[0]=memory ;;
                *) _cli_usage "unknown monitor type '${pos[0]}' (cpu, memory, disk, sysinfo, health)" monitor ;;
            esac
            cli_load
            cli_targets 1 monitor
            cli_deps_remote
            action_monitor "${pos[0]}" "${TARGETS[@]}"
            return ;;
        logs)
            cli_check_opts logs '-t --lines --errors --json'
            ((${#pos[@]} == 0)) || _cli_usage "unexpected argument '${pos[0]}'" logs
            cli_load
            [[ -z $O_LINES ]] && O_LINES=${CFG[LOG_LINES]}
            cli_targets 1 logs
            cli_deps_remote
            action_logs "$O_LINES" "$O_ERRORS" "${TARGETS[@]}"
            return ;;
        services)
            cli_check_opts services '-t --json'
            sub=${pos[0]:-}
            case $sub in
                list) ((${#pos[@]} == 1)) || _cli_usage "usage: hostpilot services list [-t EXPR]" services ;;
                status | start | stop | restart)
                    ((${#pos[@]} == 2)) || _cli_usage "usage: hostpilot services $sub NAME -t EXPR" services ;;
                *) _cli_usage "usage: hostpilot services list|status|start|stop|restart [NAME] -t EXPR" services ;;
            esac
            cli_load
            if [[ $sub == list || $sub == status ]]; then cli_targets 1 services; else cli_targets 0 services; fi
            cli_deps_remote
            if [[ $sub == list ]]; then
                action_services list "${TARGETS[@]}"
            else
                action_services "$sub" "${pos[1]}" "${TARGETS[@]}"
            fi
            return ;;
        update)
            cli_check_opts update '-t --reboot --reboot-if-required --json'
            sub=${pos[0]:-}
            [[ ($sub == check || $sub == apply) && ${#pos[@]} -eq 1 ]] || _cli_usage "usage: hostpilot update check|apply -t EXPR [--reboot]" update
            [[ $sub == check && $O_REBOOT -ne 0 ]] && _cli_usage "--reboot / --reboot-if-required only make sense with 'update apply'" update
            cli_load
            if [[ $sub == check ]]; then cli_targets 1 update; else cli_targets 0 update; fi
            cli_deps_remote
            action_update "$sub" "$O_REBOOT" "${TARGETS[@]}"
            return ;;
        reboot | shutdown | poweroff)
            [[ $cmd == poweroff ]] && cmd=shutdown
            cli_check_opts "$cmd" '-t --json'
            ((${#pos[@]} == 0)) || _cli_usage "unexpected argument '${pos[0]}'" "$cmd"
            cli_load
            cli_targets 0 "$cmd"
            cli_deps_remote
            action_power "$cmd" "${TARGETS[@]}"
            return ;;
        run)
            cli_check_opts run '-t --sudo --json'
            ((${#pos[@]} > 0)) || _cli_usage "usage: hostpilot run -t EXPR -- COMMAND" run
            cli_load
            cli_targets 0 run
            cli_deps_remote
            if ((${#pos[@]} == 1)); then
                action_run "$O_SUDO" "${pos[0]}" "${TARGETS[@]}"
            else
                # several words: one program and its literal arguments (never re-split)
                action_run_argv "$O_SUDO" "${#pos[@]}" "${pos[@]}" "${TARGETS[@]}"
            fi
            return ;;
        backup)
            sub=${pos[0]:-}
            case $sub in
                create)
                    cli_check_opts backup '-t --paths --json'
                    ((${#pos[@]} == 1)) || _cli_usage "usage: hostpilot backup create -t EXPR [--paths \"P1 P2\"]" backup
                    cli_load
                    cli_targets 0 backup
                    cli_deps_remote
                    cli_deps_backup
                    BK_PATHS_OVERRIDE=$O_PATHS
                    backup_create "${TARGETS[@]}" ;;
                list | ls)
                    cli_check_opts backup '-t --json'
                    cli_load
                    if [[ -n $O_TARGETS ]]; then
                        resolve_targets "$O_TARGETS" || exit 2
                        backup_list "${TARGETS[@]}"
                    else
                        backup_list
                    fi ;;
                verify)
                    cli_check_opts backup '--json'
                    config_load || exit 2
                    cli_deps_backup
                    backup_verify "${pos[@]:1}" ;;
                restore)
                    cli_check_opts backup '--target --to --json'
                    ((${#pos[@]} == 2)) || _cli_usage "usage: hostpilot backup restore ID [--target HOST] [--to DIR]" backup
                    cli_load
                    cli_deps_backup
                    hp_require_deps ssh || exit 1
                    if [[ -n $O_RTARGET ]]; then
                        resolve_targets "$O_RTARGET" || exit 2
                        ((${#TARGETS[@]} == 1)) || _cli_usage "restore goes to exactly one host (--target HOST)" backup
                        O_RTARGET=${TARGETS[0]}
                    fi
                    TARGETS=("${O_RTARGET:-x}")
                    [[ -n $O_RTARGET ]] && cli_deps_remote
                    backup_restore "${pos[1]}" "$O_RTARGET" "$O_TO" ;;
                delete | rm)
                    cli_check_opts backup '--json'
                    ((${#pos[@]} >= 2)) || _cli_usage "usage: hostpilot backup delete ID..." backup
                    config_load || exit 2
                    backup_delete "${pos[@]:1}" ;;
                prune)
                    cli_check_opts backup '-t --keep --json'
                    ((${#pos[@]} == 1)) || _cli_usage "usage: hostpilot backup prune [-t EXPR] [--keep N]" backup
                    cli_load
                    if [[ -n $O_KEEP ]] && { ! hp_is_int "$O_KEEP" || ((O_KEEP < 1)); }; then
                        _cli_usage "--keep needs a number >= 1" backup
                    fi
                    BK_KEEP_OVERRIDE=$O_KEEP
                    if [[ -n $O_TARGETS ]]; then
                        resolve_targets "$O_TARGETS" || exit 2
                        backup_prune "${TARGETS[@]}"
                    else
                        backup_prune
                    fi ;;
                *) _cli_usage "usage: hostpilot backup create|list|verify|restore|delete|prune" backup ;;
            esac
            return ;;
        *) _cli_usage "unknown command '$cmd'" ;;
    esac
}
