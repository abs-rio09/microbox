# MicroBox: Lightweight Linux Container Sandbox

**Course:** CSE 402 Operating System Lab, Green University of Bangladesh
**Author:** Abu Bakkar Siddik

MicroBox is a small container runtime written in Bash. It runs any program in an
isolated "box" with its own processes, hostname, file system and network, and it
limits how much RAM, CPU and how many processes the box can use. It uses the same
Linux kernel features as Docker (namespaces and cgroups), with nothing hidden.

## Features

| Feature | How it works | OS concept |
|---|---|---|
| Process isolation | PID namespace: the box's first process is PID 1 and sees only its own processes | Process management |
| File-system isolation | `chroot` into `rootfs/`, plus a private `/proc` and `/tmp` | File systems, mounting |
| Own hostname | UTS namespace | Namespaces |
| No network | Network namespace with only loopback (`-N` shares the host network) | Protection, security |
| Memory limit | cgroup v2 `memory.max` with swap disabled; the OOM killer stops the box | Memory management |
| CPU limit | cgroup v2 `cpu.max` (quota per 100 ms period) | CPU scheduling |
| Fork-bomb protection | cgroup v2 `pids.max` | Process creation (`fork`) |
| Time limit | A timer kills the box through `cgroup.kill` | Signals, process termination |
| Management | `list`, `stop`, `logs` commands and a usage report on exit | System administration |
| Enter a running box | `exec` joins the box's namespaces with `nsenter`, like `docker exec` | Namespaces |

## Requirements

- Ubuntu (or another Linux) with **cgroup v2** (`stat -fc %T /sys/fs/cgroup` prints `cgroup2fs`)
- `sudo` access
- Packages: `sudo apt install busybox-static`

## Setup

```bash
sudo ./scripts/setup_rootfs.sh     # builds rootfs/ (BusyBox + /dev files)
```

## Usage

```bash
sudo ./microbox.sh run [options] [command...]   # start a box (default: /bin/sh)
sudo ./microbox.sh list                         # running boxes and live usage
sudo ./microbox.sh stop <ID>                    # kill a box
sudo ./microbox.sh exec <ID> [cmd...]           # open a shell inside a running box
sudo ./microbox.sh logs [N]                     # last N log lines
sudo ./microbox.sh help
```

Options for `run`:

| Option | Meaning | Default |
|---|---|---|
| `-m MEM` | memory limit (`50M`, `1G`) | `100M` |
| `-c CPU` | CPU limit, 1-100 % of one core | `50` |
| `-p PIDS` | maximum number of processes | `64` |
| `-t SEC` | kill the box after SEC seconds | no limit |
| `-N` | share the host network | isolated |

### Examples

```bash
# Interactive isolated shell
sudo ./microbox.sh run

# Strict box: 50 MB RAM, 20% CPU, 10 processes, 60 seconds
sudo ./microbox.sh run -m 50M -c 20 -p 10 -t 60 /bin/sh

# Memory test: tries to use 200 MB inside a 50 MB box (gets OOM-killed)
sudo ./microbox.sh run -m 50M /bin/sh -c 'x=$(head -c 200000000 /dev/zero | tr "\0" a)'
```

Run the full feature demo (used in the presentation):

```bash
sudo ./scripts/demo.sh
```

To demo `list` and `stop`, use two terminals: start a box in the first one, then
run `list` and `stop <ID>` in the second.

## Web dashboard

A browser user interface on top of `microbox.sh`. All OS work is still done by the
shell script; the Python server (standard library only) just calls it.

```bash
sudo python3 web/server.py        # then open http://127.0.0.1:8765
```

- Start boxes with a form (or one-click demo presets)
- Live RAM and CPU bars for every running box, with a **Stop** button
- Output of recent runs and the MicroBox log

The server listens only on `127.0.0.1`, so it is not reachable from other computers.

## How it works

```
sudo ./microbox.sh run -m 64M -c 30 /bin/sh
        |
        |- 1. create cgroup /sys/fs/cgroup/microbox_<ID>
        |     write memory.max, memory.swap.max, cpu.max, pids.max
        |- 2. move the process into the cgroup (children inherit it)
        |- 3. unshare: new PID, mount, UTS, IPC and network namespaces
        |- 4. chroot into rootfs/, mount /proc and /tmp, set hostname
        |- 5. exec the command (it becomes PID 1 in the box)
        |- 6. on exit: read memory.events, memory.peak, cpu.stat, pids.events
        |     print the report and write the log
        '- 7. remove the cgroup
```

## Project structure

```
Project(Microbox)/
|- microbox.sh            main tool (run, list, stop, logs)
|- scripts/
|  |- setup_rootfs.sh     builds the root file system
|  '- demo.sh             step-by-step feature demo
|- web/
|  |- server.py           dashboard server (Python standard library)
|  '- index.html          dashboard page
|- rootfs/                box file system (generated, not in Git)
|- logs/microbox.log      run history (generated, not in Git)
'- README.md
```

## Limitations

- Needs root; it does not use user namespaces (rootless mode).
- The box has no network at all, or the full host network; there is no virtual network (veth) yet.
- The root file system is shared between boxes and is writable (no copy-on-write layers).
- Only Linux with cgroup v2.
