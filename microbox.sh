#!/usr/bin/env bash
# MicroBox v0.3 - lightweight Linux container sandbox
# Commands: run, list, stop, logs
set -euo pipefail

BASE_DIR="$(dirname "$(readlink -f "$0")")"
ROOTFS="$BASE_DIR/rootfs"
LOG_DIR="$BASE_DIR/logs"
LOG_FILE="$LOG_DIR/microbox.log"
CG_ROOT="/sys/fs/cgroup"
RUN_DIR="/run/microbox"   # stores the command of each running box

# ---------- Helpers ----------
die() { echo "Error: $*" >&2; exit 1; }

log() {   # usage: log EVENT MESSAGE
    echo "$(date '+%F %T') [$1] $2" >> "$LOG_FILE"
}

usage() {
    cat <<EOF
MicroBox - lightweight Linux container sandbox

Usage: sudo $0 <command> [options]

Commands:
  run [-m MEM] [-c CPU%] [cmd...]   start a new box (default cmd: /bin/sh)
  list                              show running boxes
  stop <ID>                         kill a running box
  logs [N]                          show last N log lines (default 20)

Options for run:
  -m  memory limit, e.g. 50M, 1G    (default 100M)
  -c  CPU limit, 1-100 % of a core  (default 50)
EOF
    exit 1
}

new_id() {   # random 4-hex-digit ID that is not in use
    local id
    while :; do
        id=$(printf '%04x' $((RANDOM % 65536)))
        [[ -d "$CG_ROOT/microbox_$id" ]] || { echo "$id"; return; }
    done
}

# ---------- run ----------
cmd_run() {
    local MEM="100M" CPU=50 opt OPTIND=1
    while getopts "m:c:" opt; do
        case $opt in
            m) MEM="$OPTARG" ;;
            c) CPU="$OPTARG" ;;
            *) usage ;;
        esac
    done
    shift $((OPTIND - 1))

    [[ "$CPU" =~ ^[0-9]+$ ]] && (( CPU >= 1 && CPU <= 100 )) \
        || die "CPU must be 1-100"
    [[ -x "$ROOTFS/bin/sh" ]] || die "rootfs not found at $ROOTFS"
    [[ $# -eq 0 ]] && set -- /bin/sh

    local ID CG
    ID=$(new_id)
    CG="$CG_ROOT/microbox_$ID"

    mkdir "$CG"
    # Always clean up the cgroup and run file when the script exits
    trap "rmdir '$CG' 2>/dev/null || true; rm -f '$RUN_DIR/$ID'" EXIT

    echo "$MEM" > "$CG/memory.max" || die "invalid memory value: $MEM"
    echo 0 > "$CG/memory.swap.max"
    echo "$((CPU * 1000)) 100000" > "$CG/cpu.max"
    echo "$*" > "$RUN_DIR/$ID"

    echo "[MicroBox] Box $ID started: $*  (RAM=$MEM, CPU=$CPU%)"
    log START "id=$ID mem=$MEM cpu=$CPU% cmd=$*"

    local STATUS=0
    (
        echo "$BASHPID" > "$CG/cgroup.procs"   # join cgroup; children inherit
        exec unshare --pid --fork --mount --uts \
            chroot "$ROOTFS" /bin/sh -c '
                mount -t proc proc /proc
                hostname microbox
                exec "$@"
            ' sh "$@"
    ) || STATUS=$?

    local OOM
    OOM=$(awk '/^oom_kill /{print $2}' "$CG/memory.events")
    echo "[MicroBox] Box $ID exited (status $STATUS)."
    if (( OOM > 0 )); then
        echo "[MicroBox] Killed: memory limit $MEM exceeded."
        log OOM "id=$ID limit=$MEM"
    fi
    log EXIT "id=$ID status=$STATUS"
}

# ---------- list ----------
cmd_list() {
    local found=0 cg id procs mem_cur mem_max cpu_max cmd
    printf '%-6s %-5s %-9s %-8s %-8s %s\n' \
        ID PIDS MEM_USED MEM_MAX CPU_MAX COMMAND
    for cg in "$CG_ROOT"/microbox_*; do
        [[ -d "$cg" ]] || continue
        found=1
        id=${cg##*_}
        procs=$(wc -l < "$cg/cgroup.procs")
        mem_cur="$(( $(cat "$cg/memory.current") / 1024 / 1024 ))M"
        mem_max=$(cat "$cg/memory.max")
        [[ "$mem_max" != "max" ]] && mem_max="$(( mem_max / 1024 / 1024 ))M"
        cpu_max=$(awk '{ if ($1 == "max") print "100%"; else print $1/1000 "%" }' "$cg/cpu.max")
        cmd=$(cat "$RUN_DIR/$id" 2>/dev/null || echo "?")
        printf '%-6s %-5s %-9s %-8s %-8s %s\n' \
            "$id" "$procs" "$mem_cur" "$mem_max" "$cpu_max" "$cmd"
    done
    (( found )) || echo "No running boxes."
}

# ---------- stop ----------
cmd_stop() {
    [[ $# -eq 1 ]] || usage
    local cg="$CG_ROOT/microbox_$1"
    [[ -d "$cg" ]] || die "no running box with ID $1"
    echo 1 > "$cg/cgroup.kill"   # kernel kills every process in the box
    echo "[MicroBox] Box $1 stopped."
    log STOP "id=$1"
}

# ---------- logs ----------
cmd_logs() {
    local n="${1:-20}"
    [[ -f "$LOG_FILE" ]] || { echo "No logs yet."; return; }
    tail -n "$n" "$LOG_FILE"
}

# ---------- main ----------
[[ $EUID -eq 0 ]] || die "run with sudo"
mkdir -p "$LOG_DIR" "$RUN_DIR"
[[ $# -ge 1 ]] || usage

CMD="$1"; shift
case "$CMD" in
    run)  cmd_run "$@" ;;
    list) cmd_list ;;
    stop) cmd_stop "$@" ;;
    logs) cmd_logs "$@" ;;
    help|-h|--help) usage ;;
    *) echo "Unknown command: $CMD" >&2; usage ;;
esac
