#!/usr/bin/env python3
"""教材用の架空「予約手配ポータル」と運用API（Python 標準ライブラリのみ）。

- 公開側: トップページ、通知メールのプレビュー、配信済みファイルの閲覧
- 運用API: X-Ops-Key ヘッダーのキーで認証し、メールテンプレートの参照・編集、公開ファイルの配置を行う

キーは平文を保存せず、ops_api_keys テーブルに sha256 だけを持つ。
データはすべて架空（実在の企業・サービス・人物とは関係ありません）。
"""
import hashlib
import json
import os
import re
import sqlite3
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

SERVICE_ID = "jusnity-ops-portal-lab"
VARIANT = "hardened-solution"

DB_PATH = os.environ.get("LAB_DB_PATH", "/data/lab_ops.db")
PUBLIC_DIR = os.environ.get("LAB_PUBLIC_DIR", "/data/public")
LISTEN_PORT = int(os.environ.get("LAB_APP_PORT", "8000"))

KEY_HEADER = "X-Ops-Key"
MAX_BODY = 64 * 1024
NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$")
TEMPLATE_RE = re.compile(r"^[a-z0-9_]{1,40}$")

# スコープごとに許す操作（read = 参照、write = 本番の編集）。
# 修正（権限層）：開発用キー（dev）は参照だけ。本番の編集は本番反映用（deploy）だけに許す。
SCOPE_PERMISSIONS = {
    "dev": {"read"},
    "deploy": {"read", "write"},
}

# 初期登録するキー。平文は持たず sha256 だけを登録する。
# vendor-dev-01 は委託先の開発用キーで、以前の配信用スクリプトに直書きされていた値のもの。
# 修正（運用層）：外から見える場所に置かれた値なので失効させる（revoked = 1）。起動のたびに失効状態へ戻す。
# 代わりのキーは keyadmin.py で発行し、平文はソースにも DB にも残さない。
SEED_KEYS = [
    # (key_id, key_sha256, scope, revoked)
    ("vendor-dev-01", "cf4b1a8c216e576f56fb27a0b7452aa7666d8546022d2b6e2621e7091519d8ca", "dev", 1),
]

SEED_TEMPLATES = [
    (
        "booking_confirm",
        "【教材】ご予約確認のお知らせ",
        "{agency_name} ご担当者様\n\n"
        "下記のご予約を承りました。\n"
        "予約番号: {booking_ref}\n"
        "ご宿泊者: {guest_name} 様\n"
        "チェックイン: {checkin}\n\n"
        "※本メールは教材用の架空データです。\n",
    ),
    (
        "password_reset",
        "【教材】パスワード再設定のご案内",
        "{agency_name} ご担当者様\n\n"
        "パスワード再設定の手続きは、ログイン画面の「パスワードを忘れた方」から行ってください。\n"
        "このメールに返信する形で口座情報やパスワードを求めることはありません。\n\n"
        "※本メールは教材用の架空データです。\n",
    ),
]

SAMPLE_BOOKING = {
    "agency_name": "サンプルトラベル株式会社",
    "booking_ref": "BK-2026-0001",
    "guest_name": "山田 太郎",
    "checkin": "2026-12-24",
}

SEED_NOTICE = "教材用ポータルからのお知らせ（架空）: 年末年始の営業時間は通常どおりです。\n"


def db() -> sqlite3.Connection:
    con = sqlite3.connect(DB_PATH, timeout=10)
    con.row_factory = sqlite3.Row
    return con


def init_db() -> None:
    os.makedirs(os.path.dirname(DB_PATH) or ".", exist_ok=True)
    os.makedirs(PUBLIC_DIR, exist_ok=True)
    con = db()
    try:
        with con:
            con.executescript(
                """
                CREATE TABLE IF NOT EXISTS ops_api_keys (
                    key_id     TEXT PRIMARY KEY,
                    key_sha256 TEXT NOT NULL UNIQUE,
                    scope      TEXT NOT NULL,
                    revoked    INTEGER NOT NULL DEFAULT 0,
                    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
                );
                CREATE TABLE IF NOT EXISTS mail_templates (
                    name       TEXT PRIMARY KEY,
                    subject    TEXT NOT NULL,
                    body       TEXT NOT NULL,
                    updated_by TEXT NOT NULL,
                    updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
                );
                """
            )
            for row in SEED_KEYS:
                con.execute(
                    "INSERT INTO ops_api_keys (key_id, key_sha256, scope, revoked) VALUES (?, ?, ?, ?) "
                    "ON CONFLICT(key_id) DO UPDATE SET key_sha256 = excluded.key_sha256, "
                    "scope = excluded.scope, revoked = excluded.revoked",
                    row,
                )
            for name, subject, body in SEED_TEMPLATES:
                con.execute(
                    "INSERT OR IGNORE INTO mail_templates (name, subject, body, updated_by) VALUES (?, ?, ?, 'seed')",
                    (name, subject, body),
                )
    finally:
        con.close()
    notice = os.path.join(PUBLIC_DIR, "notice.txt")
    if not os.path.exists(notice):
        with open(notice, "w", encoding="utf-8") as f:
            f.write(SEED_NOTICE)


def lookup_key(presented: str):
    """提示されたキーを sha256 で照合する。未登録・失効済みは None。"""
    if not presented:
        return None
    digest = hashlib.sha256(presented.encode("utf-8")).hexdigest()
    con = db()
    try:
        row = con.execute(
            "SELECT key_id, scope, revoked FROM ops_api_keys WHERE key_sha256 = ?", (digest,)
        ).fetchone()
    finally:
        con.close()
    if row is None or row["revoked"]:
        return None
    return {"key_id": row["key_id"], "scope": row["scope"]}


def render(body: str) -> str:
    out = body
    for k, v in SAMPLE_BOOKING.items():
        out = out.replace("{" + k + "}", v)
    return out


HOME_HTML = """<!doctype html>
<html lang="ja"><head><meta charset="utf-8"><title>教材用 予約手配ポータル（架空）</title></head>
<body>
<h1>教材用 予約手配ポータル（架空）</h1>
<p>Jusnity の学習用ラボです。データはすべて架空です。</p>
<ul>
<li><a href="/notify/preview/booking_confirm">予約確認メールのプレビュー</a></li>
<li><a href="/files/notice.txt">お知らせ</a></li>
</ul>
</body></html>
"""


class Handler(BaseHTTPRequestHandler):
    server_version = "lab-portal"
    sys_version = ""

    def log_message(self, fmt, *args):  # キーの値はログに出さない（パスと状態だけ）
        sys.stderr.write("%s %s\n" % (self.command, urlsplit(self.path).path))

    # ---- 応答の部品 ----
    def send_body(self, status: int, data: bytes, ctype: str) -> None:
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def send_json(self, status: int, obj) -> None:
        self.send_body(status, json.dumps(obj, ensure_ascii=False).encode("utf-8"), "application/json; charset=utf-8")

    def send_text(self, status: int, text: str) -> None:
        self.send_body(status, text.encode("utf-8"), "text/plain; charset=utf-8")

    def read_body(self):
        try:
            n = int(self.headers.get("Content-Length") or "0")
        except ValueError:
            n = -1
        if n < 0 or n > MAX_BODY:
            self.send_json(413, {"detail": "body_too_large"})
            return None
        return self.rfile.read(n) if n else b""

    def authorize(self, action: str):
        ident = lookup_key(self.headers.get(KEY_HEADER, "").strip())
        if ident is None:
            self.send_json(401, {"detail": "invalid_or_revoked_key"})
            return None
        if action not in SCOPE_PERMISSIONS.get(ident["scope"], set()):
            self.send_json(403, {"detail": "insufficient_scope"})
            return None
        return ident

    # ---- GET ----
    def do_GET(self):
        path = urlsplit(self.path).path
        if path == "/ready":
            con = db()
            try:
                n = con.execute("SELECT count(*) FROM mail_templates").fetchone()[0]
            finally:
                con.close()
            return self.send_json(200, {"service": SERVICE_ID, "variant": VARIANT, "templates_seeded": n})
        if path == "/":
            return self.send_body(200, HOME_HTML.encode("utf-8"), "text/html; charset=utf-8")

        m = re.fullmatch(r"/notify/preview/([a-z0-9_]{1,40})", path)
        if m:
            con = db()
            try:
                row = con.execute("SELECT subject, body FROM mail_templates WHERE name = ?", (m.group(1),)).fetchone()
            finally:
                con.close()
            if row is None:
                return self.send_json(404, {"detail": "not_found"})
            return self.send_text(200, "件名: " + row["subject"] + "\n\n" + render(row["body"]))

        m = re.fullmatch(r"/files/([^/]+)", path)
        if m:
            name = m.group(1)
            fp = os.path.join(PUBLIC_DIR, name)
            if not NAME_RE.fullmatch(name) or not os.path.isfile(fp):
                return self.send_json(404, {"detail": "not_found"})
            with open(fp, "rb") as f:
                return self.send_body(200, f.read(), "text/plain; charset=utf-8")

        if path == "/ops/whoami":
            ident = self.authorize("read")
            if ident is None:
                return None
            return self.send_json(200, ident)

        m = re.fullmatch(r"/ops/mail-templates/([^/]+)", path)
        if m:
            ident = self.authorize("read")
            if ident is None:
                return None
            con = db()
            try:
                row = con.execute(
                    "SELECT name, subject, body, updated_by, updated_at FROM mail_templates WHERE name = ?",
                    (m.group(1),),
                ).fetchone()
            finally:
                con.close()
            if row is None:
                return self.send_json(404, {"detail": "not_found"})
            return self.send_json(200, dict(row))

        return self.send_json(404, {"detail": "not_found"})

    # ---- PUT ----
    def do_PUT(self):
        path = urlsplit(self.path).path
        body = self.read_body()
        if body is None:
            return None

        m = re.fullmatch(r"/ops/mail-templates/([^/]+)", path)
        if m:
            ident = self.authorize("write")
            if ident is None:
                return None
            name = m.group(1)
            try:
                payload = json.loads(body.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError):
                return self.send_json(400, {"detail": "invalid_json"})
            if not TEMPLATE_RE.fullmatch(name) or not isinstance(payload, dict) or not isinstance(payload.get("body"), str):
                return self.send_json(400, {"detail": "invalid_request"})
            con = db()
            try:
                with con:
                    cur = con.execute(
                        "UPDATE mail_templates SET body = ?, subject = coalesce(?, subject), updated_by = ?, "
                        "updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now') WHERE name = ?",
                        (payload["body"], payload.get("subject") if isinstance(payload.get("subject"), str) else None,
                         ident["key_id"], name),
                    )
            finally:
                con.close()
            if cur.rowcount != 1:
                return self.send_json(404, {"detail": "not_found"})
            return self.send_json(200, {"updated": name, "updated_by": ident["key_id"]})

        m = re.fullmatch(r"/ops/files/([^/]+)", path)
        if m:
            ident = self.authorize("write")
            if ident is None:
                return None
            name = m.group(1)
            if not NAME_RE.fullmatch(name):
                return self.send_json(400, {"detail": "invalid_name"})
            with open(os.path.join(PUBLIC_DIR, name), "wb") as f:
                f.write(body)
            return self.send_json(200, {"published": name, "bytes": len(body), "published_by": ident["key_id"]})

        return self.send_json(404, {"detail": "not_found"})


def main() -> None:
    init_db()
    srv = ThreadingHTTPServer(("0.0.0.0", LISTEN_PORT), Handler)
    print(f"{SERVICE_ID} ({VARIANT}) listening on :{LISTEN_PORT}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
