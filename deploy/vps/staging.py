"""Generate an isolated loopback smoke stack from a clean checkout (requires PyYAML).

Run python3 staging.py /tmp/pncam-test-XXXX with a new directory name.
Use only on a dedicated staging host with spare build capacity and free
172.29.251.0/24 and port 18443. Build jobs are outside runtime limits.
Keep the generated directory private. Its compose file contains test secrets.
"""
import json
from pathlib import Path
import re
import secrets
import sys
import uuid

import yaml

ROOT = Path(__file__).resolve().parent


def generate(directory):
    target = Path(directory).resolve()
    if ROOT == target or ROOT in target.parents:
        raise ValueError("Use a new directory outside deploy/vps")
    target.mkdir(mode=0o700, exist_ok=False)
    project = "pncam-smoke-" + secrets.token_hex(6)
    raw = (ROOT / "docker-compose.yml").read_text()
    raw = raw.replace("172.20.0.0/16", "172.29.251.0/24").replace("172.20.0.", "172.29.251.")
    # Resolve defaults ourselves. Never interpolate a shell or production .env.
    raw = re.sub(r"\$\{\w+:-([^}]*)\}", lambda m: m[1], raw)
    raw = re.sub(r"\$\{\w+:\?[^}]*\}", "unused", raw)
    config = yaml.safe_load(raw)
    config["name"] = project
    services = config["services"]
    del services["docker-proxy"], config["networks"]["docker-control"]
    admin = services["admin"]
    del admin["depends_on"]
    admin["networks"] = ["private"]
    admin["volumes"] = ["admin_data:/data", "vless_data:/data-vpn"]
    admin["environment"] = dict(
        DOMAIN="localhost", BOOTSTRAP_UUID=str(uuid.uuid4()),
        SETUP_TOKEN=secrets.token_hex(24), CUSTOMER_SERVICE_HMAC_SECRET=secrets.token_hex(32),
        TRUSTED_PROXY_IP="172.29.251.54", VPN_WS_HOST="container",
        DATA_DIR="/data", ENGINE_UUID_FILE="/data-vpn/engine-uuid",
        VLESS_UUID_FILE="/data-vpn/vless-uuids", PNCAM_AUTOSCALE_ENABLED="0",
        PNCAM_SERVER_MAX_CONNECTIONS="32")
    warp = services["warp"]
    del warp["volumes"]
    warp["environment"] = {"WARP_ENABLED": "0"}
    vpn = services["vpn"]
    del vpn["env_file"]
    vpn["environment"].update(PNCAM_SERVER_MAX_CONNECTIONS="32",
                              PNCAM_SERVER_MAX_CONNECTIONS_PER_IP="16",
                              PNCAM_SERVER_MAX_TLS_HANDSHAKES="8")
    caddy = services["caddy"]
    caddy["environment"] = {"DOMAIN": "localhost"}
    caddy["ports"] = ["127.0.0.1:18443:443"]
    caddy["volumes"][0] = str(ROOT / "Caddyfile") + ":/etc/caddy/Caddyfile:ro"
    limits = {"admin": ("0.20", "128m"), "vpn": ("0.20", "128m"),
              "caddy": ("0.10", "96m"), "dns-cache": ("0.05", "48m"),
              "warp": ("0.05", "48m")}
    for name, service in services.items():
        del service["container_name"]
        service["restart"] = "no"
        service["cpus"], service["mem_limit"] = limits[name]
        service["pids_limit"] = min(service.get("pids_limit", 64), 64)
        service["logging"] = {"driver": "json-file", "options": {"max-size": "5m", "max-file": "2"}}
        if "build" in service:
            service["build"]["context"] = str(ROOT / service["build"]["context"])
            service["image"] = project + "-" + name + ":local"
    data = json.dumps(config, indent=2)
    if any(item in data for item in ("$", "docker.sock", "docker-proxy", ".env", "172.20.0.")):
        raise ValueError("Unsafe or unresolved Compose setting")
    (target / "compose.json").write_text(data + "\n")
    return config


if __name__ == "__main__":
    generate(sys.argv[1])
