#!/usr/bin/env python3
"""Small standalone VPS control API. Uses only Python's standard library + SQLite."""
import contextlib, hashlib, hmac, http.client, json, os, re, secrets, sqlite3, time, urllib.parse, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DATA = os.environ.get("DATA_DIR", "/data")
DB = os.path.join(DATA, "pncam.sqlite3")
UUID_FILE = os.environ.get("VLESS_UUID_FILE", os.path.join(DATA, "vless-uuids"))
DOMAIN = os.environ.get("DOMAIN", "")
VPN_ADDRESS = os.environ.get("VPN_ADDRESS", "104.18.36.89")
SETUP_TOKEN = os.environ.get("SETUP_TOKEN", "")
DOCKER_HOST = os.environ.get("DOCKER_HOST", "docker-proxy:2375")
LOGIN_FAILURES = {}
UUID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", re.I)

os.makedirs(DATA, exist_ok=True)
@contextlib.contextmanager
def db():
    con = sqlite3.connect(DB, timeout=10)
    con.row_factory = sqlite3.Row
    try:
        yield con
        con.commit()
    except Exception:
        con.rollback()
        raise
    finally:
        con.close()

with db() as con:
    con.executescript("""
      PRAGMA journal_mode=WAL;
      CREATE TABLE IF NOT EXISTS admin(id INTEGER PRIMARY KEY CHECK(id=1), salt TEXT NOT NULL, password_hash TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS accounts(uuid TEXT PRIMARY KEY, name TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 1, created_at TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS sessions(token_hash TEXT PRIMARY KEY, expires_at INTEGER NOT NULL);
    """)
    bootstrap = os.environ.get("BOOTSTRAP_UUID", "").lower()
    if UUID_RE.fullmatch(bootstrap) and con.execute("SELECT 1 FROM accounts LIMIT 1").fetchone() is None and con.execute("SELECT 1 FROM admin WHERE id=1").fetchone() is None:
        import datetime
        con.execute("INSERT INTO accounts(uuid,name,enabled,created_at) VALUES(?,?,1,?)",
            (bootstrap, "Primary", datetime.datetime.now(datetime.timezone.utc).isoformat()))
    os.makedirs(os.path.dirname(UUID_FILE), exist_ok=True)
    if not os.path.exists(UUID_FILE):
        open(UUID_FILE, "w", encoding="utf-8").close()

def password_hash(password, salt):
    return hashlib.pbkdf2_hmac("sha256", password.encode(), bytes.fromhex(salt), 310000).hex()

def sync_uuids():
    with db() as con:
        uuids = [r["uuid"] for r in con.execute("SELECT uuid FROM accounts WHERE enabled=1 ORDER BY created_at")]
    tmp = UUID_FILE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(",".join(uuids))
    os.replace(tmp, UUID_FILE)
    return uuids

sync_uuids()

def restart_vpn():
    # The socket proxy exposes container restart only to this private service.
    host, port = DOCKER_HOST.removeprefix("tcp://").split(":", 1)
    conn = http.client.HTTPConnection(host, int(port), timeout=8)
    try:
        conn.request("POST", "/v1.44/containers/pncam-vless/restart?t=10")
        response = conn.getresponse()
        detail = response.read(1024).decode("utf-8", "replace")
        if response.status not in (204, 304):
            raise RuntimeError("Docker could not restart the VPN service (HTTP %s): %s" % (response.status, detail))
    finally:
        conn.close()

def send_json(handler, status, data):
    raw = json.dumps(data, separators=(",", ":")).encode()
    handler.send_response(status)
    handler.send_header("Content-Type", "application/json; charset=utf-8")
    handler.send_header("Cache-Control", "no-store")
    handler.send_header("X-Content-Type-Options", "nosniff")
    handler.send_header("Content-Length", str(len(raw)))
    handler.end_headers()
    handler.wfile.write(raw)

class Handler(BaseHTTPRequestHandler):
    server_version = "PNCAM-VPS"
    def log_message(self, fmt, *args):
        # Do not log request bodies, credentials, or authorization headers.
        print("%s - %s" % (self.address_string(), fmt % args), flush=True)

    def body(self):
        n = int(self.headers.get("Content-Length", "0"))
        if n < 0 or n > 16384: raise ValueError("Request body too large")
        return json.loads(self.rfile.read(n) or b"{}")

    def auth(self):
        token = self.headers.get("Authorization", "")
        if not token.startswith("Bearer "): return False
        digest = hashlib.sha256(token[7:].encode()).hexdigest()
        with db() as con:
            row = con.execute("SELECT expires_at FROM sessions WHERE token_hash=?", (digest,)).fetchone()
            if not row: return False
            if row["expires_at"] <= int(time.time()):
                con.execute("DELETE FROM sessions WHERE token_hash=?", (digest,))
                return False
        return True

    def do_GET(self):
        path = urllib.parse.urlsplit(self.path).path
        if path in ("/", "/admin", "/admin/"):
            try:
                raw = open(os.path.join(os.path.dirname(__file__), "index.html"), "rb").read()
                self.send_response(200); self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Cache-Control", "no-store"); self.send_header("X-Frame-Options", "DENY")
                self.send_header("Content-Length", str(len(raw))); self.end_headers(); self.wfile.write(raw)
            except Exception: send_json(self, 500, {"error":"Admin page unavailable"})
            return
        if path == "/health":
            send_json(self, 200, {"status":"ok","service":"pncam-vps-admin"}); return
        if path == "/api/setup/status":
            with db() as con: configured = con.execute("SELECT 1 FROM admin WHERE id=1").fetchone() is not None
            send_json(self, 200, {"configured":configured,"domain":DOMAIN,"vpnAddress":VPN_ADDRESS}); return
        if not self.auth(): send_json(self, 401, {"error":"Unauthorized"}); return
        if path == "/api/accounts":
            with db() as con:
                rows = con.execute("SELECT uuid,name,enabled,created_at FROM accounts ORDER BY created_at").fetchall()
            send_json(self, 200, {"accounts":[{"uuid":r["uuid"],"name":r["name"],"enabled":bool(r["enabled"]),"createdAt":r["created_at"]} for r in rows], "online":None})
            return
        if path == "/api/settings":
            send_json(self, 200, {"domain":DOMAIN,"vpnAddress":VPN_ADDRESS,"addressHost":VPN_ADDRESS or DOMAIN,"sniHost":DOMAIN,"wsHost":DOMAIN,"port":443,"transport":"ws","path":"/ws"}); return
        send_json(self, 404, {"error":"Not found"})

    def do_POST(self):
        path = urllib.parse.urlsplit(self.path).path
        try: body = self.body()
        except Exception as e: send_json(self, 400, {"error":str(e)}); return
        if path == "/api/setup":
            supplied_token = body.get("setupToken", "")
            if not SETUP_TOKEN or not isinstance(supplied_token, str) or not hmac.compare_digest(supplied_token, SETUP_TOKEN):
                send_json(self, 403, {"error":"Invalid first-run setup token."}); return
            password = body.get("password","")
            if not isinstance(password,str) or len(password) < 12 or len(password) > 256:
                send_json(self, 400, {"error":"Use an admin password with at least 12 characters."}); return
            with db() as con:
                if con.execute("SELECT 1 FROM admin WHERE id=1").fetchone():
                    send_json(self, 409, {"error":"Admin account is already configured."}); return
                salt = secrets.token_hex(16)
                con.execute("INSERT INTO admin(id,salt,password_hash) VALUES(1,?,?)",(salt,password_hash(password,salt)))
                if con.execute("SELECT 1 FROM accounts LIMIT 1").fetchone() is None:
                    import uuid, datetime
                    con.execute("INSERT INTO accounts(uuid,name,enabled,created_at) VALUES(?,?,1,?)",
                        (str(uuid.uuid4()),"Primary",datetime.datetime.now(datetime.timezone.utc).isoformat()))
            sync_uuids()
            send_json(self, 201, {"ok":True}); return
        if path == "/api/login":
            ip = self.headers.get("X-Forwarded-For", "").split(",", 1)[0].strip() or self.client_address[0]
            now = int(time.time())
            attempt = LOGIN_FAILURES.get(ip)
            if attempt and attempt.get("blocked_until", 0) > now:
                send_json(self, 429, {"error":"Too many failed logins. Wait five minutes and try again."}); return
            if attempt and now - attempt.get("window_start", now) > 900:
                LOGIN_FAILURES.pop(ip, None)
                attempt = None
            password = body.get("password","")
            with db() as con: row = con.execute("SELECT salt,password_hash FROM admin WHERE id=1").fetchone()
            if not row: send_json(self, 409, {"error":"Create the admin password first."}); return
            if not isinstance(password,str) or not hmac.compare_digest(password_hash(password,row["salt"]),row["password_hash"]):
                attempt = attempt or {"count":0,"window_start":now,"blocked_until":0}
                attempt["count"] += 1
                if attempt["count"] >= 5: attempt["blocked_until"] = now + 300
                LOGIN_FAILURES[ip] = attempt
                send_json(self, 401, {"error":"Invalid password"}); return
            LOGIN_FAILURES.pop(ip, None)
            token = secrets.token_urlsafe(32)
            with db() as con:
                con.execute("INSERT INTO sessions(token_hash,expires_at) VALUES(?,?)",
                    (hashlib.sha256(token.encode()).hexdigest(),int(time.time())+28800))
            send_json(self, 200, {"token":token,"expiresIn":28800}); return
        if not self.auth(): send_json(self, 401, {"error":"Unauthorized"}); return
        if path == "/api/accounts":
            import uuid, datetime
            name = body.get("name","VPN user")
            requested = str(body.get("uuid") or uuid.uuid4()).lower()
            if not UUID_RE.fullmatch(requested) or not isinstance(name,str) or len(name.strip()) > 64:
                send_json(self, 400, {"error":"Invalid UUID or account name"}); return
            with db() as con:
                try:
                    con.execute("INSERT INTO accounts(uuid,name,enabled,created_at) VALUES(?,?,1,?)",
                        (requested,name.strip() or "VPN user",datetime.datetime.now(datetime.timezone.utc).isoformat()))
                except sqlite3.IntegrityError:
                    send_json(self, 409, {"error":"UUID already exists"}); return
            try: sync_uuids(); restart_vpn()
            except Exception as e: send_json(self, 503, {"error":str(e),"saved":True}); return
            send_json(self, 201, {"account":{"uuid":requested,"name":name.strip() or "VPN user","enabled":True}}); return
        if path == "/api/logout":
            token = self.headers.get("Authorization","").removeprefix("Bearer ")
            with db() as con: con.execute("DELETE FROM sessions WHERE token_hash=?",(hashlib.sha256(token.encode()).hexdigest(),))
            send_json(self, 200, {"ok":True}); return
        send_json(self, 404, {"error":"Not found"})

    def do_PATCH(self):
        path = urllib.parse.urlsplit(self.path).path
        if not self.auth(): send_json(self, 401, {"error":"Unauthorized"}); return
        match = re.fullmatch(r"/api/accounts/([0-9a-f-]+)",path,re.I)
        if not match: send_json(self,404,{"error":"Not found"}); return
        try: body = self.body()
        except Exception as e: send_json(self,400,{"error":str(e)}); return
        uuid = match.group(1).lower()
        with db() as con:
            row = con.execute("SELECT uuid FROM accounts WHERE uuid=?",(uuid,)).fetchone()
            if not row: send_json(self,404,{"error":"Account not found"}); return
            if "enabled" in body and not isinstance(body["enabled"],bool):
                send_json(self,400,{"error":"enabled must be boolean"}); return
            if "name" in body and (not isinstance(body["name"],str) or len(body["name"].strip())>64):
                send_json(self,400,{"error":"Invalid account name"}); return
            if "enabled" in body: con.execute("UPDATE accounts SET enabled=? WHERE uuid=?",(int(body["enabled"]),uuid))
            if "name" in body: con.execute("UPDATE accounts SET name=? WHERE uuid=?",(body["name"].strip(),uuid))
            updated = con.execute("SELECT uuid,name,enabled,created_at FROM accounts WHERE uuid=?",(uuid,)).fetchone()
        try: sync_uuids(); restart_vpn()
        except Exception as e: send_json(self,503,{"error":str(e),"saved":True}); return
        send_json(self,200,{"account":{"uuid":updated["uuid"],"name":updated["name"],"enabled":bool(updated["enabled"]),"createdAt":updated["created_at"]}})

    def do_DELETE(self):
        path = urllib.parse.urlsplit(self.path).path
        if not self.auth(): send_json(self,401,{"error":"Unauthorized"}); return
        match = re.fullmatch(r"/api/accounts/([0-9a-f-]+)",path,re.I)
        if not match: send_json(self,404,{"error":"Not found"}); return
        with db() as con:
            cur = con.execute("DELETE FROM accounts WHERE uuid=?",(match.group(1).lower(),))
            if not cur.rowcount: send_json(self,404,{"error":"Account not found"}); return
        try: sync_uuids(); restart_vpn()
        except Exception as e: send_json(self,503,{"error":str(e),"saved":True}); return
        send_json(self,200,{"ok":True})

ThreadingHTTPServer(("0.0.0.0",8081),Handler).serve_forever()
