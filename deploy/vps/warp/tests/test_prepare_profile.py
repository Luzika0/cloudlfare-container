import importlib.util
import tempfile
import unittest
from pathlib import Path

PROFILE_MODULE = Path(__file__).resolve().parents[1] / "prepare-profile.py"
SPEC = importlib.util.spec_from_file_location("prepare_profile", PROFILE_MODULE)
prepare_profile = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(prepare_profile)
normalize = prepare_profile.normalize


class DualStackProfileTests(unittest.TestCase):
    def normalize_text(self, source: str) -> str:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "source.conf"
            path.write_text(source, encoding="utf-8")
            return normalize(str(path))

    def test_normalizes_multi_line_wgcf_profile_and_removes_dns(self):
        source = """[Interface]
PrivateKey = private-value
Address = 172.16.0.2/32
Address = fd01:5ca1:ab1e::1234/128
DNS = 1.1.1.1, 2606:4700:4700::1111
MTU = 1280
[Peer]
PublicKey = public-value
AllowedIPs = 0.0.0.0/0
AllowedIPs = ::/0
Endpoint = engage.cloudflareclient.com:2408
"""
        result = self.normalize_text(source)
        self.assertIn("Address = 172.16.0.2/32, fd01:5ca1:ab1e::1234/128", result)
        self.assertIn("AllowedIPs = 0.0.0.0/0, ::/0", result)
        self.assertNotIn("DNS =", result)
        self.assertEqual(result.count("Address ="), 1)
        self.assertEqual(result.count("AllowedIPs ="), 1)

    def test_accepts_comma_separated_wgcf_profile(self):
        source = """[Interface]
PrivateKey = private-value
Address = 172.16.0.2/32, fd01:5ca1:ab1e::1234/128
[Peer]
PublicKey = public-value
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = engage.cloudflareclient.com:2408
"""
        result = self.normalize_text(source)
        self.assertIn("Address = 172.16.0.2/32, fd01:5ca1:ab1e::1234/128", result)

    def test_rejects_missing_private_key(self):
        source = """[Interface]
Address = 172.16.0.2/32, 2606:4700::1/128
[Peer]
PublicKey = public-value
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = engage.cloudflareclient.com:2408
"""
        with self.assertRaisesRegex(ValueError, "PrivateKey"):
            self.normalize_text(source)

    def test_rejects_missing_peer_public_key_or_endpoint(self):
        missing_public_key = """[Interface]
PrivateKey = private-value
Address = 172.16.0.2/32, 2606:4700::1/128
[Peer]
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = engage.cloudflareclient.com:2408
"""
        missing_endpoint = """[Interface]
PrivateKey = private-value
Address = 172.16.0.2/32, 2606:4700::1/128
[Peer]
PublicKey = public-value
AllowedIPs = 0.0.0.0/0, ::/0
"""
        with self.assertRaisesRegex(ValueError, "PublicKey"):
            self.normalize_text(missing_public_key)
        with self.assertRaisesRegex(ValueError, "Endpoint"):
            self.normalize_text(missing_endpoint)

    def test_rejects_ipv4_only_profile(self):
        source = """[Interface]
PrivateKey = private-value
Address = 172.16.0.2/32
[Peer]
PublicKey = public-value
AllowedIPs = 0.0.0.0/0
Endpoint = engage.cloudflareclient.com:2408
"""
        with self.assertRaisesRegex(ValueError, "both IPv4 and IPv6"):
            self.normalize_text(source)

    def test_rejects_missing_ipv6_default_route(self):
        source = """[Interface]
PrivateKey = private-value
Address = 172.16.0.2/32, fd01:5ca1:ab1e::1234/128
[Peer]
PublicKey = public-value
AllowedIPs = 0.0.0.0/0
Endpoint = engage.cloudflareclient.com:2408
"""
        with self.assertRaisesRegex(ValueError, "both 0.0.0.0/0 and ::/0"):
            self.normalize_text(source)


if __name__ == "__main__":
    unittest.main()
