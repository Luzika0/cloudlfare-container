from pathlib import Path
import unittest

VPS = Path(__file__).resolve().parents[2]
COMPOSE = (VPS / "docker-compose.yml").read_text(encoding="utf-8")
ENTRYPOINT = (VPS / "warp" / "entrypoint.sh").read_text(encoding="utf-8")
HEALTHCHECK = (VPS / "warp" / "healthcheck.sh").read_text(encoding="utf-8")
INSTALLER = (VPS / "install.sh").read_text(encoding="utf-8")
UPDATER = (VPS / "update.sh").read_text(encoding="utf-8")
ENV_EXAMPLE = (VPS / ".env.example").read_text(encoding="utf-8")
README = (VPS / "README.md").read_text(encoding="utf-8")
CADDYFILE = (VPS / "Caddyfile").read_text(encoding="utf-8")
GATEWAY = (VPS / "admin" / "gateway.py").read_text(encoding="utf-8")


class MandatoryWarpDeploymentContractTests(unittest.TestCase):
    def test_vpn_shares_warp_network_namespace_and_waits_for_health(self):
        self.assertIn('network_mode: "service:warp"', COMPOSE)
        vpn_service = COMPOSE.split("\n  vpn:\n", 1)[1].split("\n  dns-cache:\n", 1)[0]
        self.assertIn("warp:", vpn_service)
        self.assertIn("condition: service_healthy", vpn_service)

    def test_no_environment_switch_can_bypass_warp(self):
        for name, content in (
            ("compose", COMPOSE),
            ("WARP entrypoint", ENTRYPOINT),
            ("WARP health check", HEALTHCHECK),
            ("environment example", ENV_EXAMPLE),
        ):
            with self.subTest(file=name):
                self.assertNotIn("WARP_ENABLED", content)

    def test_healthcheck_requires_ipv4_and_ipv6_warp_egress(self):
        self.assertIn("curl -4fsS", HEALTHCHECK)
        self.assertIn("curl -6fsS", HEALTHCHECK)
        self.assertIn("warp=on", HEALTHCHECK)

    def test_entrypoint_rejects_profiles_without_ipv6_default_route(self):
        self.assertIn("Profile is missing its IPv6 interface address", ENTRYPOINT)
        self.assertIn("Profile is missing the IPv6 default route", ENTRYPOINT)
        self.assertIn("Profile is missing its Interface PrivateKey", ENTRYPOINT)
        self.assertIn("Profile is missing its Peer PublicKey", ENTRYPOINT)
        self.assertIn("Profile is missing its Peer Endpoint", ENTRYPOINT)
        self.assertIn("wg show wg0 allowed-ips", ENTRYPOINT)

    def test_installer_confirms_existing_install_before_dns_changes(self):
        confirmation = INSTALLER.index("Confirm an existing installation before changing BBR settings or Cloudflare DNS.")
        dns_setup = INSTALLER.index('say "Cloudflare DNS setup')
        self.assertLess(confirmation, dns_setup)
        self.assertIn("Installation cancelled before DNS or network settings were changed.", INSTALLER)

    def test_installer_prefers_active_deployed_profile_on_upgrade(self):
        deployed = INSTALLER.index('elif [ -r "$COMPOSE_DIR/warp/wg0.conf" ]')
        saved = INSTALLER.index('elif [ -r "$WGCF_PROFILE" ]')
        self.assertLess(deployed, saved)
        self.assertIn('python3 "$COMPOSE_DIR/warp/prepare-profile.py"', INSTALLER)
        self.assertIn("docker compose up -d --force-recreate warp vpn", INSTALLER)
        self.assertIn("docker compose up -d --force-recreate caddy", INSTALLER)
        self.assertIn("warp-healthcheck", INSTALLER)
        self.assertIn("HTTP/1.1 101 Switching Protocols", INSTALLER)
        self.assertNotIn("WARP_ENABLED=0", INSTALLER)
        self.assertNotIn("WARP_ENABLED=1", INSTALLER)

    def test_updater_normalizes_profile_and_recreates_shared_namespace(self):
        self.assertIn("prepare-profile.py", UPDATER)
        self.assertIn('BRANCH="${PNCAM_BRANCH:-main}"', UPDATER)
        self.assertIn("https://codeload.github.com/$REPO/tar.gz/refs/heads/$BRANCH", UPDATER)
        self.assertNotIn("\\${PNCAM_BRANCH", UPDATER)
        self.assertIn("docker compose up -d --force-recreate warp vpn", UPDATER)
        self.assertIn("docker compose up -d --force-recreate caddy", UPDATER)
        self.assertIn("warp-healthcheck", UPDATER)
        self.assertIn('grep -Eq \'^[[:space:]]*\\[Peer\\][[:space:]]*$\' "$COMPOSE_DIR/warp/wg0.conf"', UPDATER)
        self.assertIn("sed -i '/^WARP_ENABLED=/d' \"$COMPOSE_DIR/.env\"", UPDATER)
        self.assertIn("HTTP/1.1 101 Switching Protocols", UPDATER)
        self.assertIn('|| fail "Prepared WARP profile is missing [Peer]."\n', UPDATER)
        self.assertIn("\n# Remove the obsolete setting from old .env files; WARP has no direct-egress mode.\nsed -i", UPDATER)
        self.assertEqual(UPDATER.count("Update successful."), 1)
        self.assertNotIn("WARP_ENABLED=0", UPDATER)
        self.assertNotIn("WARP_ENABLED=1", UPDATER)

    def test_dns_only_caddy_overwrites_untrusted_client_ip_headers(self):
        self.assertIn("header_up -CF-Connecting-IP", CADDYFILE)
        self.assertIn("header_up -X-PNCAM-Client-IP", CADDYFILE)
        self.assertIn("header_up X-PNCAM-Client-IP {remote_host}", CADDYFILE)
        self.assertIn("header_up -X-Forwarded-For", CADDYFILE)
        self.assertIn("header_up X-Forwarded-For {remote_host}", CADDYFILE)
        self.assertIn('old_admin = (', UPDATER)
        self.assertIn('old_websocket = (', UPDATER)
        self.assertIn("header_up -X-Forwarded-For", UPDATER)
        resolver = GATEWAY.split("def resolve_client_ip", 1)[1].split("\ndef admit", 1)[0]
        self.assertIn('headers.get("X-PNCAM-Client-IP"', resolver)
        self.assertNotIn('"CF-Connecting-IP"', resolver)
        self.assertNotIn('"X-Real-IP"', resolver)

    def test_readme_documents_safe_dual_stack_upgrade_and_verification(self):
        self.assertIn("## Updating an existing VPS safely", README)
        self.assertIn("docker compose up -d --force-recreate warp vpn", README)
        self.assertIn("curl -6fsS", README)
        self.assertNotIn("WARP_ENABLED=0", README)


if __name__ == "__main__":
    unittest.main()
