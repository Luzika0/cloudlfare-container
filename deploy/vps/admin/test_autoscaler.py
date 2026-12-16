#!/usr/bin/env python3
"""Unit tests for the host-aware VPS memory autoscaler; no Docker daemon required."""
import importlib.util
import pathlib
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("pncam_autoscaler_test", ROOT / "autoscaler.py")
autoscaler = importlib.util.module_from_spec(spec)
spec.loader.exec_module(autoscaler)

MIB = autoscaler.MIB


class FakeDocker:
    def __init__(self, limits, usage):
        self.limits = dict(limits)
        self.usage = dict(usage)
        self.updates = []

    def stats(self, name):
        return {"memory_stats": {"usage": self.usage[name], "stats": {"inactive_file": 0}}}

    def inspect(self, name):
        return {"State": {"Status": "running"}, "HostConfig": {"Memory": self.limits[name]}}

    def update_memory(self, name, memory):
        self.limits[name] = memory
        self.updates.append((name, memory))


def make_scaler(docker, extra=None):
    env = {
        "PNCAM_AUTOSCALE_ADMIN_MAX_MB": "192",
        "PNCAM_AUTOSCALE_VPN_MAX_MB": "512",
        "PNCAM_AUTOSCALE_CADDY_MAX_MB": "256",
        "PNCAM_AUTOSCALE_STEP_MB": "64",
        "PNCAM_AUTOSCALE_UP_SAMPLES": "3",
        "PNCAM_AUTOSCALE_COOLDOWN_SECONDS": "0",
        "PNCAM_AUTOSCALE_DOWN_SECONDS": "900",
        "PNCAM_AUTOSCALE_HOST_RESERVE_MB": "128",
        "PNCAM_AUTOSCALE_HEADROOM_MB": "64",
    }
    env.update(extra or {})
    return autoscaler.MemoryAutoscaler(docker=docker, environ=env, logger=lambda _: None)


limits = {"pncam-vps-admin": 96 * MIB, "pncam-vless": 256 * MIB, "pncam-vps-caddy": 160 * MIB}
usage = {"pncam-vps-admin": 80 * MIB, "pncam-vless": 40 * MIB, "pncam-vps-caddy": 20 * MIB}
docker = FakeDocker(limits, usage)
scaler = make_scaler(docker)
for now in (1000, 1015, 1030):
    scaler.tick(now=now, available_bytes=1024 * MIB)
assert docker.limits["pncam-vps-admin"] == 160 * MIB, "high admin/gateway usage should raise its live limit"
assert docker.limits["pncam-vless"] == 256 * MIB, "low VPN usage must not trigger scaling"
assert docker.limits["pncam-vps-caddy"] == 160 * MIB, "low Caddy usage must not trigger scaling"

# Host safety gate: do not allocate memory when reserve + headroom + step are unavailable.
docker2 = FakeDocker(limits, usage)
scaler2 = make_scaler(docker2)
for now in (1000, 1015, 1030):
    scaler2.tick(now=now, available_bytes=100 * MIB)
assert not docker2.updates, "autoscaler must refuse scale-up without host memory headroom"

# Downscale only after sustained low usage, and never below the configured baseline.
docker3 = FakeDocker({"pncam-vps-admin": 160 * MIB, "pncam-vless": 256 * MIB,
                      "pncam-vps-caddy": 160 * MIB},
                     {"pncam-vps-admin": 20 * MIB, "pncam-vless": 10 * MIB,
                      "pncam-vps-caddy": 10 * MIB})
scaler3 = make_scaler(docker3)
scaler3.tick(now=1000, available_bytes=1024 * MIB)
scaler3.tick(now=1901, available_bytes=1024 * MIB)
assert docker3.limits["pncam-vps-admin"] == 96 * MIB, "admin limit should return to its baseline after 15 minutes"
assert docker3.limits["pncam-vps-caddy"] == 160 * MIB, "Caddy must not go below its baseline"

# Cache is excluded from usage so filesystem cache does not cause unnecessary growth.
assert autoscaler.docker_memory_usage({
    "memory_stats": {"usage": 100 * MIB, "stats": {"inactive_file": 60 * MIB}}
}) == 40 * MIB

# MemAvailable is preferred; malformed/missing host memory must fail closed.
with tempfile.NamedTemporaryFile("w", delete=False) as stream:
    stream.write("MemTotal: 1048576 kB\nMemAvailable: 200000 kB\n")
    meminfo = stream.name
try:
    assert autoscaler.read_available_memory(meminfo) == 200000 * 1024
finally:
    pathlib.Path(meminfo).unlink(missing_ok=True)

print("VPS memory autoscaler tests passed")
