import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROFILE = """[Interface]
PrivateKey = example==
Address = 172.16.0.2/32, fd01::2/128
MTU = 1280
[Peer]
PublicKey = example==
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = engage.cloudflareclient.com:2408
"""


class IPv4Tests(unittest.TestCase):
    def convert(self, profile):
        return subprocess.run(["awk", "-f", ROOT / "ipv4.awk"], input=profile,
                              capture_output=True, text=True)

    def test_profile(self):
        result = self.convert(PROFILE)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, PROFILE.replace(", fd01::2/128", "").replace(", ::/0", ""))

    def test_fail_closed(self):
        for profile in (PROFILE.replace("0.0.0.0/0", "10.0.0.0/8"),
                        PROFILE.replace("engage.cloudflareclient.com", "[2001:db8::1]"),
                        PROFILE.replace("172.16.0.2/32", "fd01::3/128"),
                        PROFILE + "AllowedIPs = ::/0\n"):
            self.assertNotEqual(self.convert(profile).returncode, 0)

    def check_health(self, mode, disabled="1", trace="on", warp="1"):
        with tempfile.TemporaryDirectory() as tmp:
            for program, script in {
                "ip": 'echo "$@" >> "$LOG"; echo "dev wg0"',
                "cat": 'echo "$DISABLED"',
                "curl": 'echo "$@" >> "$LOG"; echo "warp=$TRACE"',
            }.items():
                path = Path(tmp, program)
                path.write_text("#!/bin/sh\n" + script + "\n")
                path.chmod(0o700)
            log = Path(tmp, "calls")
            log.touch()
            env = dict(os.environ, PATH=tmp + ":" + os.environ["PATH"], LOG=str(log),
                       WARP_ENABLED=warp, PNCAM_IPV4_ONLY=mode, DISABLED=disabled, TRACE=trace)
            result = subprocess.run(["sh", ROOT / "healthcheck.sh"], env=env)
            return result.returncode, log.read_text()

    def test_ipv4(self):
        status, calls = self.check_health("1")
        self.assertEqual(status, 0)
        self.assertIn("-4fsS", calls)
        self.assertNotIn("-6", calls)
        self.assertNotEqual(self.check_health("1", trace="off")[0], 0)
        for warp in ("0", "1"):
            self.assertNotEqual(self.check_health("1", disabled="0", warp=warp)[0], 0)

    def test_dual_stack(self):
        status, calls = self.check_health("0", disabled="0")
        self.assertEqual(status, 0)
        self.assertIn("-6fsS", calls)
