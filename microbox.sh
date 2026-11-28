#!/usr/bin/env bash
# MicroBox v0.2 - isolated box with RAM and CPU limits (cgroup v2)
set -euo pipefail

BASE_DIR="$(dirname "$(readlink -f "$0")")"
ROOTFS="$BASE_DIR/rootfs"
MEM="100M"   # default RAM limit
CPU=50       # default CPU limit (% of one core)

usage() {
    echo "Usage: sudo $0 [-m MEM] [-c CPU%] [command]"
    echo "  -m  memory limit, e.g. 50M, 1G (default 100M)"
    echo "  -c  CPU limit, 1-100 % of one core (default 50)"
    exit 1
}

# ---- Parse options ----
while getopts "m:c:h" opt; do
    case $opt in
        m) MEM="$OPTARG" ;;
        c) CPU="$OPTARG" ;;
        *) usage ;;
    esac
done
shift $((OPTIND - 1))

# ---- Checks ----
if [[ $EUID -ne 0 ]]; then
    echo "Error: run with sudo" >&2
    exit 1
fi
if ! [[ "$CPU" =~ ^[0-9]+$ ]] || (( CPU < 1 || CPU > 100 )); then
    echo "Error: CPU must be 1-100" >&2
    exit 1
fi
[[ $# -eq 0 ]] && set -- /bin/sh

# ---- Create cgroup ----
CG="/sys/fs/cgroup/microbox_$$"
mkdir "$CG"
trap 'rmdir "$CG" 2>/dev/null || true' EXIT   # always clean up

echo "$MEM" > "$CG/memory.max"                  # RAM limit
echo 0      > "$CG/memory.swap.max"             # no swap escape
echo "$((CPU * 1000)) 100000" > "$CG/cpu.max"   # CPU quota per 100 ms

echo "[MicroBox] Starting: $*  (RAM=$MEM, CPU=$CPU%)"

# ---- Run the box inside the cgroup ----
STATUS=0
(
    echo "$BASHPID" > "$CG/cgroup.procs"   # join cgroup; children inherit
    exec unshare --pid --fork --mount --uts \
        chroot "$ROOTFS" /bin/sh -c '
            mount -t proc proc /proc
            hostname microbox
            exec "$@"
        ' sh "$@"
) || STATUS=$?

# ---- Report ----
OOM=$(awk '/^oom_kill /{print $2}' "$CG/memory.events")
echo "[MicroBox] Box exited (status $STATUS)."
if (( OOM > 0 )); then
    echo "[MicroBox] Killed: memory limit $MEM exceeded."
fi
