#!/usr/bin/env bash
# =====================================================================
#  MicroBox - build the minimal BusyBox root filesystem (rootfs/)
#  Usage: sudo ./scripts/setup_rootfs.sh
# =====================================================================
set -euo pipefail

BASE_DIR="$(dirname "$(dirname "$(readlink -f "$0")")")"
ROOTFS="$BASE_DIR/rootfs"

die() { echo "Error: $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "run with sudo"
BB=$(command -v busybox) || die "busybox not found - run: sudo apt install busybox-static"
# the box has no shared libraries, so busybox must be statically linked
if ldd "$BB" >/dev/null 2>&1; then
    die "$BB is not static - run: sudo apt install busybox-static"
fi

echo "[setup] Building rootfs in $ROOTFS"
mkdir -p "$ROOTFS"/{bin,dev,etc,proc,sys,tmp,root}
chmod 1777 "$ROOTFS/tmp"

# BusyBox: one binary that provides sh, ls, ps, ping, ...
cp "$BB" "$ROOTFS/bin/busybox"
count=0
for c in $("$ROOTFS/bin/busybox" --list); do
    [[ "$c" == "busybox" ]] && continue
    ln -sf busybox "$ROOTFS/bin/$c"
    count=$((count + 1))
done

# Device files: name  major  minor
while read -r name major minor; do
    [[ -e "$ROOTFS/dev/$name" ]] || mknod -m 666 "$ROOTFS/dev/$name" c "$major" "$minor"
done <<EOF
null    1 3
zero    1 5
random  1 8
urandom 1 9
tty     5 0
EOF

# Minimal user database
echo "root:x:0:0:root:/root:/bin/sh" > "$ROOTFS/etc/passwd"
echo "root:x:0:"                     > "$ROOTFS/etc/group"

echo "[setup] Done: $count commands, $(ls "$ROOTFS/dev" | wc -l) device files."
