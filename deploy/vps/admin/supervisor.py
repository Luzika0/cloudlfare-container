#!/usr/bin/env python3
"""Supervise the Go Admin API, Go WebSocket gateway, and Python RAM autoscaler.

The API is started and health-checked before the gateway so SQLite schema
initialization and the VLESS UUID file are ready before gateway admission.
"""
import os
from pathlib import Path
import signal
import subprocess
import time
from urllib.request import urlopen

from autoscaler import start_background

STOPPING = False
API_COMMAND = ["/app/pncam-admin-api"]
GATEWAY_COMMAND = ["/app/pncam-gateway"]


def request_stop(_signum, _frame):
    global STOPPING
    STOPPING = True


def go_environment(command, root=Path("/sys/fs/cgroup")):
    """Respect explicit settings, affinity and Docker v1/v2 budgets on each launch."""
    env = os.environ.copy()
    def read(path):
        try:
            return (root / path).read_text().strip()
        except OSError:
            return ""
    try:
        cores = len(os.sched_getaffinity(0))
        quota = read("cpu.max")
        q, period = quota.split() if quota else (read("cpu/cpu.cfs_quota_us"), read("cpu/cpu.cfs_period_us"))
        if q and q != "max" and int(q) > 0 and int(period) > 0:
            cores = min(cores, (int(q) + int(period) - 1) // int(period))
        env.setdefault("GOMAXPROCS", str(max(1, cores)))
    except (AttributeError, OSError, ValueError):
        pass
    try:
        limit = int(read("memory.max") or read("memory/memory.limit_in_bytes"))
        # Shared container also runs Python, SQLite and native allocations.
        if 64 * 2**20 <= limit < 2**50:
            percent = 50 if command == GATEWAY_COMMAND else 20
            env.setdefault("GOMEMLIMIT", str(limit * percent // 100))
    except ValueError:
        pass
    return env


def launch(name, command):
    print("Starting %s: %s" % (name, " ".join(command)), flush=True)
    return subprocess.Popen(command, stdin=subprocess.DEVNULL, env=go_environment(command))


def wait_for_api(process, timeout):
    deadline = time.monotonic() + timeout
    while not STOPPING and time.monotonic() < deadline:
        if process.poll() is not None:
            return False
        try:
            with urlopen("http://127.0.0.1:8081/health", timeout=1) as response:
                if response.status == 200:
                    return True
        except Exception:
            pass
        time.sleep(0.25)
    return False


def stop_child(process, name):
    if process is None or process.poll() is not None:
        return
    print("Stopping %s" % name, flush=True)
    process.terminate()
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        print("%s did not stop; killing it" % name, flush=True)
        process.kill()
        process.wait()


def start_api():
    delay = 1
    while not STOPPING:
        try:
            process = launch("Go Admin API", API_COMMAND)
        except OSError as error:
            print("Could not start Go Admin API: %s" % error, flush=True)
            process = None
        if process is not None and wait_for_api(process, 30):
            print("Go Admin API is healthy; starting WebSocket gateway", flush=True)
            return process
        if process is not None:
            code = process.poll()
            print("Go Admin API did not become healthy (exit=%s)" % code, flush=True)
            stop_child(process, "Go Admin API")
        if not STOPPING:
            time.sleep(delay)
            delay = min(delay * 2, 30)
    return None


def main():
    signal.signal(signal.SIGTERM, request_stop)
    signal.signal(signal.SIGINT, request_stop)

    try:
        start_background()
    except Exception as error:
        print("Could not start Python RAM autoscaler: %s" % error, flush=True)

    api = start_api()
    if STOPPING:
        stop_child(api, "Go Admin API")
        return

    try:
        gateway = launch("Go WebSocket gateway", GATEWAY_COMMAND)
    except OSError as error:
        print("Could not start Go WebSocket gateway: %s" % error, flush=True)
        gateway = None

    children = {
        "Go Admin API": {"process": api, "command": API_COMMAND, "started": time.monotonic(), "retry_at": 0, "delay": 1},
        "Go WebSocket gateway": {"process": gateway, "command": GATEWAY_COMMAND, "started": time.monotonic(), "retry_at": 0, "delay": 1},
    }

    try:
        while not STOPPING:
            now = time.monotonic()
            for name, child in children.items():
                process = child["process"]
                if process is not None and process.poll() is None:
                    continue
                if process is not None:
                    runtime = now - child["started"]
                    if runtime >= 30:
                        child["delay"] = 1
                    else:
                        child["delay"] = min(child["delay"] * 2, 30)
                    print("%s exited with status %s" % (name, process.returncode), flush=True)
                    child["process"] = None
                    child["retry_at"] = now + child["delay"]
                if now < child["retry_at"]:
                    continue
                try:
                    replacement = launch(name, child["command"])
                except OSError as error:
                    print("Could not restart %s: %s" % (name, error), flush=True)
                    child["retry_at"] = time.monotonic() + child["delay"]
                    child["delay"] = min(child["delay"] * 2, 30)
                    continue
                if name == "Go Admin API" and not wait_for_api(replacement, 10):
                    print("Restarted Go Admin API did not become healthy", flush=True)
                    stop_child(replacement, name)
                    child["retry_at"] = time.monotonic() + child["delay"]
                    child["delay"] = min(child["delay"] * 2, 30)
                    continue
                child["process"] = replacement
                child["started"] = time.monotonic()
                child["retry_at"] = 0
            time.sleep(0.5)
    finally:
        for name, child in children.items():
            stop_child(child["process"], name)
        print("VPS admin supervisor stopped", flush=True)


if __name__ == "__main__":
    main()
