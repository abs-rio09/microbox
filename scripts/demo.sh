#!/usr/bin/env bash
# =====================================================================
#  MicroBox - feature demo for the presentation / viva
#  Usage: sudo ./scripts/demo.sh
# =====================================================================
BASE_DIR="$(dirname "$(dirname "$(readlink -f "$0")")")"
MB="$BASE_DIR/microbox.sh"

[[ $EUID -eq 0 ]] || { echo "Error: run with sudo" >&2; exit 1; }

step() {
    echo
    echo "=================================================="
    echo " $1"
    echo "=================================================="
    read -rp "Press Enter to run... " _
}

step "1. Isolation: own processes, hostname, files and network"
"$MB" run /bin/sh -c '
    echo "hostname : $(hostname)"
    echo "--- ps (only the box processes) ---"; ps
    echo "--- ls / (only the box files) ---";   ls /
    echo "--- network (only loopback) ---";     ip link'

step "2. Memory limit: box has 50M and tries to use ~200M"
"$MB" run -m 50M /bin/sh -c 'x=$(head -c 200000000 /dev/zero | tr "\0" a); echo "NOT stopped!"'

step "3. CPU limit: busy loop for 5 s at 20% CPU (expect ~1.00 s CPU time)"
"$MB" run -c 20 -t 5 /bin/sh -c 'while :; do :; done'

step "4. Fork-bomb protection: tries 50 processes, limit is 20"
"$MB" run -p 20 /bin/sh -c 'for i in $(seq 50); do sleep 3 & done; wait'

step "5. No network inside the box"
"$MB" run /bin/sh -c 'ping -c 1 -W 2 8.8.8.8 || echo ">> No network access: box is isolated"'

step "6. Time limit: sleep 100 s, but the box is killed after 3 s"
"$MB" run -t 3 /bin/sh -c 'sleep 100'

step "7. Logs of everything above"
"$MB" logs 12

echo
echo "Demo finished."
