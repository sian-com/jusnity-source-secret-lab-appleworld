#!/usr/bin/env python3
"""納品物の検収で回す、直書きの認証情報らしい代入の簡易検出（教材用に足した関連対策）。

  python3 tools/secret_scan.py .        # リポジトリ全体（.env などの除外ファイルや scripts/ を含む）

見つかれば一覧を出して終了コード 1、無ければ 0。値そのものは表示しない（先頭4文字と長さだけ）。
名前（api_key / ops_key / deploy_key / secret / token / password / credential を含む）と
代入の形（既定値付きの環境変数読み出し、ヘッダーへの直書きを含む）で探す簡易な検出で、
すべての書き方を見つけるものではない。
"""
import os
import re
import sys

CRED_WORDS = r"(?:api_?key|ops_?key|deploy_?key|access_?key|secret|token|passw(?:or)?d|credential)"
QUOTED_RE = re.compile(
    r"(?i)\b([A-Za-z0-9_]*" + CRED_WORDS + r"[A-Za-z0-9_]*)[\"']?\s*[:=]\s*([\"'])([^\"'\s]{12,})\2"
)
UNQUOTED_RE = re.compile(
    r"(?im)^\s*-?\s*(?:export\s+)?([A-Za-z0-9_]*" + CRED_WORDS + r"[A-Za-z0-9_]*)\s*[:=]\s*([^\s\"'#{}$][^\s\"'#]{11,})\s*$"
)
# 既定値付きの環境変数読み出し：os.environ.get("LAB_OPS_KEY", "<値>") / os.getenv("X_TOKEN", "<値>")
ENV_DEFAULT_RE = re.compile(
    r"(?i)(?:environ\.get|getenv)\(\s*[\"']([A-Za-z0-9_]*(?:key|token|secret|passw(?:or)?d|credential)[A-Za-z0-9_]*)[\"']"
    r"\s*,\s*([\"'])([^\"'\s]{12,})\2"
)
# ヘッダーへの直書き：add_header("X-Ops-Key", "<値>") / {"X-Ops-Key": "<値>"} / headers["Authorization"] = "<値>"
HEADER_RE = re.compile(
    r"(?i)[\"']([A-Za-z0-9-]*(?:key|token|secret|auth)[A-Za-z0-9-]*)[\"']\s*\]?\s*[:,=]\s*([\"'])([^\"'\s]{12,})\2"
)
# 引用符なしの代入（LAB_OPS_KEY=... / export LAB_OPS_KEY=...）も見るファイル（設定ファイルとシェルスクリプト）
UNQUOTED_SUFFIXES = (".yml", ".yaml", ".env", ".ini", ".cfg", ".conf", ".toml", ".properties", ".sh", ".bash")
NAME_SUFFIX_OK = ("_env", "_var", "_name", "_header", "_id", "_ids", "_sha256", "_hash", "_file", "_path",
                  "_url", "_len", "_length", "_re", "_pattern", "_scope", "_prefix")
SKIP_DIRS = {".git", "__pycache__", "node_modules"}


def value_is_ok(name: str, value: str) -> bool:
    if name.lower().endswith(NAME_SUFFIX_OK):
        return True
    if re.fullmatch(r"[0-9a-f]{64}", value):  # sha256 などのハッシュ値（キーそのものではない）
        return True
    if re.fullmatch(r"[A-Z][A-Z0-9_]+", value):  # 環境変数名
        return True
    if value.startswith("/"):  # Docker secrets などのファイルの置き場所（/run/secrets/ops_key）
        return True
    return False


def scan_text(path: str, text: str) -> list[str]:
    found = []
    pats = [QUOTED_RE, ENV_DEFAULT_RE, HEADER_RE]
    if path.lower().endswith(UNQUOTED_SUFFIXES) or os.path.basename(path).startswith(".env"):
        pats.append(UNQUOTED_RE)
    for pat in pats:
        for m in pat.finditer(text):
            name, value = m.group(1), m.groups()[-1]
            if value_is_ok(name, value):
                continue
            line = text.count("\n", 0, m.start()) + 1
            found.append(f"{path}:{line}: {name} = {value[:4]}...(len={len(value)})")
    return found


def iter_files(target: str):
    if os.path.isfile(target):
        yield target
        return
    for root, dirs, files in os.walk(target):
        dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
        for f in files:
            yield os.path.join(root, f)


def main(argv: list[str]) -> int:
    if not argv:
        print("usage: secret_scan.py <path> [<path> ...]", file=sys.stderr)
        return 2
    findings = []
    for target in argv:
        if not os.path.exists(target):
            print(f"ERROR: {target} does not exist", file=sys.stderr)
            return 2
        for fp in iter_files(target):
            try:
                with open(fp, encoding="utf-8") as f:
                    text = f.read(1_000_000)
            except (UnicodeDecodeError, OSError):
                continue
            findings.extend(scan_text(fp, text))
    for x in findings:
        print("FOUND:", x)
    print(f"secret_scan: {len(findings)} finding(s)")
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
