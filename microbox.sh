#!/usr/bin/env bash
# MicroBox v0.1 - run a command in an isolated box
set -euo pipefail

BASE_DIR="$(dirname "$(readlink -f "$0")")"
ROOTFS="$BASE_DIR/rootfs"

# Must run as root
if [[ $EUID -ne 0 ]]; then
    echo "Error: run with sudo" >&2
    exit 1
fi

# Default command is the shell
[[ $# -eq 0 ]] && set -- /bin/sh

echo "[MicroBox] Starting: $*"

# New PID, mount and hostname namespaces, then chroot
unshare --pid --fork --mount --uts \
    chroot "$ROOTFS" /bin/sh -c '
        mount -t proc proc /proc
        hostname microbox
        exec "$@"
    ' sh "$@"

echo "[MicroBox] Box exited."
