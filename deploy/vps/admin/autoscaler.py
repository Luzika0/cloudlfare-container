#!/usr/bin/env python3
"""Host-aware, in-place Docker memory limit autoscaler for the VPS stack.

Only the three allow-listed application containers are managed. It never creates,
removes, restarts, or scales containers; it changes their live memory ceilings.
"""
import http.client
import json
import os
import threading
import time
import urllib.parse

MIB = 1024 * 1024
TARGETS = {
    "pncam-vps-admin": "PNCAM_AUTOSCALE_ADMIN_MAX_MB",
    "pncam-vless": "PNCAM_AUTOSCALE_VPN_MAX_MB",
    "pncam-vps-caddy": "PNCAM_AUTOSCALE_CADDY_MAX_MB",
}


def env_int(name, default, minimum=1):
    try:
        return max(minimum, int(os.environ.get(name, str(default))))
    except (TypeError, ValueError):
        return default


def read_available_memory(path="/host/proc/meminfo"):
    """Return MemAvailable in bytes; fail closed if the host value is unavailable."""
    values = {}
    with open(path, "r", encoding="ascii") as stream:
        for line in stream:
            key, sep, value = line.partition(":")
            if sep and key in ("MemAvailable", "MemFree", "Buffers", "Cached"):
                try:
                    values[key] = int(value.strip().split()[0]) * 1024
                except (ValueError, IndexError):
                    continue
    if "MemAvailable" in values:
        return values["MemAvailable"]
    required = ("MemFree", "Buffers", "Cached")
    if all(key in values for key in required):
        return sum(values[key] for key in required)
    raise RuntimeError("Host memory availability is not readable; refusing to scale")


class DockerAPI:
    def __init__(self, address=None, timeout=5):
        address = address or os.environ.get("DOCKER_HOST", "tcp://docker-proxy:2375")
        parsed = urllib.parse.urlsplit(address)
        if parsed.scheme != "tcp" or not parsed.hostname or not parsed.port:
            raise ValueError("Autoscaler requires a tcp:// Docker API proxy")
        self.host, self.port, self.timeout = parsed.hostname, parsed.port, timeout

    def request(self, method, path):
        connection = http.client.HTTPConnection(self.host, self.port, timeout=self.timeout)
        try:
            connection.request(method, "/v1.44" + path)
            response = connection.getresponse()
            payload = response.read(1024 * 1024)
            if response.status < 200 or response.status >= 300:
                raise RuntimeError("Docker API HTTP %s: %s" % (
                    response.status, payload.decode("utf-8", "replace")[:300]))
            if not payload:
                return {}
            return json.loads(payload.decode("utf-8"))
        finally:
            connection.close()

    def stats(self, name):
        return self.request("GET", "/containers/%s/stats?stream=false" % urllib.parse.quote(name, safe=""))

    def inspect(self, name):
        return self.request("GET", "/containers/%s/json" % urllib.parse.quote(name, safe=""))

    def update_memory(self, name, memory_bytes):
        query = urllib.parse.urlencode({"memory": int(memory_bytes)})
        return self.request("POST", "/containers/%s/update?%s" % (
            urllib.parse.quote(name, safe=""), query))


def docker_memory_usage(stats):
    memory = stats.get("memory_stats") or {}
    usage = int(memory.get("usage") or 0)
    # Docker's CLI excludes inactive file cache. Match that behavior where possible.
    detail = memory.get("stats") or {}
    cache = int(detail.get("inactive_file") or detail.get("cache") or 0)
    return max(0, usage - min(usage, cache))


class MemoryAutoscaler:
    def __init__(self, docker=None, meminfo_path="/host/proc/meminfo",
                 environ=None, clock=None, logger=print):
        self.docker = docker or DockerAPI()
        self.meminfo_path = meminfo_path
        self.environ = environ if environ is not None else os.environ
        self.clock = clock or time.monotonic
        self.log = logger
        self.interval = self._int("PNCAM_AUTOSCALE_INTERVAL_SECONDS", 15)
        self.reserve = self._int("PNCAM_AUTOSCALE_HOST_RESERVE_MB", 256) * MIB
        self.headroom = self._int("PNCAM_AUTOSCALE_HEADROOM_MB", 128) * MIB
        self.step = self._int("PNCAM_AUTOSCALE_STEP_MB", 64) * MIB
        self.up_percent = self._int("PNCAM_AUTOSCALE_UP_PERCENT", 75)
        self.down_percent = self._int("PNCAM_AUTOSCALE_DOWN_PERCENT", 35)
        self.up_samples = self._int("PNCAM_AUTOSCALE_UP_SAMPLES", 3)
        self.down_seconds = self._int("PNCAM_AUTOSCALE_DOWN_SECONDS", 900)
        self.cooldown = self._int("PNCAM_AUTOSCALE_COOLDOWN_SECONDS", 300)
        self.maxima = {
            name: self._int(variable, default) * MIB
            for name, variable, default in (
                ("pncam-vps-admin", "PNCAM_AUTOSCALE_ADMIN_MAX_MB", 192),
                ("pncam-vless", "PNCAM_AUTOSCALE_VPN_MAX_MB", 512),
                ("pncam-vps-caddy", "PNCAM_AUTOSCALE_CADDY_MAX_MB", 256),
            )
        }
        self.minimums = {
            "pncam-vps-admin": self._int("PNCAM_AUTOSCALE_ADMIN_MIN_MB", 96) * MIB,
            "pncam-vless": self._memory_limit_bytes(
                self.environ.get("PNCAM_AUTOSCALE_VPN_MIN_MB", self.environ.get("VPN_MEMORY_LIMIT", "256m"))),
            "pncam-vps-caddy": self._int("PNCAM_AUTOSCALE_CADDY_MIN_MB", 160) * MIB,
        }
        for name in self.maxima:
            self.maxima[name] = max(self.maxima[name], self.minimums[name])
        self.high_counts = {name: 0 for name in TARGETS}
        self.low_since = {name: None for name in TARGETS}
        self.last_change = {name: 0 for name in TARGETS}
        self.lock = threading.Lock()

    def _int(self, name, default):
        try:
            return max(1, int(self.environ.get(name, default)))
        except (TypeError, ValueError):
            return default

    @staticmethod
    def _memory_limit_bytes(value):
        text = str(value).strip().lower()
        multiplier = MIB
        if text.endswith("g"):
            multiplier = 1024 * MIB
            text = text[:-1]
        elif text.endswith("m"):
            text = text[:-1]
        return max(1, int(float(text) * multiplier))

    def sample(self, name):
        stats = self.docker.stats(name)
        inspect = self.docker.inspect(name)
        if inspect.get("State", {}).get("Status") != "running":
            return None
        limit = int((inspect.get("HostConfig") or {}).get("Memory") or 0)
        if limit <= 0:
            return None
        usage = docker_memory_usage(stats)
        return usage, limit

    def tick(self, now=None, available_bytes=None):
        """Run one deterministic scaling pass; exposed separately for unit tests."""
        now = self.clock() if now is None else now
        if available_bytes is None:
            available_bytes = read_available_memory(self.meminfo_path)
        results = []
        with self.lock:
            for name, maximum in self.maxima.items():
                try:
                    sample = self.sample(name)
                    if sample is None:
                        self.high_counts[name] = 0
                        self.low_since[name] = None
                        continue
                    usage, current = sample
                    minimum = min(current, self.minimums[name])
                    percent = (usage * 100) // current
                    changed = False

                    if percent >= self.up_percent and current < maximum:
                        self.high_counts[name] += 1
                        self.low_since[name] = None
                        if (self.high_counts[name] >= self.up_samples
                                and now - self.last_change[name] >= self.cooldown):
                            required = self.reserve + self.headroom + self.step
                            if available_bytes >= required:
                                new_limit = min(maximum, current + self.step)
                                self.docker.update_memory(name, new_limit)
                                available_bytes -= (new_limit - current)
                                self.last_change[name] = now
                                self.high_counts[name] = 0
                                changed = True
                                self.log("%s memory limit increased: %d -> %d MiB (usage %d%%)" % (
                                    name, current // MIB, new_limit // MIB, percent))
                            else:
                                self.log("%s needs more RAM, but host headroom is insufficient; not increasing limits" % name)
                                self.high_counts[name] = 0
                    else:
                        self.high_counts[name] = 0

                    if not changed and percent <= self.down_percent and current > minimum:
                        if self.low_since[name] is None:
                            self.low_since[name] = now
                        elif (now - self.low_since[name] >= self.down_seconds
                              and now - self.last_change[name] >= self.cooldown):
                            new_limit = max(minimum, current - self.step)
                            if usage < new_limit * 0.60:
                                self.docker.update_memory(name, new_limit)
                                self.last_change[name] = now
                                self.low_since[name] = now
                                changed = True
                                self.log("%s memory limit decreased: %d -> %d MiB (usage %d%%)" % (
                                    name, current // MIB, new_limit // MIB, percent))
                    elif percent > self.down_percent:
                        self.low_since[name] = None

                    results.append({"container": name, "usage_bytes": usage,
                                    "limit_bytes": current, "usage_percent": percent,
                                    "changed": changed})
                except Exception as error:
                    self.log("Autoscaler skipped %s: %s" % (name, error))
        return results

    def run_forever(self):
        self.log("VPS RAM autoscaler started; targets: admin, Trojan-RS VPN, and Caddy")
        while True:
            try:
                self.tick()
            except Exception as error:
                self.log("Autoscaler pass skipped: %s" % error)
            time.sleep(self.interval)


def start_background():
    enabled = os.environ.get("PNCAM_AUTOSCALE_ENABLED", "1").strip().lower()
    if enabled not in ("1", "true", "yes", "on"):
        print("VPS RAM autoscaler is disabled", flush=True)
        return None
    scaler = MemoryAutoscaler()
    thread = threading.Thread(target=scaler.run_forever, name="vps-ram-autoscaler", daemon=True)
    thread.start()
    return thread
