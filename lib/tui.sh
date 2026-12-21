# shellcheck shell=bash disable=SC2034  # globals are shared between the lib/*.sh files
# hostpilot - interactive terminal UI (dialog, falls back to whiptail).
#
# Only UI code lives here: every operation calls the same engine functions as the CLI
# (action_*, backup_*, inventory_*). Cancel / Esc always goes back one level.

TUI_BIN=''
TUI_BACKTITLE=''
TUI_H=24 TUI_W=80
TUI_SELECTED=()
declare -A TUI_REACH=()
TUI_PROBE_TIME=0
TUI_TMP=''
TUI_PW_ASKED=0

# ------------------------------------------------------------------ dialog wrappers

tui_size() {
    local l c
    l=$(tput lines 2>/dev/null) || l=24
    c=$(tput cols 2>/dev/null) || c=80
    hp_is_int "$l" || l=24
    hp_is_int "$c" || c=80
    TUI_H=$((l - 4)) TUI_W=$((c - 6))
    ((TUI_H < 15)) && TUI_H=15
    ((TUI_W < 60)) && TUI_W=60
    ((TUI_W > 160)) && TUI_W=160
    return 0
}

# Run dialog/whiptail; the selection (written to stderr by the tool) comes out on stdout.
_tui() {
    "$TUI_BIN" --backtitle "$TUI_BACKTITLE" "$@" 3>&1 1>&2 2>&3
}

_tui_cancel_label() {
    if [[ $TUI_BIN == dialog ]]; then printf '%s\n' --cancel-label "$1"; else printf '%s\n' --cancel-button "$1"; fi
}

# tui_menu TITLE TEXT TAG ITEM... -> prints the chosen tag; rc != 0 on Cancel/Esc
tui_menu() {
    local title=$1 text=$2 n
    shift 2
    tui_size
    n=$(($# / 2))
    local lines h w
    lines=$(printf '%b' "$text" | wc -l)
    ((n > TUI_H - 7 - lines)) && n=$((TUI_H - 7 - lines))
    ((n < 3)) && n=3
    h=$((n + 7 + lines))
    ((h > TUI_H)) && h=$TUI_H
    w=$((TUI_W < 90 ? TUI_W : 90))
    local -a cl
    mapfile -t cl < <(_tui_cancel_label Back)
    _tui --title " $title " "${cl[@]}" --menu "$text" "$h" "$w" "$n" "$@"
}

# Rows TEXT (with \n escapes) needs in a box of WIDTH columns (lines are wrapped).
_tui_text_rows() {
    local text=$1 inner=$(($2 - 4)) line rows=0
    ((inner < 10)) && inner=10
    while IFS= read -r line; do
        rows=$((rows + 1 + (${#line} > 0 ? (${#line} - 1) / inner : 0)))
    done < <(printf '%b\n' "$text")
    printf '%d' "$rows"
}

# Height for a box with TEXT plus EXTRA rows of frame/buttons/fields, at most the screen.
_tui_box_h() {
    local h
    h=$(($(_tui_text_rows "$1" "$2") + $3))
    ((h > TUI_H)) && h=$TUI_H
    printf '%d' "$h"
}

tui_msg() {
    local w
    tui_size
    w=$((TUI_W < 76 ? TUI_W : 76))
    _tui --title " ${1} " --msgbox "$2" "$(_tui_box_h "$2" "$w" 6)" "$w" >/dev/null
    return 0
}

# Yes/No with No as default. rc 0 = yes.
tui_yesno() {
    local w
    tui_size
    w=$((TUI_W < 76 ? TUI_W : 76))
    _tui --title " ${1} " --defaultno --yesno "$2" "$(_tui_box_h "$2" "$w" 6)" "$w" >/dev/null
}

# tui_input TITLE TEXT [DEFAULT] -> prints the value; rc != 0 on cancel
tui_input() {
    tui_size
    _tui --title " ${1} " --inputbox "$2" "$(_tui_box_h "$2" 70 7)" 70 "${3:-}"
}

tui_password() {
    tui_size
    _tui --title " ${1} " --passwordbox "$2" "$(_tui_box_h "$2" 70 7)" 70
}

tui_info() {
    _tui --title " ${1} " --infobox "$2" 6 60 >/dev/null
    return 0
}

tui_textbox() {
    local title=$1 file=$2 rows cols h w
    tui_size
    # Fit the box to the text (short results get a small box), at most the screen.
    read -r rows cols < <(awk '{ if (length($0) > m) m = length($0) } END { print NR, m + 0 }' "$file")
    h=$((rows + 4))
    w=$((cols + 6))
    ((w < ${#title} + 12)) && w=$((${#title} + 12))
    ((h < 10)) && h=10
    ((w < 50)) && w=50
    ((h > TUI_H)) && h=$TUI_H
    ((w > TUI_W)) && w=$TUI_W
    if [[ $TUI_BIN == dialog ]]; then
        _tui --title " $title " --exit-label Back --textbox "$file" "$h" "$w" >/dev/null
    else
        # whiptail's text box only leaves through its button: say how to get there.
        # It also needs a few more rows than dialog for its padding and button.
        h=$((rows + 7))
        ((h < 10)) && h=10
        ((h > TUI_H)) && h=$TUI_H
        ((w < ${#title} + 40)) && w=$((${#title} + 40))
        ((w > TUI_W)) && w=$TUI_W
        _tui --title " $title  (Tab, then Enter to go back) " --scrolltext --textbox "$file" "$h" "$w" >/dev/null
    fi
    return 0
}

# Size of a checklist/radiolist for N items with lines of up to WIDTH chars:
# sets _L_H (box height), _L_W (box width) and _L_N (visible list rows).
_tui_list_size() {
    local n=$1 width=$2
    tui_size
    _L_N=$n
    ((_L_N > TUI_H - 7)) && _L_N=$((TUI_H - 7))
    ((_L_N < 1)) && _L_N=1
    _L_H=$((_L_N + 7))
    _L_W=$((width + 16))
    ((_L_W < 50)) && _L_W=50
    ((_L_W > TUI_W)) && _L_W=$TUI_W
    return 0
}

# checklist/radiolist with consistent buttons: tui_list --checklist|--radiolist TITLE TEXT ITEMS...
tui_list() {
    local kind=$1 title=$2 text=$3 i maxw=0 len
    shift 3
    for ((i = 1; i <= $#; i += 3)); do
        len=$((${#1} + ${#2}))
        set -- "${@:4}" "$1" "$2" "$3"
        ((len > maxw)) && maxw=$len
    done
    _tui_list_size $(($# / 3)) "$maxw"
    local -a cl
    mapfile -t cl < <(_tui_cancel_label Back)
    [[ $kind == --checklist ]] && cl+=(--separate-output)
    _tui --title " $title " "${cl[@]}" "$kind" "$text" "$_L_H" "$_L_W" "$_L_N" "$@"
}

# Show the output of a command (stdout+stderr) in a textbox.
tui_show_cmd() {
    local title=$1 f
    shift
    f="$TUI_TMP/show.txt"
    "$@" >"$f" 2>&1
    [[ -s $f ]] || printf '(no output)\n' >"$f"
    tui_textbox "$title" "$f"
}

# Run an engine function with a progress gauge, then show its report.
# tui_run TITLE FUNCTION ARGS...  (confirmations must already have been asked)
tui_run() {
    local title=$1 out rcf rc
    shift
    out="$TUI_TMP/result.txt"
    rcf="$TUI_TMP/result.rc"
    : >"$out"
    printf '1\n' >"$rcf"
    tui_size
    {
        ASSUME_YES=1 HP_PROGRESS_FD=3 "$@" >"$out" 2>&1
        printf '%d\n' "$?" >"$rcf"
    } 3>&1 | _tui --title " $title " --gauge "Working..." 8 "$((TUI_W < 70 ? TUI_W : 70))" 0 >/dev/null
    rc=$(cat "$rcf" 2>/dev/null)
    hp_is_int "$rc" || rc=1
    {
        printf '\n'
        case $rc in
            0) printf 'Result: success\n' ;;
            1) printf 'Result: some hosts FAILED or were unreachable (exit 1)\n' ;;
            2) printf 'Result: invalid request (exit 2)\n' ;;
            3) printf 'Result: no host was reachable (exit 3)\n' ;;
            *) printf 'Result: exit %d\n' "$rc" ;;
        esac
    } >>"$out"
    tui_textbox "$title" "$out"
    return "$rc"
}

# ------------------------------------------------------------------ host selection

# Probe reachability (cached for 60 s).
tui_probe() {
    local now h
    now=$(hp_epoch)
    if ((now - TUI_PROBE_TIME < 60 && ${#TUI_REACH[@]} == ${#HOST_NAMES[@]})) && [[ ${1:-} != force ]]; then
        return 0
    fi
    tui_info "Please wait" "Checking ${#HOST_NAMES[@]} host(s)..."
    probe_hosts "${HOST_NAMES[@]}"
    TUI_REACH=()
    for h in "${HOST_NAMES[@]}"; do TUI_REACH[$h]=${REACH[$h]:-0}; done
    TUI_PROBE_TIME=$now
}

# Keep only hosts matching OS filter (any|linux|windows) from TARGETS into TUI_SELECTED.
_tui_filter_os() {
    local os=$1 h
    TUI_SELECTED=()
    for h in "${TARGETS[@]}"; do
        [[ $os == any || ${HOST_OS[$h]} == "$os" ]] && TUI_SELECTED+=("$h")
    done
}

# tui_pick_hosts TITLE [OS_FILTER]  -> fills TUI_SELECTED; rc != 0 when cancelled / empty
tui_pick_hosts() {
    local title=$1 os=${2:-any} choice tag h state n_lin n_win
    local -a items tags
    TUI_SELECTED=()
    if ((${#HOST_NAMES[@]} == 0)); then
        tui_msg "$title" "The inventory is empty.\n\nAdd hosts in Inventory > Add host."
        return 1
    fi
    _tui_pick_hosts "$@" || return 1
    tui_maybe_ask_password "${TUI_SELECTED[@]}"
    return 0
}

# "2 hosts: ubuntu, rocky" (cut to about MAX characters)
_tui_members() {
    local max=$1 list
    shift
    list=$(hp_join ', ' "$@")
    ((${#list} > max)) && list="${list:0:max-3}..."
    printf '%s: %s' "$(hp_plural $# host)" "$list"
}

_tui_pick_hosts() {
    local title=$1 os=${2:-any} choice tag h state n_lin n_win
    local -a items tags
    inventory_counts
    n_lin=$INV_COUNT_LINUX n_win=$INV_COUNT_WINDOWS
    while true; do
        items=()
        if [[ $os == any ]]; then
            items+=(all "All hosts (${#HOST_NAMES[@]})")
            ((n_lin)) && items+=(linux "All Linux hosts ($n_lin)")
            ((n_win)) && items+=(windows "All Windows hosts ($n_win)")
        elif [[ $os == linux ]]; then
            ((n_lin)) || { tui_msg "$title" "There are no Linux hosts in the inventory."; return 1; }
            items+=(linux "All Linux hosts ($n_lin)")
        else
            ((n_win)) || { tui_msg "$title" "There are no Windows hosts in the inventory."; return 1; }
            items+=(windows "All Windows hosts ($n_win)")
        fi
        mapfile -t tags < <(inventory_tags)
        ((${#tags[@]})) && items+=(tag "By tag...")
        items+=(pick "Choose hosts one by one...")
        choice=$(tui_menu "$title" "Which hosts?" "${items[@]}") || return 1
        case $choice in
            all | linux | windows)
                resolve_targets "$choice" 2>/dev/null || continue
                _tui_filter_os "$os" ;;
            tag)
                items=()
                for tag in "${tags[@]}"; do
                    resolve_targets "tag:$tag" 2>/dev/null || continue
                    _tui_filter_os "$os"
                    ((${#TUI_SELECTED[@]})) || continue
                    items+=("$tag" "$(_tui_members 50 "${TUI_SELECTED[@]}")")
                done
                TUI_SELECTED=()
                if ((${#items[@]} == 0)); then
                    tui_msg "$title" "No $os host has a tag."
                    continue
                fi
                tag=$(tui_menu "$title" "Select a tag:" "${items[@]}") || continue
                resolve_targets "tag:$tag" 2>/dev/null || continue
                _tui_filter_os "$os"
                if ((${#TUI_SELECTED[@]} == 0)); then
                    tui_msg "$title" "No $os host has tag '$tag'."
                    continue
                fi ;;
            pick)
                tui_probe
                items=()
                _name_addr_widths "${HOST_NAMES[@]}"
                for h in "${HOST_NAMES[@]}"; do
                    [[ $os == any || ${HOST_OS[$h]} == "$os" ]] || continue
                    if [[ ${TUI_REACH[$h]} == 1 ]]; then state=online; else state=OFFLINE; fi
                    items+=("$h" "$(printf '%-*s  %-8s %s' "$_W_ADDR" "${HOST_ADDR[$h]}" "${HOST_OS[$h]}" "$state")" off)
                done
                local sel
                sel=$(tui_list --checklist "$title" "Space selects, Enter confirms:" "${items[@]}") || continue
                mapfile -t TUI_SELECTED < <(printf '%s\n' "$sel" | sed 's/^"//; s/"$//' | grep -v '^$')
                if ((${#TUI_SELECTED[@]} == 0)); then
                    tui_msg "$title" "No host selected."
                    continue
                fi ;;
            *) continue ;;
        esac
        ((${#TUI_SELECTED[@]})) && return 0
    done
}

# Pick exactly one host (radiolist). tui_pick_one TITLE OS_FILTER [DEFAULT] -> prints name
tui_pick_one() {
    local title=$1 os=${2:-any} def=${3:-} h st
    local -a items=()
    _name_addr_widths "${HOST_NAMES[@]}"
    for h in "${HOST_NAMES[@]}"; do
        [[ $os == any || ${HOST_OS[$h]} == "$os" ]] || continue
        st=off
        [[ $h == "$def" ]] && st=on
        items+=("$h" "$(printf '%-*s  %s' "$_W_ADDR" "${HOST_ADDR[$h]}" "${HOST_OS[$h]}")" "$st")
    done
    ((${#items[@]})) || { tui_msg "$title" "No suitable host in the inventory."; return 1; }
    tui_list --radiolist "$title" "Select the host:" "${items[@]}"
}

# Once per session: when Windows hosts are about to be used, no password is set and sshpass
# is installed, offer to enter the Windows password (memory only). Empty = use SSH keys.
tui_maybe_ask_password() {
    local h has_win=0 pw
    ((TUI_PW_ASKED)) && return 0
    [[ -z $HP_WIN_PASSWORD ]] || return 0
    for h in "$@"; do [[ ${HOST_OS[$h]} == windows ]] && { has_win=1; break; }; done
    ((has_win)) || return 0
    hp_have sshpass || return 0
    TUI_PW_ASKED=1
    pw=$(tui_password "Windows password" "Windows hosts selected.\n\nIf they log in with a password, enter it here (kept in memory for this session only).\nLeave it empty to use SSH keys.") || return 0
    [[ -n $pw ]] && HP_WIN_PASSWORD=$pw
    return 0
}

_tui_host_list() {
    local h out=''
    for h in "$@"; do out+="  $h (${HOST_ADDR[$h]}, ${HOST_OS[$h]})\n"; done
    printf '%s' "$out"
}

# ------------------------------------------------------------------ screens

tui_dashboard() {
    if ((${#HOST_NAMES[@]} == 0)); then
        tui_msg Dashboard "The inventory is empty."
        return 0
    fi
    tui_maybe_ask_password "${HOST_NAMES[@]}"
    tui_run "Dashboard - health of all hosts" action_status 1 "${HOST_NAMES[@]}"
}

tui_monitoring() {
    local c
    while true; do
        c=$(tui_menu Monitoring "What do you want to look at?" \
            status "Online / offline (quick)" \
            health "Health summary" \
            cpu "CPU usage and load" \
            memory "Memory usage" \
            disk "Disk usage" \
            sysinfo "System information") || return 0
        tui_pick_hosts "Monitoring: $c" || continue
        if [[ $c == status ]]; then
            tui_run "Status" action_status 0 "${TUI_SELECTED[@]}"
        else
            tui_run "Monitoring: $c" action_monitor "$c" "${TUI_SELECTED[@]}"
        fi
    done
}

tui_power() {
    local c
    while true; do
        c=$(tui_menu Power "Reboot or shut down hosts:" \
            reboot "Reboot" \
            shutdown "Shut down (power off)") || return 0
        tui_pick_hosts "Power: $c" || continue
        tui_yesno "Confirm $c" "${c^^} these $(hp_plural ${#TUI_SELECTED[@]} host)?\n\n$(_tui_host_list "${TUI_SELECTED[@]}")" || continue
        tui_run "Power: $c" action_power "$c" "${TUI_SELECTED[@]}"
    done
}

tui_updates() {
    local c reboot=0
    while true; do
        c=$(tui_menu Updates "System updates:" \
            check "Check for pending updates (no changes)" \
            apply "Install all updates" \
            apply-reboot "Install all updates and reboot") || return 0
        tui_pick_hosts "Updates" || continue
        if [[ $c == check ]]; then
            tui_run "Updates: check" action_update check 0 "${TUI_SELECTED[@]}"
            continue
        fi
        reboot=0
        [[ $c == apply-reboot ]] && reboot=1
        tui_yesno "Confirm updates" "Install ALL pending updates$( ((reboot)) && printf ' and REBOOT') on $(hp_plural ${#TUI_SELECTED[@]} host)?\n\n$(_tui_host_list "${TUI_SELECTED[@]}")" || continue
        tui_run "Updates: install" action_update apply "$reboot" "${TUI_SELECTED[@]}"
    done
}

tui_services() {
    local c name=''
    while true; do
        c=$(tui_menu Services "Manage services:" \
            list "List services" \
            status "Status of a service" \
            start "Start a service" \
            stop "Stop a service" \
            restart "Restart a service") || return 0
        if [[ $c != list ]]; then
            name=$(tui_input "Service" "Service name (e.g. nginx, sshd, Spooler):" "$name") || continue
            name=$(hp_trim "$name")
            [[ -n $name ]] || continue
        fi
        tui_pick_hosts "Services: $c" || continue
        if [[ $c == list ]]; then
            tui_run "Services" action_services list "${TUI_SELECTED[@]}"
            continue
        fi
        if [[ $c != status ]]; then
            tui_yesno "Confirm" "${c^} service '$name' on $(hp_plural ${#TUI_SELECTED[@]} host)?\n\n$(_tui_host_list "${TUI_SELECTED[@]}")" || continue
        fi
        tui_run "Services: $c $name" action_services "$c" "$name" "${TUI_SELECTED[@]}"
    done
}

tui_run_command() {
    local cmd h sudo=0 nonroot=0 has_win=0
    tui_pick_hosts "Run a command" || return 0
    for h in "${TUI_SELECTED[@]}"; do
        [[ ${HOST_OS[$h]} == linux && ${HOST_USER[$h]} != root ]] && nonroot=1
        [[ ${HOST_OS[$h]} == windows ]] && has_win=1
    done
    local hint="Linux hosts run it with bash"
    ((has_win)) && hint+=", Windows hosts with PowerShell"
    cmd=$(tui_input "Run a command" "$hint.\n\nCommand:") || return 0
    [[ -n ${cmd//[[:space:]]/} ]] || return 0
    if ((nonroot)); then
        if tui_yesno "sudo" "Some Linux hosts use a non-root SSH user.\nRun the command as root through 'sudo -n'?"; then sudo=1; fi
    fi
    local as=''
    if ((sudo)); then
        as="\n\nLinux hosts with a non-root user run it as root (sudo -n)."
    elif ((nonroot)); then
        as="\n\nLinux hosts run it as their SSH user (no sudo)."
    fi
    tui_yesno "Confirm" "Run this command on $(hp_plural ${#TUI_SELECTED[@]} host)?\n\n  $cmd$as\n\n$(_tui_host_list "${TUI_SELECTED[@]}")" || return 0
    tui_run "Command output" action_run "$sudo" "$cmd" "${TUI_SELECTED[@]}"
}

tui_logs() {
    local lines kind errors=0
    tui_pick_hosts "Logs" || return 0
    lines=$(tui_input "Logs" "How many entries per host?" "${CFG[LOG_LINES]}") || return 0
    if ! hp_is_int "$lines" || ((lines < 1 || lines > 10000)); then
        tui_msg Logs "Please enter a number between 1 and 10000."
        return 0
    fi
    kind=$(tui_menu Logs "Which entries?" all "All recent entries" errors "Errors only") || return 0
    [[ $kind == errors ]] && errors=1
    tui_run "Logs" action_logs "$lines" "$errors" "${TUI_SELECTED[@]}"
}

# Menu items for local backups: id + "host date size". Sets TUI_BK_FILES (id -> path).
declare -A TUI_BK_FILES=()
_tui_backup_items() {
    local f id created
    TUI_BK_FILES=()
    while IFS= read -r f; do
        [[ -n $f ]] || continue
        id=$(backup_id "$f")
        TUI_BK_FILES[$id]=$f
        created=$(backup_meta_get "$f" created) || created=''
        printf '%s\n%s\n' "$id" "$(printf '%-8s %8s  %s' "$(backup_meta_get "$f" os)" \
            "$(hp_human_size "$(stat -c %s -- "$f")")" "${created/T/ }")"
    done < <(backup_files)
}

tui_backup_restore() {
    local id f src os target dest where
    local -a items
    mapfile -t items < <(_tui_backup_items)
    ((${#items[@]})) || { tui_msg Restore "There are no backups yet."; return 0; }
    # rebuild the id map in this shell (process substitution ran in a subshell)
    _tui_backup_items >/dev/null
    id=$(tui_menu "Restore" "Select the backup to restore:" "${items[@]}") || return 0
    f=${TUI_BK_FILES[$id]}
    src=$(backup_host "$f")
    os=$(backup_meta_get "$f" os) || os=''
    if [[ -z $os ]] && host_exists "$src"; then os=${HOST_OS[$src]}; fi
    [[ -n $os ]] || os=any
    target=$(tui_pick_one "Restore to which host? ($os)" "$os" "$src") || return 0
    target=${target//\"/}
    [[ -n $target ]] || return 0
    tui_maybe_ask_password "$target"
    local staging='/root/hostpilot-restore'
    [[ ${HOST_OS[$target]} == windows ]] && staging='C:\hostpilot-restore'
    where=$(tui_menu "Restore" "Where should the files go on $target?" \
        staging "Into a staging directory (safe, recommended)" \
        original "Back to their original location (OVERWRITES files)") || return 0
    if [[ $where == staging ]]; then
        dest=$(tui_input "Restore" "Staging directory on $target:" "$staging") || return 0
        dest=$(hp_trim "$dest")
        [[ -n $dest ]] || return 0
        tui_yesno "Confirm restore" "Restore $id\nto $target:$dest ?" || return 0
    else
        if [[ ${HOST_OS[$target]} == windows ]]; then dest="C:\\"; else dest=/; fi
        tui_yesno "Confirm restore" "Restore $id to $target:$dest ?\n\nFiles on $target will be OVERWRITTEN with the versions from the backup." || return 0
        tui_yesno "Are you REALLY sure?" "This overwrites system files on $target.\n\nAre you REALLY sure?" || return 0
    fi
    tui_run "Restore" backup_restore "$f" "$target" "$dest"
}

tui_backup_delete() {
    local -a items check sel
    local i
    mapfile -t items < <(_tui_backup_items)
    ((${#items[@]})) || { tui_msg Delete "There are no backups."; return 0; }
    _tui_backup_items >/dev/null
    check=()
    for ((i = 0; i < ${#items[@]}; i += 2)); do check+=("${items[i]}" "${items[i + 1]}" off); done
    local out
    out=$(tui_list --checklist "Delete backups" "Select backups to DELETE:" "${check[@]}") || return 0
    mapfile -t sel < <(printf '%s\n' "$out" | sed 's/^"//; s/"$//' | grep -v '^$')
    ((${#sel[@]})) || return 0
    tui_yesno "Confirm delete" "Permanently delete $(hp_plural ${#sel[@]} backup)?\n\n$(printf '  %s\n' "${sel[@]}")" || return 0
    local -a paths=()
    for i in "${sel[@]}"; do paths+=("${TUI_BK_FILES[$i]}"); done
    tui_run "Delete backups" backup_delete "${paths[@]}"
}

tui_backups() {
    local c keep
    while true; do
        c=$(tui_menu Backups "Backups are stored in $(hp_tilde "$(backup_root)")" \
            create "Back up hosts now" \
            list "List backups" \
            verify "Verify all backups (checksum + gzip)" \
            restore "Restore a backup" \
            delete "Delete backups" \
            prune "Apply retention (keep newest N per host)") || return 0
        case $c in
            create)
                tui_pick_hosts "Backup" || continue
                tui_yesno "Confirm backup" "Back up $(hp_plural ${#TUI_SELECTED[@]} host) now?\n\nLinux paths:   ${CFG[LINUX_BACKUP_PATHS]}\nWindows paths: ${CFG[WINDOWS_BACKUP_PATHS]}\n\n$(_tui_host_list "${TUI_SELECTED[@]}")" || continue
                tui_run "Backup" backup_create "${TUI_SELECTED[@]}" ;;
            list) tui_show_cmd "Backups" backup_list ;;
            verify) tui_run "Verify backups" backup_verify ;;
            restore) tui_backup_restore ;;
            delete) tui_backup_delete ;;
            prune)
                keep=$(tui_input "Prune" "Keep how many newest backups per host?" "${CFG[BACKUP_RETENTION]}") || continue
                if ! hp_is_int "$keep" || ((keep < 1)); then
                    tui_msg Prune "Please enter a number >= 1."
                    continue
                fi
                tui_yesno "Confirm prune" "Delete all but the newest $keep backup(s) of every host?" || continue
                BK_KEEP_OVERRIDE=$keep
                tui_run "Prune" backup_prune
                BK_KEEP_OVERRIDE='' ;;
        esac
    done
}

# Ask one value until it is valid: _tui_ask_field TITLE TEXT DEFAULT VALIDATOR
# VALIDATOR is called with the trimmed value and prints an error message when it is invalid.
# Prints the value; rc != 0 when cancelled.
_tui_ask_field() {
    local title=$1 text=$2 val=$3 validator=$4 problem=''
    while true; do
        val=$(tui_input "$title" "${problem:+ERROR: $problem\n\n}$text" "$val") || return 1
        val=$(hp_trim "$val")
        problem=$("$validator" "$val")
        [[ -z $problem ]] && { printf '%s' "$val"; return 0; }
    done
}

_tui_v_name() {
    if [[ -z $1 ]]; then printf 'a name is required'
    elif ! hp_valid_name "$1"; then printf "'%s' is not valid: use letters, digits, . _ - (no spaces)" "$1"
    elif hp_reserved_name "$1"; then printf "'%s' is reserved (all, linux, windows select groups of hosts)" "$1"
    elif host_exists "$1"; then printf "a host named '%s' already exists" "$1"
    fi
}
_tui_v_addr() {
    if [[ -z $1 ]]; then printf 'an address is required'
    elif ! hp_valid_address "$1"; then printf "'%s' is not a valid IP address or DNS name" "$1"
    fi
}
_tui_v_user() { [[ -z $1 || $1 =~ ^[A-Za-z0-9._\\@-]+$ ]] || printf "'%s' is not a valid user name" "$1"; }
_tui_v_port() { [[ -z $1 ]] || { hp_is_int "$1" && (($1 >= 1 && $1 <= 65535)); } || printf "'%s' is not a port number (1-65535)" "$1"; }
_tui_v_tags() {
    local t
    t=$(hp_norm_tags "$1")
    hp_valid_tags "$t" || printf "'%s' is not valid: comma separated words, no spaces inside a tag" "$1"
}

tui_add_host() {
    local name addr os user port tags defuser
    inventory_load "$HP_HOSTS_FILE" >/dev/null 2>&1
    name=$(_tui_ask_field "Add host" "Host name (letters, digits, . _ -):" "" _tui_v_name) || return 0
    addr=$(_tui_ask_field "Add host" "Address (IP or DNS name) of $name:" "" _tui_v_addr) || return 0
    os=$(tui_menu "Add host" "Operating system of $name:" linux "Linux" windows "Windows") || return 0
    defuser=${CFG[DEFAULT_LINUX_USER]}
    [[ $os == windows ]] && defuser=${CFG[DEFAULT_WINDOWS_USER]}
    user=$(_tui_ask_field "Add host" "SSH user (empty = default '$defuser'):" "" _tui_v_user) || return 0
    port=$(_tui_ask_field "Add host" "SSH port (empty = default ${CFG[DEFAULT_PORT]}):" "" _tui_v_port) || return 0
    tags=$(_tui_ask_field "Add host" "Tags, comma separated (optional, e.g. web,prod):" "" _tui_v_tags) || return 0
    local out
    if out=$(inventory_add "$name" "$addr" "$os" "$user" "$port" "$tags" 2>&1); then
        TUI_PROBE_TIME=0
        tui_msg "Add host" "Added '$name' ($addr, $os) to\n$HP_HOSTS_FILE"
    else
        tui_msg "Add host" "Could not add the host:\n\n$out"
    fi
    inventory_load "$HP_HOSTS_FILE" >/dev/null 2>&1
}

tui_remove_host() {
    local h
    local -a items=()
    for h in "${HOST_NAMES[@]}"; do items+=("$h" "${HOST_ADDR[$h]}  ${HOST_OS[$h]}"); done
    ((${#items[@]})) || { tui_msg "Remove host" "The inventory is empty."; return 0; }
    h=$(tui_menu "Remove host" "Select the host to remove from the inventory:" "${items[@]}") || return 0
    tui_yesno "Remove host" "Remove '$h' (${HOST_ADDR[$h]}) from the inventory?" || return 0
    if inventory_remove "$h" 2>/dev/null; then
        TUI_PROBE_TIME=0
        tui_msg "Remove host" "Removed '$h'."
    else
        tui_msg "Remove host" "Could not remove '$h'."
    fi
    inventory_load "$HP_HOSTS_FILE" >/dev/null 2>&1
}

tui_edit_inventory() {
    local ed=${VISUAL:-${EDITOR:-}}
    if [[ -z $ed ]]; then
        if hp_have nano; then ed=nano; elif hp_have vim; then ed=vim; else ed='vi'; fi
    fi
    clear
    # $ed may contain arguments (e.g. "code -w"): split on spaces deliberately
    local -a edcmd
    read -r -a edcmd <<<"$ed"
    "${edcmd[@]}" "$HP_HOSTS_FILE"
    TUI_PROBE_TIME=0
    if ! inventory_load "$HP_HOSTS_FILE"; then
        tui_msg "Inventory" "The inventory has errors:\n\n$(printf '%s\n' "${INV_ERRORS[@]}" | head -n 8)"
    fi
}

tui_inventory() {
    local c
    while true; do
        c=$(tui_menu Inventory "$(inventory_summary)\n$HP_HOSTS_FILE" \
            view "View hosts" \
            status "Online / offline status" \
            add "Add a host" \
            remove "Remove a host" \
            check "Validate the configuration" \
            edit "Edit hosts.conf in \$EDITOR" \
            history "Action history (audit log)") || return 0
        case $c in
            view) tui_show_cmd "Hosts" cli_hosts_list ;;
            status) tui_run "Status" action_status 0 "${HOST_NAMES[@]}" ;;
            add) tui_add_host ;;
            remove) tui_remove_host ;;
            check) tui_show_cmd "Configuration check" cli_hosts_check ;;
            edit) tui_edit_inventory ;;
            history) tui_show_cmd "History" log_history 200 ;;
        esac
    done
}

_tui_settings_text() {
    local k
    printf 'Config directory: %s\n' "$HP_CONFIG_DIR"
    printf 'Settings file:    %s%s\n' "$HP_CONF_FILE" "$([[ -f $HP_CONF_FILE ]] || printf ' (not found, defaults)')"
    printf 'Inventory:        %s\n' "$HP_HOSTS_FILE"
    printf 'Data directory:   %s\n\n' "${CFG[DATA_DIR]}"
    for k in "${HP_CFG_KEYS[@]}"; do
        printf '  %-22s %s\n' "$k" "${CFG[$k]}"
    done
    printf '\nWindows password: %s\n' "$([[ -n $HP_WIN_PASSWORD ]] && printf 'set (memory only)' || printf 'not set (SSH keys)')"
    printf '\nEdit %s to change settings.\n' "$HP_CONF_FILE"
}

tui_settings() {
    local c pw
    while true; do
        c=$(tui_menu "Settings & help" "hostpilot $HP_VERSION" \
            show "Show current settings" \
            password "Set Windows password for this session" \
            forget "Forget the Windows password" \
            help "Command line help" \
            about "About hostpilot") || return 0
        case $c in
            show) tui_show_cmd "Settings" _tui_settings_text ;;
            password)
                if ! hp_have sshpass; then
                    tui_msg "Password" "Password login needs 'sshpass' (apt install sshpass / dnf install sshpass).\nSSH keys are recommended instead (see docs/windows-setup.md)."
                    continue
                fi
                pw=$(tui_password "Windows password" "Password for the Windows hosts (kept in memory only, for this session):") || continue
                HP_WIN_PASSWORD=$pw
                pw=''
                tui_msg "Password" "Password set for this session." ;;
            forget) HP_WIN_PASSWORD=''; tui_msg "Password" "Password cleared." ;;
            help) tui_show_cmd "Help" cli_help_main ;;
            about)
                tui_msg "About" "hostpilot $HP_VERSION\n\nAgentless fleet management for Linux and Windows servers over SSH.\nEverything you do here can also be scripted: run 'hostpilot --help'." ;;
        esac
    done
}

# ------------------------------------------------------------------ main loop

tui_cleanup() {
    [[ -n $TUI_BIN ]] && { clear 2>/dev/null; tput cnorm 2>/dev/null; }
    hp_cleanup
}

tui_main() {
    local c e
    # HOSTPILOT_TUI=whiptail forces the whiptail front-end even when dialog is installed
    if [[ -n ${HOSTPILOT_TUI:-} ]] && [[ $HOSTPILOT_TUI == dialog || $HOSTPILOT_TUI == whiptail ]] && hp_have "$HOSTPILOT_TUI"; then
        TUI_BIN=$HOSTPILOT_TUI
    elif hp_have dialog; then
        TUI_BIN=dialog
    elif hp_have whiptail; then
        TUI_BIN=whiptail
    else
        err "the interactive menu needs 'dialog' (or 'whiptail'). Install it with:"
        err "  sudo apt install dialog     # Debian/Ubuntu"
        err "  sudo dnf install dialog     # RHEL/Rocky/Fedora"
        err "or use the command line interface: hostpilot --help"
        return 1
    fi
    if [[ ! -t 0 || ! -t 1 ]]; then
        err "the interactive menu needs a terminal; use the CLI instead (hostpilot --help)"
        return 1
    fi
    hp_require_deps ssh timeout || return 1
    hp_color_init 1   # reports end up in text boxes: no ANSI colors
    hp_mktemp_dir TUI_TMP || return 1
    trap tui_cleanup EXIT
    trap 'exit 130' INT TERM

    if [[ ! -f $HP_HOSTS_FILE ]]; then
        TUI_BACKTITLE="hostpilot $HP_VERSION"
        if tui_yesno "Welcome" "No inventory found at\n$HP_HOSTS_FILE\n\nCreate the configuration from the examples now?"; then
            config_init >/dev/null 2>&1
            if tui_yesno "Welcome" "Created $HP_CONFIG_DIR\n\nThe inventory is empty. Add your first host now?\n\n(Later: Inventory > Add a host, or edit hosts.conf.)"; then
                inventory_load "$HP_HOSTS_FILE" >/dev/null 2>&1
                tui_add_host
            fi
        else
            return 0
        fi
    fi

    while true; do
        if ! inventory_load "$HP_HOSTS_FILE"; then
            TUI_BACKTITLE="hostpilot $HP_VERSION"
            e=$(printf '%s\n' "${INV_ERRORS[@]}" | head -n 8)
            if tui_yesno "Inventory errors" "$HP_HOSTS_FILE has errors:\n\n$e\n\nOpen it in the editor now?"; then
                tui_edit_inventory
                continue
            fi
            return 1
        fi
        TUI_BACKTITLE="hostpilot $HP_VERSION  |  $(inventory_summary)  |  config: $(hp_tilde "$HP_CONFIG_DIR")"
        local -a cl
        mapfile -t cl < <(_tui_cancel_label Quit)
        tui_size
        c=$(_tui --title " hostpilot " "${cl[@]}" --menu "$(inventory_summary)\nChoose an action:" \
            "$((TUI_H < 19 ? TUI_H : 19))" "$((TUI_W < 76 ? TUI_W : 76))" 11 \
            dashboard "Dashboard - health of all hosts" \
            monitor "Monitoring (CPU, memory, disk, system info)" \
            power "Power (reboot / shut down)" \
            updates "System updates" \
            services "Services (list / start / stop / restart)" \
            run "Run a command" \
            backups "Backups (create / restore / verify)" \
            logs "System logs" \
            inventory "Inventory (hosts)" \
            help "Help & settings" \
            quit "Quit") || break
        case $c in
            dashboard) tui_dashboard ;;
            monitor) tui_monitoring ;;
            power) tui_power ;;
            updates) tui_updates ;;
            services) tui_services ;;
            run) tui_run_command ;;
            backups) tui_backups ;;
            logs) tui_logs ;;
            inventory) tui_inventory ;;
            help) tui_settings ;;
            quit) break ;;
        esac
    done
    return 0
}
