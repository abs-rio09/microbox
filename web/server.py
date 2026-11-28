#!/usr/bin/env python3
"""
MicroBox Web Dashboard
----------------------
A small web user interface on top of microbox.sh.
All the real OS work (namespaces, chroot, cgroups) is still done by the
shell script; this server only calls it and shows the results.

Run:   sudo python3 web/server.py [port]
Open:  http://127.0.0.1:8765

Uses only the Python standard library (no pip install needed).
"""
import json
import os
import re
import subprocess
import sys
import threading
import time
from collections import OrderedDict
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

WEB_DIR = os.path.dirname(os.path.abspath(__file__))
BASE_DIR = os.path.dirname(WEB_DIR)
MICROBOX = os.path.join(BASE_DIR, "microbox.sh")
INDEX_HTML = os.path.join(WEB_DIR, "index.html")

HOST = "127.0.0.1"          # only reachable from this computer
PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8765

ID_RE = re.compile(r"^[0-9a-f]{4}$")
MEM_RE = re.compile(r"^[0-9]+[KMG]?$")
MAX_RUNS = 15               # how many recent runs to remember
MAX_LINES = 300             # output lines kept per run

runs = OrderedDict()        # box id -> {"cmd", "lines", "done", "status", "started"}
runs_lock = threading.Lock()


# ----------------------------------------------------------------------
# Calling microbox.sh
# ----------------------------------------------------------------------
def microbox(*args, timeout=15):
    """Run a short microbox.sh command and return (exit_code, output)."""
    r = subprocess.run(["bash", MICROBOX, *args],
                       capture_output=True, text=True, timeout=timeout)
    return r.returncode, (r.stdout + r.stderr).strip()


def collect_output(box_id, proc):
    """Background thread: store the box output until it exits."""
    for line in proc.stdout:
        with runs_lock:
            lines = runs[box_id]["lines"]
            lines.append(line.rstrip("\n"))
            del lines[:-MAX_LINES]
    proc.wait()
    with runs_lock:
        runs[box_id]["done"] = True
        runs[box_id]["status"] = proc.returncode


def start_box(mem, cpu, pids, timeout, net, cmd):
    """Start a box in the background and return its ID."""
    args = ["bash", MICROBOX, "run", "-m", mem, "-c", str(cpu),
            "-p", str(pids), "-t", str(timeout)]
    if net:
        args.append("-N")
    args += ["/bin/sh", "-c", cmd]

    proc = subprocess.Popen(args, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, bufsize=1)
    first = proc.stdout.readline()            # "[MicroBox] Box 3fa2 started: ..."
    match = re.search(r"Box ([0-9a-f]{4}) started", first)
    if not match:
        rest = proc.stdout.read()
        proc.wait()
        raise ValueError((first + rest).strip() or "box failed to start")

    box_id = match.group(1)
    with runs_lock:
        runs[box_id] = {"cmd": cmd, "lines": [first.rstrip("\n")],
                        "done": False, "status": None, "started": time.time()}
        while len(runs) > MAX_RUNS:
            runs.popitem(last=False)          # forget the oldest run
    threading.Thread(target=collect_output, args=(box_id, proc), daemon=True).start()
    return box_id


# ----------------------------------------------------------------------
# Input validation
# ----------------------------------------------------------------------
def int_in_range(value, low, high, name):
    try:
        n = int(value)
    except (TypeError, ValueError):
        raise ValueError(f"{name} must be a number")
    if not low <= n <= high:
        raise ValueError(f"{name} must be {low}-{high}")
    return n


def parse_run_request(data):
    mem = str(data.get("mem", "100M")).strip().upper()
    if not MEM_RE.match(mem):
        raise ValueError("memory must look like 64M or 1G")
    cpu = int_in_range(data.get("cpu", 50), 1, 100, "CPU")
    pids = int_in_range(data.get("pids", 64), 1, 1000, "PIDS")
    timeout = int_in_range(data.get("timeout", 0), 0, 3600, "time limit")
    cmd = str(data.get("cmd", "")).strip()
    if not cmd or len(cmd) > 500:
        raise ValueError("command must be 1-500 characters")
    return mem, cpu, pids, timeout, bool(data.get("net")), cmd


# ----------------------------------------------------------------------
# HTTP handler
# ----------------------------------------------------------------------
class Handler(BaseHTTPRequestHandler):
    def send_json(self, obj, code=200):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def read_json(self):
        length = int(self.headers.get("Content-Length", 0))
        if length > 10_000:
            raise ValueError("request too large")
        return json.loads(self.rfile.read(length) or b"{}")

    def do_GET(self):
        try:
            if self.path == "/":
                with open(INDEX_HTML, "rb") as f:
                    body = f.read()
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            elif self.path == "/api/boxes":
                code, out = microbox("list", "-j")
                if code != 0:
                    raise RuntimeError(out)
                self.send_json(json.loads(out))
            elif self.path == "/api/runs":
                with runs_lock:
                    data = [{"id": i, "cmd": r["cmd"], "lines": list(r["lines"]),
                             "done": r["done"], "status": r["status"]}
                            for i, r in reversed(runs.items())]
                self.send_json(data)
            elif self.path == "/api/logs":
                _, out = microbox("logs", "30")
                self.send_json({"lines": out.splitlines()})
            else:
                self.send_json({"error": "not found"}, 404)
        except Exception as e:                # report errors to the page
            self.send_json({"error": str(e)}, 500)

    def do_POST(self):
        try:
            data = self.read_json()
            if self.path == "/api/run":
                box_id = start_box(*parse_run_request(data))
                self.send_json({"id": box_id})
            elif self.path == "/api/stop":
                box_id = str(data.get("id", ""))
                if not ID_RE.match(box_id):
                    raise ValueError("invalid box ID")
                code, out = microbox("stop", box_id)
                self.send_json({"ok": code == 0, "message": out}, 200 if code == 0 else 400)
            else:
                self.send_json({"error": "not found"}, 404)
        except ValueError as e:
            self.send_json({"error": str(e)}, 400)
        except Exception as e:
            self.send_json({"error": str(e)}, 500)

    def log_message(self, fmt, *args):       # keep the terminal quiet
        pass


def main():
    if os.geteuid() != 0:
        sys.exit("Error: run with sudo  ->  sudo python3 web/server.py")
    try:
        server = ThreadingHTTPServer((HOST, PORT), Handler)
    except OSError:
        sys.exit(f"Error: port {PORT} is already in use. "
                 f"Try another one: sudo python3 web/server.py {PORT + 1}")
    print(f"[MicroBox] Dashboard running at http://{HOST}:{PORT}  (Ctrl+C to stop)")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n[MicroBox] Dashboard stopped.")


if __name__ == "__main__":
    main()
