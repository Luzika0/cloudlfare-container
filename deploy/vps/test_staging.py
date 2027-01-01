import json
from pathlib import Path
import tempfile
import unittest

from staging import generate


class SmokeStack(unittest.TestCase):
    def test_isolation(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "one"
            first = generate(path)
            self.assertEqual(json.loads((path / "compose.json").read_text()), first)
            self.assertEqual(path.stat().st_mode & 0o777, 0o700)
            with self.assertRaises(FileExistsError):
                generate(path)
            second = generate(Path(tmp) / "two")
            self.assertNotEqual(first["name"], second["name"])
            services = first["services"]
            self.assertEqual(set(services), {"admin", "vpn", "warp", "dns-cache", "caddy"})
            self.assertTrue(all(v is None for v in first["volumes"].values()))
            self.assertEqual([p for s in services.values() for p in s.get("ports", [])],
                             ["127.0.0.1:18443:443"])
            self.assertLessEqual(sum(float(s["cpus"]) for s in services.values()), 0.61)
            self.assertLessEqual(sum(int(s["mem_limit"][:-1]) for s in services.values()), 448)
            for name, service in services.items():
                self.assertNotIn("container_name", service)
                self.assertNotIn("env_file", service)
                if "build" in service:
                    self.assertTrue(service["image"].startswith(first["name"]))
                for mount in service.get("volumes", []):
                    self.assertTrue(mount.split(":")[0] in first["volumes"]
                                    or mount.endswith("/Caddyfile:/etc/caddy/Caddyfile:ro"))
            env = services["admin"]["environment"]
            self.assertEqual(env["TRUSTED_PROXY_IP"], services["caddy"]["networks"]["private"]["ipv4_address"])
            self.assertEqual(services["warp"]["dns"], [services["dns-cache"]["networks"]["private"]["ipv4_address"]])
            self.assertNotEqual(env["BOOTSTRAP_UUID"], second["services"]["admin"]["environment"]["BOOTSTRAP_UUID"])


if __name__ == "__main__":
    unittest.main()
