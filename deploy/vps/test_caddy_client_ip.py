"""Exercise the real Caddy /ws proxy with synthetic loopback peers on Linux."""
import http.client
import http.server
import pathlib
import subprocess
import tempfile
import threading
import time

class Echo(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        for key in ("X-PNCAM-Client-IP", "CF-Connecting-IP", "X-Real-IP"):
            for value in self.headers.get_all(key, []):
                self.send_header(key, value)
        self.end_headers()

source = pathlib.Path(__file__).with_name("Caddyfile").read_text()
assert "172.64.0.0/13" in source and "2606:4700::/32" in source
with http.server.HTTPServer(("127.0.0.1", 0), Echo) as server, tempfile.TemporaryDirectory() as directory:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    config = source.replace("{$DOMAIN}", "http://127.0.0.1:18084").replace(
        "remote_ip ", "remote_ip 127.0.0.2 127.0.0.3 ").replace(
        "admin:8082", f"127.0.0.1:{server.server_port}")
    path = pathlib.Path(directory, "Caddyfile")
    path.write_text("{\n admin off\n}\n" + config)
    container = subprocess.check_output([
        "docker", "run", "-d", "--network=host", "-v", f"{path}:/etc/caddy/Caddyfile:ro",
        "caddy:2-alpine"], text=True).strip()
    try:
        for attempt in range(50):
            try:
                conn = http.client.HTTPConnection("127.0.0.1", 18084, timeout=2)
                conn.connect()
                conn.close()
                break
            except OSError:
                time.sleep(.1)
        for peer, visitor, expected in [
            ("127.0.0.1", "203.0.113.99", "127.0.0.1"),
            ("127.0.0.2", "192.0.2.10", "192.0.2.10"),
            ("127.0.0.3", "192.0.2.10", "192.0.2.10"),
            ("127.0.0.2", "2001:db8::1", "2001:db8::1"),
            ("127.0.0.3", "", ""),
        ]:
            conn = http.client.HTTPConnection("127.0.0.1", 18084, timeout=3, source_address=(peer, 0))
            headers = {"X-PNCAM-Client-IP": "192.0.2.55", "X-Real-IP": "192.0.2.56"}
            if visitor:
                headers["CF-Connecting-IP"] = visitor
            conn.request("GET", "/ws", headers=headers)
            response = conn.getresponse()
            assert response.status == 200, response.status
            assert response.getheader("X-PNCAM-Client-IP", "") == expected, response.getheaders()
            assert not response.getheader("CF-Connecting-IP")
            assert not response.getheader("X-Real-IP")
            conn.close()
    finally:
        subprocess.run(["docker", "logs", container], check=False)
        subprocess.run(["docker", "rm", "-f", container], check=True)
