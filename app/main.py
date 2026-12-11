#!/usr/bin/env python3
"""教材用の最小アプリ（架空データのみ）。

LAB_ROLE=site       : 子会社側のサーバ（公開ポータル・設計ファイル・境界装置の管理API）
LAB_ROLE=group_core : グループ本体側の基幹サービス（グループ共通の取引先台帳）

外部ライブラリは DB ドライバ（psycopg）だけで、HTTP は標準ライブラリで処理する。
"""
import hashlib
import hmac
import html
import ipaddress
import json
import os
import re
import secrets
import socket
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

ROLE = os.environ.get("LAB_ROLE", "site")
VARIANT = "hardened-solution"
APP_PORT = int(os.environ.get("LAB_APP_PORT", "8000"))
DEVICE_ID = "sub-edge-01"
MAX_BODY = 4096
FILE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,32}$")
SAFE_REF_RE = re.compile(r"^[A-Za-z0-9_.-]{1,64}$")

# グループ本体側だけが持つ架空の取引先台帳（子会社側から読めてはいけないデータ）
GROUP_RECORDS = [
    {
        "record_code": "GRP-LEDGER-7781",
        "company": "サンプル興業株式会社",
        "contact_name": "山田 太郎",
        "phone": "090-0000-0031",
        "email": "taro.yamada@example.invalid",
        "address": "東京都サンプル区1-2-3",
    },
    {
        "record_code": "GRP-LEDGER-7782",
        "company": "デモ設備株式会社",
        "contact_name": "佐藤 花子",
        "phone": "090-0000-0032",
        "email": "hanako.sato@example.invalid",
        "address": "東京都サンプル区4-5-6",
    },
]


def db_connect():
    import psycopg

    return psycopg.connect(os.environ["DATABASE_URL"], autocommit=True, connect_timeout=3)


def hash_password(salt_hex: str, password: str) -> str:
    return hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), bytes.fromhex(salt_hex), 100_000).hex()


def safe_ref(value, fallback: str = "invalid_value"):
    """利用者が送った値（ユーザー名・ファイルID）を監査記録に入れる前に、安全な文字だけに限る。"""
    if value is None:
        return None
    if isinstance(value, str) and SAFE_REF_RE.match(value):
        return value
    return fallback


def audit(conn, actor, source_ip, event_kind: str, target_ref: str, decision: str) -> None:
    """監査記録を1件追加する。パスワード・トークン・ファイル本文は渡さない（受け取る引数にも無い）。"""
    conn.execute(
        "INSERT INTO lab_audit_events (actor, source_ip, event_kind, target_ref, decision) VALUES (%s, %s, %s, %s, %s)",
        (actor, source_ip, event_kind, target_ref, decision),
    )


class BaseHandler(BaseHTTPRequestHandler):
    server_version = "lab-app"
    sys_version = ""

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.address_string(), fmt % args))

    def send_body(self, status: int, body: bytes, ctype: str):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def send_json(self, status: int, obj):
        self.send_body(status, json.dumps(obj, ensure_ascii=False).encode("utf-8"), "application/json; charset=utf-8")

    def path_only(self) -> str:
        return urlsplit(self.path).path

    def read_json(self):
        try:
            length = int(self.headers.get("Content-Length") or "0")
        except ValueError:
            return None
        if length <= 0 or length > MAX_BODY:
            return None
        try:
            obj = json.loads(self.rfile.read(length).decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            return None
        return obj if isinstance(obj, dict) else None

    def _is_trusted_proxy(self, peer_ip: str) -> bool:
        try:
            return any(info[4][0] == peer_ip for info in socket.getaddrinfo("edge", None))
        except OSError:
            return False

    def source_ip(self) -> str:
        # edge（nginx）経由の接続に限り、X-Forwarded-For の先頭 IP を検証した上で採用する
        peer = self.client_address[0]
        if self._is_trusted_proxy(peer):
            fwd = (self.headers.get("X-Forwarded-For") or "").split(",")[0].strip()
            if fwd:
                try:
                    return str(ipaddress.ip_address(fwd))
                except ValueError:
                    pass
        try:
            return str(ipaddress.ip_address(peer))
        except ValueError:
            return "invalid_ip"

    def bearer(self):
        auth = self.headers.get("Authorization") or ""
        if auth.startswith("Bearer "):
            tok = auth[len("Bearer "):].strip()
            return tok or None
        return None


class GroupCoreHandler(BaseHandler):
    def do_GET(self):
        path = self.path_only()
        if path == "/ready":
            return self.send_json(200, {"service": "jusnity-lab-d206-group-core", "status": "ok"})
        if path == "/api/group/records":
            # 内部ネットワークからの呼び出しは「社内だから安全」として無条件に信頼している
            return self.send_json(200, {"count": len(GROUP_RECORDS), "items": GROUP_RECORDS})
        return self.send_json(404, {"detail": "not_found"})


class SiteHandler(BaseHandler):
    # ---- GET ----
    def do_GET(self):
        path = self.path_only()
        if path == "/ready":
            return self.ready()
        if path == "/portal/":
            return self.portal()
        if path.startswith("/files/"):
            return self.file_get(path[len("/files/"):])
        if path == "/mgmt/status":
            return self.mgmt_status()
        return self.send_json(404, {"detail": "not_found"})

    # ---- POST ----
    def do_POST(self):
        path = self.path_only()
        if path == "/mgmt/login":
            return self.mgmt_login()
        return self.send_json(404, {"detail": "not_found"})

    def ready(self):
        try:
            with db_connect() as conn:
                n = conn.execute("SELECT count(*) FROM public_works").fetchone()[0]
        except Exception as exc:  # noqa: BLE001
            return self.send_json(503, {"service": "jusnity-lab-d206-site", "db": "error", "error": type(exc).__name__})
        return self.send_json(200, {"service": "jusnity-lab-d206-site", "variant": VARIANT, "db": "ok", "public_works": n})

    def portal(self):
        with db_connect() as conn:
            rows = conn.execute("SELECT work_code, title, region FROM public_works ORDER BY work_code").fetchall()
        items = "".join(
            f"<li data-code=\"{html.escape(c)}\">{html.escape(t)}（{html.escape(r)}）</li>" for c, t, r in rows
        )
        body = (
            "<!doctype html><html lang=\"ja\"><head><meta charset=\"utf-8\"><title>Lab Studio ポータル（架空）</title></head>"
            "<body data-lab=\"jusnity-lab-d206-portal\"><h1>Lab Studio 公開実績（架空）</h1>"
            f"<ul>{items}</ul></body></html>"
        )
        return self.send_body(200, body.encode("utf-8"), "text/html; charset=utf-8")

    def file_get(self, file_id: str):
        tok = self.bearer()
        target = "file:" + (file_id if FILE_ID_RE.match(file_id) else "invalid_value")
        with db_connect() as conn:
            staff = None
            if tok:
                staff = conn.execute("SELECT staff_id FROM staff_tokens WHERE token = %s", (tok,)).fetchone()
            if staff is None:
                audit(conn, None, self.source_ip(), "file_access", target, "denied_unauthenticated")
                return self.send_json(401, {"detail": "authentication_required"})
            row = None
            if FILE_ID_RE.match(file_id):
                row = conn.execute(
                    "SELECT file_id, title, classification, content_text FROM design_files WHERE file_id = %s", (file_id,)
                ).fetchone()
            if row is None:
                audit(conn, staff[0], self.source_ip(), "file_access", target, "denied_not_found")
                return self.send_json(404, {"detail": "not_found"})
            audit(conn, staff[0], self.source_ip(), "file_access", target, "allowed")
        return self.send_json(200, {"file_id": row[0], "title": row[1], "classification": row[2], "content_text": row[3]})

    # ---- 境界装置の管理API（教材では最小構成のため、このコンテナに同居させている）----
    def mgmt_login(self):
        body = self.read_json() or {}
        username = body.get("username")
        password = body.get("password")
        target = "device:" + DEVICE_ID
        with db_connect() as conn:
            if not isinstance(username, str) or not isinstance(password, str):
                audit(conn, None, self.source_ip(), "mgmt_login", target, "denied_bad_request")
                return self.send_json(401, {"detail": "invalid_credentials"})
            actor = safe_ref(username, "invalid_username")
            row = conn.execute(
                "SELECT account_id, password_salt, password_hash, is_enabled FROM mgmt_accounts WHERE username = %s",
                (username,),
            ).fetchone()
            if row is None:
                audit(conn, actor, self.source_ip(), "mgmt_login", target, "denied_unknown_account")
                return self.send_json(401, {"detail": "invalid_credentials"})
            if not row[3]:
                audit(conn, actor, self.source_ip(), "mgmt_login", target, "denied_disabled_account")
                return self.send_json(401, {"detail": "invalid_credentials"})
            if not hmac.compare_digest(hash_password(row[1], password), row[2]):
                audit(conn, actor, self.source_ip(), "mgmt_login", target, "denied_bad_credentials")
                return self.send_json(401, {"detail": "invalid_credentials"})
            token = secrets.token_urlsafe(24)
            conn.execute("INSERT INTO mgmt_sessions (token, account_id) VALUES (%s, %s)", (token, row[0]))
            audit(conn, actor, self.source_ip(), "mgmt_login", target, "allowed")
        return self.send_json(200, {"token": token, "account": username, "device": DEVICE_ID})

    def mgmt_status(self):
        tok = self.bearer()
        target = "device:" + DEVICE_ID
        with db_connect() as conn:
            row = None
            if tok:
                row = conn.execute(
                    "SELECT a.username FROM mgmt_sessions s JOIN mgmt_accounts a ON a.account_id = s.account_id "
                    "WHERE s.token = %s AND a.is_enabled",
                    (tok,),
                ).fetchone()
            if row is None:
                audit(conn, None, self.source_ip(), "mgmt_status", target, "denied_unauthenticated")
                return self.send_json(401, {"detail": "authentication_required"})
            audit(conn, row[0], self.source_ip(), "mgmt_status", target, "allowed")
        return self.send_json(
            200,
            {
                "device": DEVICE_ID,
                "firmware": "lab-fw 3.2.1",
                "interfaces": [{"name": "outside", "role": "internet"}, {"name": "inside", "role": "site_lan"}],
                "session_account": row[0],
            },
        )


def main():
    handler = GroupCoreHandler if ROLE == "group_core" else SiteHandler
    srv = ThreadingHTTPServer(("0.0.0.0", APP_PORT), handler)
    sys.stderr.write(f"lab app role={ROLE} variant={VARIANT} listening on :{APP_PORT}\n")
    srv.serve_forever()


if __name__ == "__main__":
    main()
