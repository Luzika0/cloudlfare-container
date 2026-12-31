#!/usr/bin/env python3
"""Small standalone VPS control API. Uses only Python's standard library + SQLite."""
import contextlib, hashlib, hmac, http.client, json, os, re, secrets, sqlite3, time, urllib.parse, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DATA = os.environ.get("DATA_DIR", "/data")
DB = os.path.join(DATA, "pncam.sqlite3")
UUID_FILE = os.environ.get("VLESS_UUID_FILE", os.path.join(DATA, "vless-uuids"))
DOMAIN = os.environ.get("DOMAIN", "")
VPN_ADDRESS = os.environ.get("VPN_ADDRESS") or DOMAIN
SETUP_TOKEN = os.environ.get("SETUP_TOKEN", "")
MAX_CONNECTION_LIMIT = max(1, int(os.environ.get("PNCAM_SERVER_MAX_CONNECTIONS", "3200")))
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
      CREATE TABLE IF NOT EXISTS accounts(
        uuid TEXT PRIMARY KEY, name TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 1,
        created_at TEXT NOT NULL, device_limit INTEGER NOT NULL DEFAULT 1,
        hwid_limit INTEGER NOT NULL DEFAULT 0, peak_devices INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE IF NOT EXISTS devices(
        uuid TEXT NOT NULL, fingerprint TEXT NOT NULL, model TEXT NOT NULL, os TEXT NOT NULL,
        client TEXT NOT NULL, first_seen TEXT NOT NULL, last_seen TEXT NOT NULL, last_ip TEXT NOT NULL DEFAULT '',
        PRIMARY KEY(uuid,fingerprint)
      );
      CREATE TABLE IF NOT EXISTS device_bans(
        uuid TEXT NOT NULL, fingerprint TEXT NOT NULL, reason TEXT NOT NULL, banned_at TEXT NOT NULL,
        PRIMARY KEY(uuid,fingerprint)
      );
      CREATE TABLE IF NOT EXISTS active_sessions(
        session_id TEXT PRIMARY KEY, uuid TEXT NOT NULL, fingerprint TEXT NOT NULL DEFAULT '', connected_at TEXT NOT NULL,
        client_ip TEXT NOT NULL DEFAULT ''
      );
      CREATE TABLE IF NOT EXISTS disconnect_requests(
        id INTEGER PRIMARY KEY AUTOINCREMENT, uuid TEXT NOT NULL, fingerprint TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS sessions(token_hash TEXT PRIMARY KEY, expires_at INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS resellers(id TEXT PRIMARY KEY,name TEXT NOT NULL,enabled INTEGER NOT NULL DEFAULT 1,price_scale INTEGER NOT NULL DEFAULT 100000,balance_minor INTEGER NOT NULL DEFAULT 0,created_at TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS reseller_customers(reseller_id TEXT NOT NULL,account_uuid TEXT NOT NULL,PRIMARY KEY(reseller_id,account_uuid));
      CREATE TABLE IF NOT EXISTS subscription_plans(id TEXT PRIMARY KEY,name TEXT NOT NULL,enabled INTEGER NOT NULL DEFAULT 1,validity_days INTEGER NOT NULL DEFAULT 30,bandwidth_bytes INTEGER NOT NULL DEFAULT 0,public_ip_limit INTEGER NOT NULL DEFAULT 1,price_minor INTEGER NOT NULL DEFAULT 149,currency TEXT NOT NULL DEFAULT 'USD',created_at TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS payments(id TEXT PRIMARY KEY,tenant_type TEXT NOT NULL,tenant_id TEXT NOT NULL,plan_id TEXT NOT NULL DEFAULT '',account_uuid TEXT NOT NULL DEFAULT '',currency TEXT NOT NULL,amount_minor INTEGER NOT NULL,provider TEXT NOT NULL,status TEXT NOT NULL,receipt_path TEXT NOT NULL DEFAULT '',idempotency_key TEXT NOT NULL UNIQUE,created_at TEXT NOT NULL,expires_at TEXT,reviewed_at TEXT);
      CREATE TABLE IF NOT EXISTS reseller_ledger(id INTEGER PRIMARY KEY AUTOINCREMENT,reseller_id TEXT NOT NULL,delta_minor INTEGER NOT NULL,balance_after_minor INTEGER NOT NULL,reason TEXT NOT NULL,reference_id TEXT NOT NULL DEFAULT '',created_at TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS vpn_nodes(id TEXT PRIMARY KEY,name TEXT NOT NULL,region TEXT NOT NULL DEFAULT 'SG',hostname TEXT NOT NULL DEFAULT '',public_ip TEXT NOT NULL DEFAULT '',state TEXT NOT NULL DEFAULT 'pending',weight INTEGER NOT NULL DEFAULT 100,capacity INTEGER NOT NULL DEFAULT 0,last_heartbeat TEXT,software_version TEXT NOT NULL DEFAULT '',monthly_cost_minor INTEGER NOT NULL DEFAULT 0);
      CREATE TABLE IF NOT EXISTS audit_log(id INTEGER PRIMARY KEY AUTOINCREMENT,actor TEXT NOT NULL,action TEXT NOT NULL,target TEXT NOT NULL DEFAULT '',details TEXT NOT NULL DEFAULT '',created_at TEXT NOT NULL);
    """)
    account_columns = {row[1] for row in con.execute("PRAGMA table_info(accounts)")}
    for column, definition in (
        ("device_limit", "INTEGER NOT NULL DEFAULT 1"),
        ("hwid_limit", "INTEGER NOT NULL DEFAULT 0"),
        ("peak_devices", "INTEGER NOT NULL DEFAULT 0"),
        ("validity_days", "INTEGER NOT NULL DEFAULT 0"),
        ("first_used_at", "TEXT"),
        ("expires_at", "TEXT"),
        ("bandwidth_limit_bytes", "INTEGER NOT NULL DEFAULT 0"),
        ("used_bytes", "INTEGER NOT NULL DEFAULT 0"),
        ("client_ip_limit", "INTEGER NOT NULL DEFAULT 0"),
    ):
        if column not in account_columns:
            con.execute("ALTER TABLE accounts ADD COLUMN %s %s" % (column, definition))
    session_columns = {row[1] for row in con.execute("PRAGMA table_info(active_sessions)")}
    if "client_ip" not in session_columns:
        con.execute("ALTER TABLE active_sessions ADD COLUMN client_ip TEXT NOT NULL DEFAULT ''")
    bootstrap = os.environ.get("BOOTSTRAP_UUID", "").lower()
    if UUID_RE.fullmatch(bootstrap) and con.execute("SELECT 1 FROM accounts LIMIT 1").fetchone() is None and con.execute("SELECT 1 FROM admin WHERE id=1").fetchone() is None:
        import datetime
        con.execute("INSERT INTO accounts(uuid,name,enabled,created_at) VALUES(?,?,1,?)",
            (bootstrap, "Primary", datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="microseconds")))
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
                rows = con.execute("""SELECT uuid,name,enabled,created_at,device_limit,hwid_limit,peak_devices,
                    validity_days,first_used_at,expires_at,bandwidth_limit_bytes,used_bytes,client_ip_limit,
                    (SELECT COUNT(*) FROM devices d WHERE d.uuid=accounts.uuid) AS registered_devices,
                    COALESCE((SELECT GROUP_CONCAT(DISTINCT client_ip) FROM active_sessions s WHERE s.uuid=accounts.uuid AND s.client_ip<>''),'') AS client_ips
                    FROM accounts ORDER BY created_at""").fetchall()
                online = [dict(r) for r in con.execute("SELECT uuid,connected_at AS connectedAt,fingerprint,client_ip AS clientIp FROM active_sessions")]
            send_json(self, 200, {"accounts":[{"uuid":r["uuid"],"name":r["name"],"enabled":bool(r["enabled"]),"createdAt":r["created_at"],"deviceLimit":r["device_limit"],"hwidLimit":r["hwid_limit"],"peakDevices":r["peak_devices"],"registeredDevices":r["registered_devices"],
                "validityDays":r["validity_days"],"firstUsedAt":r["first_used_at"],"expiresAt":r["expires_at"],
                "bandwidthLimitBytes":r["bandwidth_limit_bytes"],"bandwidthLimitGb":r["bandwidth_limit_bytes"]/1000000000,
                "usedBytes":r["used_bytes"],"clientIpLimit":r["client_ip_limit"],
                "clientIps":[ip for ip in r["client_ips"].split(",") if ip]} for r in rows], "online":online})
            return
        if path == "/api/settings":
            send_json(self, 200, {"domain":DOMAIN,"vpnAddress":VPN_ADDRESS,"addressHost":VPN_ADDRESS or DOMAIN,"sniHost":DOMAIN,"wsHost":DOMAIN,"port":443,"transport":"ws","path":"/ws","maxConnections":MAX_CONNECTION_LIMIT}); return
        if path == "/api/devices":
            account_uuid = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query).get("uuid", [""])[0].lower()
            if not UUID_RE.fullmatch(account_uuid):
                send_json(self,400,{"error":"Invalid UUID"}); return
            with db() as con:
                account = con.execute("SELECT hwid_limit,peak_devices FROM accounts WHERE uuid=?",(account_uuid,)).fetchone()
                if not account: send_json(self,404,{"error":"Account not found"}); return
                devices = [dict(r) for r in con.execute("SELECT fingerprint,model,os,client,first_seen AS firstSeen,last_seen AS lastSeen,last_ip AS lastIp FROM devices WHERE uuid=? ORDER BY last_seen DESC",(account_uuid,))]
                bans = [dict(r) for r in con.execute("SELECT fingerprint,reason,banned_at AS bannedAt FROM device_bans WHERE uuid=?",(account_uuid,))]
                online = {r["fingerprint"] for r in con.execute("SELECT fingerprint FROM active_sessions WHERE uuid=?",(account_uuid,))}
            for device in devices: device["online"] = device["fingerprint"] in online
            send_json(self,200,{"devices":devices,"bans":bans,"peakDevices":account["peak_devices"],"hwidLimit":account["hwid_limit"]}); return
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
                        (str(uuid.uuid4()),"Primary",datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="microseconds")))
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
            device_limit = body.get("deviceLimit", 1)
            hwid_limit = body.get("hwidLimit", 0)
            validity_days = body.get("validityDays", 0)
            bandwidth_gb = body.get("bandwidthLimitGb", 0)
            client_ip_limit = body.get("clientIpLimit", 0)
            if (not UUID_RE.fullmatch(requested) or not isinstance(name,str) or len(name.strip()) > 64
                or not isinstance(device_limit,int) or isinstance(device_limit,bool) or not 1 <= device_limit <= MAX_CONNECTION_LIMIT
                or not isinstance(hwid_limit,int) or isinstance(hwid_limit,bool) or not 0 <= hwid_limit <= 1000
                or not isinstance(validity_days,int) or isinstance(validity_days,bool) or not 0 <= validity_days <= 36500
                or not isinstance(bandwidth_gb,(int,float)) or isinstance(bandwidth_gb,bool) or not 0 <= bandwidth_gb <= 1000000
                or not isinstance(client_ip_limit,int) or isinstance(client_ip_limit,bool) or not 0 <= client_ip_limit <= 65535):
                send_json(self, 400, {"error":"Invalid UUID/name or account limits"}); return
            with db() as con:
                try:
                    con.execute("""INSERT INTO accounts(uuid,name,enabled,created_at,device_limit,hwid_limit,peak_devices,
                        validity_days,bandwidth_limit_bytes,used_bytes,client_ip_limit)
                        VALUES(?,?,1,?,?,?,0,?,?,0,?)""",
                        (requested,name.strip() or "VPN user",datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="microseconds"),
                         device_limit,hwid_limit,validity_days,int(round(bandwidth_gb*1000000000)),client_ip_limit))
                except sqlite3.IntegrityError:
                    send_json(self, 409, {"error":"UUID already exists"}); return
            try: sync_uuids()
            except Exception as e: send_json(self, 503, {"error":str(e),"saved":True}); return
            send_json(self, 201, {"account":{"uuid":requested,"name":name.strip() or "VPN user","enabled":True,"deviceLimit":device_limit,"hwidLimit":hwid_limit,"peakDevices":0,"validityDays":validity_days,"firstUsedAt":None,"expiresAt":None,
                "bandwidthLimitGb":bandwidth_gb,"bandwidthLimitBytes":int(round(bandwidth_gb*1000000000)),
                "usedBytes":0,"clientIpLimit":client_ip_limit,"clientIps":[]}}); return
        if path == "/api/devices/ban" or path == "/api/devices/unban":
            account_uuid = str(body.get("uuid","")).lower()
            fingerprint = str(body.get("fingerprint","")).lower()
            if not UUID_RE.fullmatch(account_uuid) or not re.fullmatch(r"[a-f0-9]{64}",fingerprint):
                send_json(self,400,{"error":"Invalid UUID or device fingerprint"}); return
            with db() as con:
                if not con.execute("SELECT 1 FROM accounts WHERE uuid=?",(account_uuid,)).fetchone():
                    send_json(self,404,{"error":"Account not found"}); return
                if path.endswith("/ban"):
                    import datetime
                    stamp = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="microseconds")
                    con.execute("INSERT OR REPLACE INTO device_bans(uuid,fingerprint,reason,banned_at) VALUES(?,?,?,?)",
                        (account_uuid,fingerprint,str(body.get("reason") or "Blocked by administrator")[:160],stamp))
                    con.execute("INSERT INTO disconnect_requests(uuid,fingerprint,created_at) VALUES(?,?,?)",(account_uuid,fingerprint,stamp))
                else:
                    con.execute("DELETE FROM device_bans WHERE uuid=? AND fingerprint=?",(account_uuid,fingerprint))
            send_json(self,200,{"ok":True}); return
        if path == "/api/disconnect":
            account_uuid = str(body.get("uuid","")).lower()
            if not UUID_RE.fullmatch(account_uuid):
                send_json(self,400,{"error":"Invalid UUID"}); return
            import datetime
            with db() as con:
                con.execute("INSERT INTO disconnect_requests(uuid,fingerprint,created_at) VALUES(?,?,?)",
                    (account_uuid,"",datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="microseconds")))
            send_json(self,200,{"ok":True}); return
        if path == "/api/logout":
            token = self.headers.get("Authorization","").removeprefix("Bearer ")
            with db() as con: con.execute("DELETE FROM sessions WHERE token_hash=?",(hashlib.sha256(token.encode()).hexdigest(),))
            send_json(self, 200, {"ok":True}); return
        send_json(self, 404, {"error":"Not found"})

    def do_PATCH(self):
        import datetime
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
            if "deviceLimit" in body and (not isinstance(body["deviceLimit"],int) or isinstance(body["deviceLimit"],bool) or not 1<=body["deviceLimit"]<=MAX_CONNECTION_LIMIT):
                send_json(self,400,{"error":"Connection limit must be an integer from 1 to %s" % MAX_CONNECTION_LIMIT}); return
            if "hwidLimit" in body and (not isinstance(body["hwidLimit"],int) or isinstance(body["hwidLimit"],bool) or not 0<=body["hwidLimit"]<=1000):
                send_json(self,400,{"error":"HWID limit must be an integer from 0 to 1000"}); return
            if "validityDays" in body and (not isinstance(body["validityDays"],int) or isinstance(body["validityDays"],bool) or not 0<=body["validityDays"]<=36500):
                send_json(self,400,{"error":"Validity days must be an integer from 0 to 36500 (0 = unlimited)"}); return
            if "bandwidthLimitGb" in body and (not isinstance(body["bandwidthLimitGb"],(int,float)) or isinstance(body["bandwidthLimitGb"],bool) or not 0<=body["bandwidthLimitGb"]<=1000000):
                send_json(self,400,{"error":"Bandwidth limit must be between 0 and 1000000 GB (0 = unlimited)"}); return
            if "clientIpLimit" in body and (not isinstance(body["clientIpLimit"],int) or isinstance(body["clientIpLimit"],bool) or not 0<=body["clientIpLimit"]<=65535):
                send_json(self,400,{"error":"Client IP limit must be an integer from 0 to 65535 (0 = unlimited)"}); return
            if "restartValidity" in body and not isinstance(body["restartValidity"],bool):
                send_json(self,400,{"error":"restartValidity must be boolean"}); return
            if "resetClientIps" in body and not isinstance(body["resetClientIps"],bool):
                send_json(self,400,{"error":"resetClientIps must be boolean"}); return
            if "enabled" in body: con.execute("UPDATE accounts SET enabled=? WHERE uuid=?",(int(body["enabled"]),uuid))
            if "name" in body: con.execute("UPDATE accounts SET name=? WHERE uuid=?",(body["name"].strip(),uuid))
            if "deviceLimit" in body: con.execute("UPDATE accounts SET device_limit=? WHERE uuid=?",(body["deviceLimit"],uuid))
            if "hwidLimit" in body: con.execute("UPDATE accounts SET hwid_limit=? WHERE uuid=?",(body["hwidLimit"],uuid))
            if "validityDays" in body:
                current = con.execute("SELECT first_used_at FROM accounts WHERE uuid=?",(uuid,)).fetchone()
                first_used = current["first_used_at"]
                if body.get("restartValidity") is True and first_used:
                    first_used = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="microseconds")
                expires = None
                if first_used and body["validityDays"] > 0:
                    expires = (datetime.datetime.fromisoformat(first_used) + datetime.timedelta(days=body["validityDays"])).isoformat(timespec="microseconds")
                con.execute("UPDATE accounts SET validity_days=?,first_used_at=?,expires_at=? WHERE uuid=?",
                    (body["validityDays"],first_used,expires,uuid))
            if "bandwidthLimitGb" in body:
                con.execute("UPDATE accounts SET bandwidth_limit_bytes=? WHERE uuid=?",
                    (int(round(body["bandwidthLimitGb"]*1000000000)),uuid))
            if "clientIpLimit" in body:
                con.execute("UPDATE accounts SET client_ip_limit=? WHERE uuid=?",(body["clientIpLimit"],uuid))
            if body.get("enabled") is False or body.get("resetClientIps") is True:
                import datetime
                con.execute("INSERT INTO disconnect_requests(uuid,fingerprint,created_at) VALUES(?,?,?)",
                    (uuid,"",datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="microseconds")))
            updated = con.execute("""SELECT uuid,name,enabled,created_at,device_limit,hwid_limit,peak_devices,validity_days,
                first_used_at,expires_at,bandwidth_limit_bytes,used_bytes,client_ip_limit FROM accounts WHERE uuid=?""",(uuid,)).fetchone()
        if "enabled" in body or (("validityDays" in body or "bandwidthLimitGb" in body) and body.get("resetClientIps") is not True):
            try:
                if "enabled" in body: sync_uuids()
                else:
                    import datetime
                    with db() as con: con.execute("INSERT INTO disconnect_requests(uuid,fingerprint,created_at) VALUES(?,?,?)",
                        (uuid,"",datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="microseconds")))
            except Exception as e: send_json(self,503,{"error":str(e),"saved":True}); return
        send_json(self,200,{"account":{"uuid":updated["uuid"],"name":updated["name"],"enabled":bool(updated["enabled"]),"createdAt":updated["created_at"],"deviceLimit":updated["device_limit"],"hwidLimit":updated["hwid_limit"],"peakDevices":updated["peak_devices"],"validityDays":updated["validity_days"],
            "firstUsedAt":updated["first_used_at"],"expiresAt":updated["expires_at"],
            "bandwidthLimitBytes":updated["bandwidth_limit_bytes"],"bandwidthLimitGb":updated["bandwidth_limit_bytes"]/1000000000,
            "usedBytes":updated["used_bytes"],"clientIpLimit":updated["client_ip_limit"]}})

    def do_DELETE(self):
        path = urllib.parse.urlsplit(self.path).path
        if not self.auth(): send_json(self,401,{"error":"Unauthorized"}); return
        if path == "/api/devices":
            account_uuid = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query).get("uuid", [""])[0].lower()
            if not UUID_RE.fullmatch(account_uuid):
                send_json(self,400,{"error":"Invalid UUID"}); return
            with db() as con:
                if not con.execute("SELECT 1 FROM accounts WHERE uuid=?",(account_uuid,)).fetchone():
                    send_json(self,404,{"error":"Account not found"}); return
                con.execute("DELETE FROM devices WHERE uuid=?",(account_uuid,))
            send_json(self,200,{"ok":True,"bansPreserved":True}); return
        match = re.fullmatch(r"/api/accounts/([0-9a-f-]+)",path,re.I)
        if not match: send_json(self,404,{"error":"Not found"}); return
        import datetime
        with db() as con:
            account_uuid = match.group(1).lower()
            cur = con.execute("DELETE FROM accounts WHERE uuid=?",(account_uuid,))
            if not cur.rowcount: send_json(self,404,{"error":"Account not found"}); return
            con.execute("INSERT INTO disconnect_requests(uuid,fingerprint,created_at) VALUES(?,?,?)",
                (account_uuid,"",datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="microseconds")))
        try: sync_uuids()
        except Exception as e: send_json(self,503,{"error":str(e),"saved":True}); return
        send_json(self,200,{"ok":True})

if __name__ == "__main__":
    import subprocess
    from autoscaler import start_background
    start_background()
    subprocess.Popen(["sh", "-c", "while true; do /app/pncam-gateway; sleep 1; done"])
    ThreadingHTTPServer(("0.0.0.0",8081),Handler).serve_forever()
