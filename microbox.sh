#!/usr/bin/env bash
# =====================================================================
#  MicroBox v1.0 - Lightweight Linux Container Sandbox
#  Isolation : PID, mount, UTS, IPC and network namespaces + chroot
#  Limits    : cgroup v2 (memory, CPU, number of processes) + timeout
#  Course    : CSE 402 Operating System Lab - Abu Bakkar Siddik
# =====================================================================
set -euo pipefail

VERSION="1.0"
BASE_DIR="$(dirname "$(readlink -f "$0")")"
ROOTFS="$BASE_DIR/rootfs"
LOG_DIR="$BASE_DIR/logs"
LOG_FILE="$LOG_DIR/microbox.log"
CG_ROOT="/sys/fs/cgroup"
RUN_DIR="/run/microbox"   # runtime files: <ID> (start|cmd), <ID>.stopped, <ID>.timeout

# Globals used by the cleanup trap
BOX_ID=""
BOX_CG=""
WATCHER_PID=""

# ---------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------
die()  { echo "Error: $*" >&2; exit 1; }
info() { echo "[MicroBox] $*"; }
log()  { echo "$(date '+%F %T') [$1] $2" >> "$LOG_FILE"; }

to_mb() {   # bytes -> "NM" (keeps "max")
    [[ "$1" == "max" ]] && { echo "max"; return; }
    echo "$(( $1 / 1024 / 1024 ))M"
}

fmt_time() {   # seconds -> 1h02m03s / 2m05s / 7s
    local s=$1
    if   (( s >= 3600 )); then printf '%dh%02dm%02ds' $((s / 3600)) $((s % 3600 / 60)) $((s % 60))
    elif (( s >= 60 ));   then printf '%dm%02ds' $((s / 60)) $((s % 60))
    else                       printf '%ds' "$s"
    fi
}

usage() {
    cat <<EOF
MicroBox v$VERSION - lightweight Linux container sandbox

Usage: sudo ./microbox.sh <command> [options]

Commands:
  run [options] [cmd...]   start a new box (default cmd: /bin/sh)
  list [-j]                show running boxes (-j: JSON output)
  stop <ID>                kill a running box
  exec <ID> [cmd...]       open a shell (or run cmd) inside a running box
  logs [N]                 show the last N log lines (default 20)
  help                     show this help

Options for run:
  -m MEM    memory limit, e.g. 50M, 1G        (default 100M)
  -c CPU    CPU limit, 1-100 % of one core     (default 50)
  -p PIDS   max number of processes            (default 64)
  -t SEC    kill the box after SEC seconds     (default 0 = no limit)
  -N        share the host network             (default: no network)

Examples:
  sudo ./microbox.sh run
  sudo ./microbox.sh run -m 50M -c 20 -t 60 /bin/sh
  sudo ./microbox.sh list
  sudo ./microbox.sh exec 3fa2
  sudo ./microbox.sh stop 3fa2
EOF
    exit "${1:-1}"
}

check_system() {
    [[ $EUID -eq 0 ]] || die "run with sudo"
    [[ "$(stat -fc %T "$CG_ROOT")" == "cgroup2fs" ]] || die "cgroup v2 is required"
    local c ctrl
    ctrl=" $(cat "$CG_ROOT/cgroup.subtree_control") "
    for c in cpu memory pids; do
        [[ "$ctrl" == *" $c "* ]] || die "cgroup controller '$c' is not enabled"
    done
    mkdir -p "$LOG_DIR" "$RUN_DIR"
    prune_orphans
}

prune_orphans() {   # remove leftover box cgroups: no processes and no run file
    local cg id
    for cg in "$CG_ROOT"/microbox_*; do
        [[ -d "$cg" ]] || continue
        id=${cg##*_}
        # note: /sys files always report a size, so read the content instead
        if [[ -z "$(cat "$cg/cgroup.procs" 2>/dev/null)" && ! -f "$RUN_DIR/$id" ]]; then
            rmdir "$cg" 2>/dev/null || true
        fi
    done
}

new_id() {   # random 4-hex-digit ID that is not in use
    local id
    while :; do
        id=$(printf '%04x' $((RANDOM % 65536)))
        [[ -d "$CG_ROOT/microbox_$id" ]] || { echo "$id"; return; }
    done
}

stop_watcher() {   # stop the timeout timer process, if any
    if [[ -n "$WATCHER_PID" ]]; then
        pkill -P "$WATCHER_PID" 2>/dev/null || true
        kill "$WATCHER_PID" 2>/dev/null || true
        wait "$WATCHER_PID" 2>/dev/null || true
        WATCHER_PID=""
    fi
}

cleanup() {   # runs when the script exits, however it exits
    stop_watcher
    if [[ -n "$BOX_CG" ]]; then
        # a cgroup can only be removed once it has no processes left
        for _ in {1..20}; do
            rmdir "$BOX_CG" 2>/dev/null && break
            sleep 0.1
        done
    fi
    if [[ -n "$BOX_ID" ]]; then
        rm -f "$RUN_DIR/$BOX_ID" "$RUN_DIR/$BOX_ID.stopped" "$RUN_DIR/$BOX_ID.timeout"
    fi
    return 0
}

# ---------------------------------------------------------------------
# run: create a box and run a command inside it
# ---------------------------------------------------------------------
cmd_run() {
    local MEM="100M" CPU=50 PIDS=64 TIMEOUT=0 NET=1 opt OPTIND=1
    while getopts "m:c:p:t:Nh" opt; do
        case $opt in
            m) MEM="$OPTARG" ;;
            c) CPU="$OPTARG" ;;
            p) PIDS="$OPTARG" ;;
            t) TIMEOUT="$OPTARG" ;;
            N) NET=0 ;;
            *) usage ;;
        esac
    done
    shift $((OPTIND - 1))

    # ---- validate input ----
    [[ "$MEM" =~ ^[0-9]+[KMG]?$ ]] || die "memory must look like 64M or 1G"
    [[ "$CPU" =~ ^[0-9]+$ ]] && (( CPU >= 1 && CPU <= 100 )) || die "CPU must be 1-100"
    [[ "$PIDS" =~ ^[0-9]+$ ]] && (( PIDS >= 1 )) || die "PIDS must be a positive number"
    [[ "$TIMEOUT" =~ ^[0-9]+$ ]] || die "timeout must be whole seconds"
    [[ -x "$ROOTFS/bin/busybox" ]] || die "rootfs missing - run: sudo ./scripts/setup_rootfs.sh"
    [[ $# -eq 0 ]] && set -- /bin/sh

    # one-line version of the command for messages and logs
    local CMD_TXT="$*"
    CMD_TXT=$(tr -s ' \t\n' ' ' <<< "$CMD_TXT")
    CMD_TXT="${CMD_TXT% }"

    # ---- create the cgroup and set the limits ----
    BOX_ID=$(new_id)
    BOX_CG="$CG_ROOT/microbox_$BOX_ID"
    trap cleanup EXIT
    echo "$(date +%s)|$CMD_TXT" > "$RUN_DIR/$BOX_ID"   # written first: marks the box as alive
    mkdir "$BOX_CG"

    echo "$MEM"  > "$BOX_CG/memory.max"                 # RAM limit
    echo 0       > "$BOX_CG/memory.swap.max"            # no escaping to swap
    echo "$((CPU * 1000)) 100000" > "$BOX_CG/cpu.max"   # CPU quota per 100 ms
    echo "$PIDS" > "$BOX_CG/pids.max"                   # fork-bomb protection

    # ---- choose namespaces ----
    local NS=(--pid --fork --mount --uts --ipc) net_txt="none" tmo_txt="none"
    if (( NET )); then NS+=(--net); else net_txt="host"; fi
    (( TIMEOUT > 0 )) && tmo_txt="${TIMEOUT}s"

    info "Box $BOX_ID started: $CMD_TXT"
    info "Limits: RAM=$MEM  CPU=$CPU%  PIDS=$PIDS  TIME=$tmo_txt  NET=$net_txt"
    log START "id=$BOX_ID mem=$MEM cpu=$CPU% pids=$PIDS timeout=$tmo_txt net=$net_txt cmd=$CMD_TXT"

    # ---- optional time limit: a timer kills the whole box ----
    if (( TIMEOUT > 0 )); then
        (
            sleep "$TIMEOUT"
            touch "$RUN_DIR/$BOX_ID.timeout"
            echo 1 > "$BOX_CG/cgroup.kill"
        ) &
        WATCHER_PID=$!
    fi

    # ---- run the box ----
    # The outer { } 2>/dev/null hides Bash's own "Killed" notice when the box
    # is killed; the box itself still writes errors to the real stderr (fd 3).
    local start=$SECONDS STATUS=0
    exec 3>&2
    { (
        exec 2>&3 3>&-
        echo "$BASHPID" > "$BOX_CG/cgroup.procs"   # join the cgroup; children inherit it
        exec env -i PATH=/bin:/sbin:/usr/bin:/usr/sbin TERM="${TERM:-xterm}" \
            HOME=/root PS1="[box-$BOX_ID] \w # " BOX_HOST="box-$BOX_ID" \
            unshare "${NS[@]}" chroot "$ROOTFS" /bin/sh -c '
                mount -t proc proc /proc                # process list of this box only
                mount -t tmpfs -o size=16m tmpfs /tmp   # private /tmp
                hostname "$BOX_HOST"                    # own hostname
                ip link set lo up 2>/dev/null || true   # loopback only
                exec "$@"
            ' sh "$@"
    ) ; } 2>/dev/null || STATUS=$?
    exec 3>&-
    local duration=$(( SECONDS - start ))
    stop_watcher

    # ---- collect statistics from the cgroup ----
    local oom peak cpu_us pid_hits reason
    oom=$(awk '/^oom_kill /{print $2}' "$BOX_CG/memory.events")
    peak=$(cat "$BOX_CG/memory.peak" 2>/dev/null || echo 0)
    cpu_us=$(awk '/^usage_usec /{print $2}' "$BOX_CG/cpu.stat")
    pid_hits=$(awk '/^max /{print $2}' "$BOX_CG/pids.events")

    if   [[ -f "$RUN_DIR/$BOX_ID.stopped" ]]; then reason="stopped by user"
    elif [[ -f "$RUN_DIR/$BOX_ID.timeout" ]]; then reason="time limit ${TIMEOUT}s reached"
    elif (( oom > 0 ));                     then reason="memory limit $MEM exceeded (OOM kill)"
    elif (( pid_hits > 0 && STATUS != 0 )); then reason="process limit $PIDS reached (fork blocked)"
    else                                        reason="finished"
    fi

    # ---- report ----
    echo "------------------------------------------------"
    info "Box $BOX_ID exited (status $STATUS): $reason"
    printf '  %-15s %s\n'    "Run time:"    "$(fmt_time "$duration")"
    printf '  %-15s %s s\n'  "CPU time:"    "$(awk -v u="$cpu_us" 'BEGIN { printf "%.2f", u / 1e6 }')"
    printf '  %-15s %s / %s\n' "Peak memory:" "$(to_mb "$peak")" "$MEM"
    if (( pid_hits > 0 )); then
        printf '  %-15s %s fork(s) blocked (limit %s)\n' "Process limit:" "$pid_hits" "$PIDS"
    fi
    echo "------------------------------------------------"
    log EXIT "id=$BOX_ID status=$STATUS reason=\"$reason\" time=${duration}s cpu_us=$cpu_us peak=$(to_mb "$peak") blocked_forks=$pid_hits"
    return "$STATUS"
}

# ---------------------------------------------------------------------
# list -j: running boxes as JSON (used by the web dashboard)
# ---------------------------------------------------------------------
json_escape() {
    local s=${1//\\/\\\\}
    s=${s//\"/\\\"}
    printf '%s' "${s//$'\t'/ }"
}

cmd_list_json() {
    local cg id procs mem mem_max cpu_q cpu_us start cmd now sep=""
    now=$(date +%s)
    printf '['
    for cg in "$CG_ROOT"/microbox_*; do
        [[ -d "$cg" ]] || continue
        id=${cg##*_}
        procs=$(wc -l < "$cg/cgroup.procs")
        mem=$(cat "$cg/memory.current")
        mem_max=$(cat "$cg/memory.max")
        [[ "$mem_max" == "max" ]] && mem_max=null
        cpu_q=$(awk '{ if ($1 == "max") print 100; else print $1 / 1000 }' "$cg/cpu.max")
        cpu_us=$(awk '/^usage_usec /{ print $2 }' "$cg/cpu.stat")
        start=$now
        cmd="?"
        if [[ -f "$RUN_DIR/$id" ]]; then
            IFS='|' read -r start cmd < "$RUN_DIR/$id"
        fi
        printf '%s{"id":"%s","pids":%s,"mem":%s,"mem_max":%s,"cpu_max":%s,"cpu_usec":%s,"uptime":%s,"cmd":"%s"}' \
            "$sep" "$id" "$procs" "$mem" "$mem_max" "$cpu_q" "$cpu_us" "$((now - start))" "$(json_escape "$cmd")"
        sep=","
    done
    printf ']\n'
}

# ---------------------------------------------------------------------
# list: show running boxes (read live from their cgroups)
# ---------------------------------------------------------------------
cmd_list() {
    if [[ "${1:-}" == "-j" ]]; then cmd_list_json; return; fi
    local found=0 cg id procs mem mem_max cpu_max cpu_s start cmd now fmt
    now=$(date +%s)
    fmt='%-6s %-5s %-9s %-8s %-8s %-9s %-8s %s\n'
    printf "$fmt" ID PIDS MEM_USED MEM_MAX CPU_MAX CPU_TIME UPTIME COMMAND
    for cg in "$CG_ROOT"/microbox_*; do
        [[ -d "$cg" ]] || continue
        found=1
        id=${cg##*_}
        procs=$(wc -l < "$cg/cgroup.procs")
        mem=$(to_mb "$(cat "$cg/memory.current")")
        mem_max=$(to_mb "$(cat "$cg/memory.max")")
        cpu_max=$(awk '{ if ($1 == "max") print "100%"; else print $1 / 1000 "%" }' "$cg/cpu.max")
        cpu_s=$(awk '/^usage_usec /{ printf "%.1fs", $2 / 1e6 }' "$cg/cpu.stat")
        start=$now
        cmd="?"
        if [[ -f "$RUN_DIR/$id" ]]; then
            IFS='|' read -r start cmd < "$RUN_DIR/$id"
        fi
        printf "$fmt" "$id" "$procs" "$mem" "$mem_max" "$cpu_max" "$cpu_s" \
            "$(fmt_time $((now - start)))" "$cmd"
    done
    (( found )) || echo "No running boxes."
}

# ---------------------------------------------------------------------
# stop: kill every process of a box
# ---------------------------------------------------------------------
cmd_stop() {
    [[ $# -eq 1 ]] || usage
    local cg="$CG_ROOT/microbox_$1"
    [[ "$1" =~ ^[0-9a-f]{4}$ && -d "$cg" ]] || die "no running box with ID $1"
    touch "$RUN_DIR/$1.stopped"   # lets the box report why it ended
    echo 1 > "$cg/cgroup.kill"    # kernel kills every process in the box
    for _ in {1..30}; do          # wait up to 3 s for the box to clean up
        [[ -d "$cg" ]] || break
        sleep 0.1
    done
    info "Box $1 stopped."
    log STOP "id=$1"
}

# ---------------------------------------------------------------------
# exec: open a shell (or run a command) inside a running box
# ---------------------------------------------------------------------
cmd_exec() {
    [[ $# -ge 1 ]] || usage
    local id="$1" cg pid p target=""
    shift
    cg="$CG_ROOT/microbox_$id"
    [[ "$id" =~ ^[0-9a-f]{4}$ && -d "$cg" ]] || die "no running box with ID $id"
    [[ $# -eq 0 ]] && set -- /bin/sh

    # find a process of the box that lives in the box's own PID namespace
    for pid in $(cat "$cg/cgroup.procs"); do
        p=$(readlink "/proc/$pid/ns/pid" 2>/dev/null) || continue
        if [[ "$p" != "$(readlink /proc/self/ns/pid)" ]]; then
            target=$pid
            break
        fi
    done
    [[ -n "$target" ]] || die "box $id has no running process to join"

    info "Entering box $id (process $target): $*"
    log EXEC "id=$id cmd=$*"
    (
        echo "$BASHPID" > "$cg/cgroup.procs"   # same RAM/CPU/PIDS limits as the box
        # -a: join all its namespaces, -r/-w: use its root and work folder
        exec nsenter -t "$target" -a -r -w \
            env -i PATH=/bin HOME=/root TERM="${TERM:-xterm}" PS1="[box-$id exec] \w # " "$@"
    )
}

# ---------------------------------------------------------------------
# logs: show the last N log lines
# ---------------------------------------------------------------------
cmd_logs() {
    local n="${1:-20}"
    [[ "$n" =~ ^[0-9]+$ ]] || die "N must be a number"
    [[ -f "$LOG_FILE" ]] || { echo "No logs yet."; return 0; }
    tail -n "$n" "$LOG_FILE"
}

# ---------------------------------------------------------------------
# main
# ---------------------------------------------------------------------
[[ $# -ge 1 ]] || usage
CMD="$1"
shift
case "$CMD" in
    help|-h|--help)       usage 0 ;;
    version|-v|--version) echo "MicroBox v$VERSION"; exit 0 ;;
esac

check_system
case "$CMD" in
    run)  cmd_run "$@" ;;
    list) cmd_list "$@" ;;
    stop) cmd_stop "$@" ;;
    exec) cmd_exec "$@" ;;
    logs) cmd_logs "$@" ;;
    *)    echo "Unknown command: $CMD" >&2; usage ;;
esac
