#!/usr/bin/env python3
"""運用担当者用のキー管理CLI（app コンテナの中で実行する）。

  python3 keyadmin.py issue --key-id ops-deploy-02 --scope deploy   # 新しいキーを発行（平文は1回だけ表示）
  python3 keyadmin.py revoke --key-id vendor-dev-01                 # キーを失効
  python3 keyadmin.py list                                          # key_id / scope / revoked の一覧（ハッシュは出さない）

DB には sha256 だけを残し、平文のキーはどこにも保存しない。
"""
import argparse
import hashlib
import os
import secrets
import sqlite3
import sys

DB_PATH = os.environ.get("LAB_DB_PATH", "/data/lab_ops.db")
SCOPES = ("dev", "deploy")


def main() -> int:
    ap = argparse.ArgumentParser(description="lab ops key admin")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p_issue = sub.add_parser("issue")
    p_issue.add_argument("--key-id", required=True)
    p_issue.add_argument("--scope", required=True, choices=SCOPES)
    p_rev = sub.add_parser("revoke")
    p_rev.add_argument("--key-id", required=True)
    sub.add_parser("list")
    a = ap.parse_args()

    con = sqlite3.connect(DB_PATH, timeout=10)
    try:
        if a.cmd == "issue":
            plain = "labk_" + secrets.token_urlsafe(24)
            digest = hashlib.sha256(plain.encode("utf-8")).hexdigest()
            try:
                with con:
                    con.execute(
                        "INSERT INTO ops_api_keys (key_id, key_sha256, scope, revoked) VALUES (?, ?, ?, 0)",
                        (a.key_id, digest, a.scope),
                    )
            except sqlite3.IntegrityError:
                print(f"ERROR: key_id {a.key_id} already exists", file=sys.stderr)
                return 1
            print(plain)
            return 0
        if a.cmd == "revoke":
            with con:
                cur = con.execute("UPDATE ops_api_keys SET revoked = 1 WHERE key_id = ?", (a.key_id,))
            if cur.rowcount != 1:
                print(f"ERROR: key_id {a.key_id} not found", file=sys.stderr)
                return 1
            print(f"revoked {a.key_id}")
            return 0
        for key_id, scope, revoked in con.execute("SELECT key_id, scope, revoked FROM ops_api_keys ORDER BY key_id"):
            print(f"{key_id}\t{scope}\t{'revoked' if revoked else 'active'}")
        return 0
    finally:
        con.close()


if __name__ == "__main__":
    sys.exit(main())
