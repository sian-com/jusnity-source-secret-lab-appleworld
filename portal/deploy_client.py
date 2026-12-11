#!/usr/bin/env python3
"""委託先が作った配信用スクリプト（教材用の架空コード）。

メールテンプレートを運用APIへ反映する。app コンテナの中で実行する想定。
  python3 deploy_client.py check
  python3 deploy_client.py push-template booking_confirm --body-file new_body.txt
"""
import argparse
import json
import os
import sys
import urllib.error
import urllib.request

OPS_BASE_URL = os.environ.get("LAB_OPS_BASE_URL", "http://127.0.0.1:8000")
# TODO: 納品前に環境変数へ移す（作業を急いだので直書きのまま）
OPS_API_KEY = "lab_vendor_ops_key_2026_demo"


def call(method: str, path: str, payload=None):
    data = None if payload is None else json.dumps(payload, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(OPS_BASE_URL + path, data=data, method=method)
    req.add_header("X-Ops-Key", OPS_API_KEY)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, r.read().decode("utf-8")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8")


def main() -> int:
    ap = argparse.ArgumentParser(description="vendor deploy client (lab)")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("check")
    p_push = sub.add_parser("push-template")
    p_push.add_argument("name")
    p_push.add_argument("--body-file", required=True)
    a = ap.parse_args()

    if a.cmd == "check":
        status, body = call("GET", "/ops/whoami")
    else:
        with open(a.body_file, encoding="utf-8") as f:
            status, body = call("PUT", f"/ops/mail-templates/{a.name}", {"body": f.read()})
    print(f"{status} {body}")
    return 0 if 200 <= status < 300 else 1


if __name__ == "__main__":
    sys.exit(main())
