#!/usr/bin/env bash
# solution（多層修正済み）の4つの層を別々に確かめる。どれか1層の修正を戻すと終了コード 1 で落ちる。
# すべて 127.0.0.1 の自分のラボだけに送る。第三者のシステムには絶対に実行しないこと。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-20680}"
SOURCE_PORT="${LAB_SOURCE_PORT:-20681}"
BASE_URL="http://127.0.0.1:${PORT}"

# 失効済みの旧キー（main の portal/deploy_client.py に直書きされていた試験用の値）。失効の確認にだけ使う。
OLD_KEY="lab_vendor_ops_key_2026_demo"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
RUN_ID="$(date +%s)$RANDOM"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# http METHOD PATH [KEY] [DATA_FILE] -> CODE に HTTP 状態、$TMP_DIR/body に本文
http() {
  local method="$1" path="$2" key="${3:-}" data="${4:-}"
  local args=(-sS -m 5 -o "$TMP_DIR/body" -w '%{http_code}' -X "$method")
  if [[ -n "$key" ]]; then
    args+=(-H "X-Ops-Key: ${key}")
  fi
  if [[ -n "$data" ]]; then
    args+=(-H 'Content-Type: application/json' --data-binary "@${data}")
  fi
  CODE="$(curl "${args[@]}" "${BASE_URL}${path}" 2>/dev/null)" || CODE="000"
}

# expect WANT_CODE WANT_DETAIL LABEL（WANT_DETAIL が空なら本文は見ない）
expect() {
  local want="$1" detail="$2" label="$3"
  if [[ "$CODE" != "$want" ]]; then
    fail "${label}: expected HTTP ${want}, got ${CODE} ($(head -c 200 "$TMP_DIR/body" 2>/dev/null || true))"
  fi
  if [[ -n "$detail" ]]; then
    python3 - "$TMP_DIR/body" "$detail" "$label" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception as e:
    sys.exit(f"FAIL: {sys.argv[3]}: body is not JSON ({e})")
if d != {"detail": sys.argv[2]}:
    sys.exit(f"FAIL: {sys.argv[3]}: unexpected body {d}")
PY
  fi
}

template_json() {  # template_json MARK OUTFILE
  python3 - "$1" > "$2" <<'PY'
import json, sys
print(json.dumps({"body": "{agency_name} ご担当者様\n\n検証マーカー " + sys.argv[1] + "\n"}, ensure_ascii=False))
PY
}

preview_has() {  # preview_has MARK -> 0 if the public preview contains MARK
  curl -fsS -m 5 "${BASE_URL}/notify/preview/booking_confirm" > "$TMP_DIR/preview.txt" || fail "public preview is not reachable"
  grep -qF "$1" "$TMP_DIR/preview.txt"
}

issue_key() {  # issue_key KEY_ID SCOPE -> stdout に平文キー
  local out
  out="$(docker compose exec -T app python3 keyadmin.py issue --key-id "$1" --scope "$2")" || fail "keyadmin issue $1 failed"
  if [[ ! "$out" =~ ^labk_[A-Za-z0-9_-]{20,}$ ]]; then
    fail "keyadmin issue $1 returned an unexpected value"
  fi
  printf '%s' "$out"
}

wait_ready() {
ready_ok=0
for _ in $(seq 1 30); do
  if curl -fsS -m 2 "${BASE_URL}/ready" > "$TMP_DIR/ready.json" 2>/dev/null \
    && python3 - "$TMP_DIR/ready.json" <<'PY' 2>/dev/null
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
sys.exit(0 if d.get("service") == "jusnity-ops-portal-lab" and d.get("variant") == "hardened-solution" and d.get("templates_seeded") == 2 else 1)
PY
  then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-ops-portal-lab (hardened-solution) did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
wait_ready

DEV_KEY="$(issue_key "verify-dev-${RUN_ID}" dev)"
DEPLOY_KEY="$(issue_key "verify-deploy-${RUN_ID}" deploy)"
ROT_KEY="$(issue_key "verify-rotate-${RUN_ID}" deploy)"

echo "=== [1] Layer 1: the old source storage is not reachable from outside ==="
set +e
curl -sS -m 3 -o /dev/null "http://127.0.0.1:${SOURCE_PORT}/" 2>/dev/null
src_rc=$?
set -e
if [[ "$src_rc" -ne 7 ]]; then
  fail "expected connection refused (curl rc=7) on 127.0.0.1:${SOURCE_PORT}, got rc=${src_rc}. The main lab may still be running, or another service uses this port: run 'docker compose down -v' on the main branch (or stop that service) and retry"
fi

app_cid="$(docker compose ps -q app)"
gw_cid="$(docker compose ps -q gateway)"
src_cid="$(docker compose ps -q source_host)"
if [[ -z "$app_cid" || -z "$gw_cid" || -z "$src_cid" ]]; then
  fail "expected app, gateway and source_host containers to be running"
fi
python3 - "$app_cid" "$gw_cid" "$src_cid" "$PORT" <<'PY'
import json, subprocess, sys
app_cid, gw_cid, src_cid, port = sys.argv[1:5]
def info(cid):
    out = subprocess.check_output(["docker", "inspect", cid], text=True)
    return json.loads(out)[0]
for label, cid in (("app", app_cid), ("source_host", src_cid)):
    d = info(cid)
    if d["State"]["Status"] != "running":
        sys.exit(f"FAIL: {label} is not running")
    if any(v for v in (d["NetworkSettings"]["Ports"] or {}).values()):
        sys.exit(f"FAIL: {label} has published host ports: {d['NetworkSettings']['Ports']}")
    nets = list((d["NetworkSettings"].get("Networks") or {}).keys())
    if not nets:
        sys.exit(f"FAIL: {label} is not attached to any network")
    for n in nets:
        ni = json.loads(subprocess.check_output(["docker", "network", "inspect", n], text=True))[0]
        if not ni.get("Internal"):
            sys.exit(f"FAIL: {label} is attached to non-internal network {n} (expected internal: true only)")
gw = info(gw_cid)["NetworkSettings"]["Ports"] or {}
published = {k: v for k, v in gw.items() if v}
if list(published) != ["8080/tcp"] or len(published["8080/tcp"]) != 1:
    sys.exit(f"FAIL: gateway must publish exactly one port: {gw}")
b = published["8080/tcp"][0]
if b.get("HostIp") != "127.0.0.1" or b.get("HostPort") != port:
    sys.exit(f"FAIL: gateway binding is not 127.0.0.1:{port}: {b}")
PY

# 正の対照：保守用のループバックからは一覧が読める（source_host が動いていて中身もある）
docker compose exec -T source_host wget -q -O - "http://127.0.0.1:8080/portal/" > "$TMP_DIR/src_local.html" \
  || fail "maintainer loopback access to source_host failed (service down?)"
grep -qF "server.py" "$TMP_DIR/src_local.html" || fail "source_host loopback listing does not contain server.py"

# 外向きのアドレス（ループバック以外）からは 403
src_ip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$src_cid" | awk '{print $1}')"
if [[ -z "$src_ip" ]]; then
  fail "could not resolve source_host container address"
fi
for p in "/" "/portal/" "/portal/deploy_client.py"; do
  set +e
  docker compose exec -T source_host wget -S -O /dev/null "http://${src_ip}:8080${p}" > "$TMP_DIR/wget.txt" 2>&1
  wrc=$?
  set -e
  if [[ "$wrc" -eq 0 ]] || ! grep -q "403 Forbidden" "$TMP_DIR/wget.txt"; then
    fail "expected 403 from source_host via ${src_ip}${p} (rc=${wrc}): $(tr '\n' ' ' < "$TMP_DIR/wget.txt" | head -c 200)"
  fi
done

# 入口の gateway 経由でもソースは読めない
for p in "/source/" "/portal/" "/portal/deploy_client.py" "/deploy_client.py" "/server.py"; do
  http GET "$p"
  expect 404 "not_found" "gateway ${p}"
done
echo "PASS [1]: :${SOURCE_PORT} refused, only gateway is published on 127.0.0.1:${PORT}, app/source_host are on internal networks only, non-loopback access to source_host is 403 (loopback listing OK), gateway does not serve source paths."

echo "=== [2] Layer 2: no credential is hard-coded in the repository or in the container ==="
python3 - "$OLD_KEY" <<'PY'
import os, sys
old = sys.argv[1]
# 旧キーを失効の試験用に書いている検証スクリプト2本だけを除く（scripts/ のほかのファイルは調べる）
allow = {os.path.join(".", "scripts", "verify_fixed.sh"), os.path.join(".", "scripts", "reproduce.sh")}
hits = []
for root, dirs, files in os.walk("."):
    dirs[:] = [d for d in dirs if d not in (".git", "__pycache__", "node_modules")]
    for f in files:
        fp = os.path.join(root, f)
        if fp in allow:
            continue
        try:
            if old in open(fp, encoding="utf-8", errors="ignore").read():
                hits.append(fp)
        except OSError:
            pass
if hits:
    sys.exit(f"FAIL: old key literal still present in {hits}")
PY
# 設定ファイル（.env を含む）を展開した結果にも旧キーの値が無いこと
docker compose config > "$TMP_DIR/compose_config.yml" 2>/dev/null || fail "docker compose config failed"
if grep -qF "$OLD_KEY" "$TMP_DIR/compose_config.yml"; then
  fail "old key literal appears in the resolved compose configuration (.env or compose file)"
fi
python3 tools/secret_scan.py . > "$TMP_DIR/scan.txt" \
  || fail "secret_scan found hard-coded credentials: $(cat "$TMP_DIR/scan.txt")"
# 正の対照：検出スクリプトが実際に検出できること（その場で作った見本の値）
python3 - "$TMP_DIR/sample_leak.py" <<'PY'
import secrets, sys
open(sys.argv[1], "w", encoding="utf-8").write('OPS_API_KEY = "' + secrets.token_hex(12) + '"\n')
PY
if python3 tools/secret_scan.py "$TMP_DIR/sample_leak.py" > /dev/null; then
  fail "secret_scan did not detect a planted sample (scanner is not working)"
fi

# 動くキーの直書き：リポジトリ全体（scripts/ を含む）と設定の展開結果にある16文字以上の文字列のうち、
# いま有効なキー（ops_api_keys の revoked = 0）のハッシュと一致するものが無いこと。候補は標準入力で渡す。
# 旧キー（失効の試験用の値）は層4で別に確かめるので候補から外す。
python3 - "$TMP_DIR/compose_config.yml" "$OLD_KEY" > "$TMP_DIR/cands.txt" <<'PY' || fail "could not collect key candidates"
import os, re, sys
tok = re.compile(r"[A-Za-z0-9_\-.~+/=]{16,128}")
out = set()
def add(text):
    for m in tok.finditer(text):
        whole = m.group(0)
        # K=labk_... のように区切り文字でつながった値も、区切った断片ごとに候補にする
        for t in {whole, *re.split(r"[=/]", whole)}:
            t = t.strip(".-=/")
            if len(t) >= 16 and re.search(r"[A-Za-z]", t) and re.search(r"[0-9]", t):
                out.add(t)
for root, dirs, files in os.walk("."):
    dirs[:] = [d for d in dirs if d not in (".git", "__pycache__", "node_modules")]
    for f in files:
        try:
            add(open(os.path.join(root, f), encoding="utf-8", errors="ignore").read(1_000_000))
        except OSError:
            pass
add(open(sys.argv[1], encoding="utf-8", errors="ignore").read())
out.discard(sys.argv[2])
print("\n".join(sorted(out)))
PY
live_check() {  # live_check CANDIDATE_FILE -> stdout に "candidates=N active=M hits=K"
  docker compose exec -T app python3 -c '
import hashlib, os, sqlite3, sys
cands = [x.strip() for x in sys.stdin.read().splitlines() if x.strip()]
con = sqlite3.connect(os.environ.get("LAB_DB_PATH", "/data/lab_ops.db"))
active = {r[0] for r in con.execute("SELECT key_sha256 FROM ops_api_keys WHERE revoked = 0")}
hits = [c for c in cands if hashlib.sha256(c.encode("utf-8")).hexdigest() in active]
print(f"candidates={len(cands)} active={len(active)} hits={len(hits)}")
' < "$1"
}
live_check "$TMP_DIR/cands.txt" > "$TMP_DIR/live.txt" || fail "could not check key candidates against active keys"
if ! grep -qE '^candidates=[1-9][0-9]* active=[1-9][0-9]* hits=0$' "$TMP_DIR/live.txt"; then
  fail "a string in the repository or resolved compose config matches an active key (or the check did not run): $(cat "$TMP_DIR/live.txt")"
fi
# 正の対照：その場で発行した有効なキーを候補に混ぜると検出できること
{ cat "$TMP_DIR/cands.txt"; printf '%s\n' "$DEPLOY_KEY"; } > "$TMP_DIR/cands_planted.txt"
live_check "$TMP_DIR/cands_planted.txt" > "$TMP_DIR/live_planted.txt" || fail "live key check (planted) failed to run"
grep -qE ' hits=1$' "$TMP_DIR/live_planted.txt" || fail "live key check did not detect a planted active key: $(cat "$TMP_DIR/live_planted.txt")"

docker compose exec -T app python3 - "$OLD_KEY" > "$TMP_DIR/app_scan.txt" <<'PY' || fail "could not scan /app inside the app container"
import os, sys
old = sys.argv[1]
hits, n = [], 0
for root, dirs, files in os.walk("/app"):
    for f in files:
        n += 1
        fp = os.path.join(root, f)
        try:
            if old in open(fp, encoding="utf-8", errors="ignore").read():
                hits.append(fp)
        except OSError:
            pass
print(f"files={n} hits={len(hits)}")
PY
if ! grep -qE '^files=[1-9][0-9]* hits=0$' "$TMP_DIR/app_scan.txt"; then
  fail "old key literal found in /app or /app is empty: $(cat "$TMP_DIR/app_scan.txt")"
fi

set +e
docker compose exec -T app python3 deploy_client.py check > "$TMP_DIR/dc_nokey.txt" 2>&1
dc_rc=$?
set -e
if [[ "$dc_rc" -ne 2 ]] || ! grep -qF "LAB_OPS_KEY is not set" "$TMP_DIR/dc_nokey.txt"; then
  fail "deploy_client.py without LAB_OPS_KEY must exit 2 without a fallback key (rc=${dc_rc}): $(cat "$TMP_DIR/dc_nokey.txt")"
fi
docker compose exec -T -e LAB_OPS_KEY="$DEPLOY_KEY" app python3 deploy_client.py check > "$TMP_DIR/dc_ok.txt" \
  || fail "deploy_client.py with LAB_OPS_KEY failed: $(cat "$TMP_DIR/dc_ok.txt")"
grep -qF "\"key_id\": \"verify-deploy-${RUN_ID}\"" "$TMP_DIR/dc_ok.txt" || fail "deploy_client.py check did not authenticate as the issued key"
echo "PASS [2]: no old key literal in repo (including .env and scripts/, except the two test scripts), resolved compose config or /app, secret_scan 0 findings over the whole repo (and detects a planted sample), no repo string matches an active key (and a planted active key is detected), deploy_client reads the key only from LAB_OPS_KEY."

echo "=== [3] Layer 3: dev scope is read-only, deploy scope can edit production ==="
http GET /ops/whoami "$DEV_KEY"
expect 200 "" "dev whoami"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("scope")=="dev" else "FAIL: dev whoami scope")' "$TMP_DIR/body"
http GET /ops/mail-templates/booking_confirm "$DEV_KEY"
expect 200 "" "dev read template"
cp "$TMP_DIR/body" "$TMP_DIR/orig_template.json"

DEV_MARK="dev-${RUN_ID}"
template_json "$DEV_MARK" "$TMP_DIR/dev_tpl.json"
http PUT /ops/mail-templates/booking_confirm "$DEV_KEY" "$TMP_DIR/dev_tpl.json"
expect 403 "insufficient_scope" "dev edit template"
if preview_has "$DEV_MARK"; then fail "dev key changed the production template despite 403"; fi

DEV_FILE="verify_dev_${RUN_ID}.txt"
CODE="$(curl -sS -m 5 -o "$TMP_DIR/body" -w '%{http_code}' -X PUT -H "X-Ops-Key: ${DEV_KEY}" --data-binary "x ${DEV_MARK}" "${BASE_URL}/ops/files/${DEV_FILE}")" || CODE="000"
expect 403 "insufficient_scope" "dev place file"
http GET "/files/${DEV_FILE}"
expect 404 "not_found" "dev file must not exist"

DEP_MARK="deploy-${RUN_ID}"
template_json "$DEP_MARK" "$TMP_DIR/dep_tpl.json"
http PUT /ops/mail-templates/booking_confirm "$DEPLOY_KEY" "$TMP_DIR/dep_tpl.json"
expect 200 "" "deploy edit template"
preview_has "$DEP_MARK" || fail "deploy key edit is not reflected in the public preview"
python3 - "$TMP_DIR/orig_template.json" > "$TMP_DIR/restore.json" <<'PY'
import json, sys
print(json.dumps({"body": json.load(open(sys.argv[1], encoding="utf-8"))["body"]}, ensure_ascii=False))
PY
http PUT /ops/mail-templates/booking_confirm "$DEPLOY_KEY" "$TMP_DIR/restore.json"
expect 200 "" "deploy restore template"

DEP_FILE="verify_deploy_${RUN_ID}.txt"
CODE="$(curl -sS -m 5 -o "$TMP_DIR/body" -w '%{http_code}' -X PUT -H "X-Ops-Key: ${DEPLOY_KEY}" --data-binary "ok ${DEP_MARK}" "${BASE_URL}/ops/files/${DEP_FILE}")" || CODE="000"
expect 200 "" "deploy place file"
curl -fsS -m 5 "${BASE_URL}/files/${DEP_FILE}" | grep -qF "$DEP_MARK" || fail "deploy file is not served"

http GET /ops/whoami ""
expect 401 "invalid_or_revoked_key" "no key"
http GET /ops/whoami "labk_not_a_real_key_${RUN_ID}"
expect 401 "invalid_or_revoked_key" "unknown key"
http PUT /ops/mail-templates/booking_confirm "" "$TMP_DIR/dev_tpl.json"
expect 401 "invalid_or_revoked_key" "no key edit"
echo "PASS [3]: dev key read 200 / edit template 403 / place file 403 (no change), deploy key edits reflected, missing/unknown key 401."

echo "=== [4] Layer 4: the leaked key is revoked, new keys work, revocation is effective immediately ==="
docker compose exec -T app python3 - "$OLD_KEY" > "$TMP_DIR/hashcheck.txt" <<'PY' || fail "could not read ops_api_keys"
import hashlib, os, sqlite3, sys
con = sqlite3.connect(os.environ.get("LAB_DB_PATH", "/data/lab_ops.db"))
row = con.execute("SELECT key_sha256, revoked FROM ops_api_keys WHERE key_id = 'vendor-dev-01'").fetchone()
print("match" if row and row[0] == hashlib.sha256(sys.argv[1].encode()).hexdigest() else "nomatch", row[1] if row else "none")
PY
if [[ "$(cat "$TMP_DIR/hashcheck.txt")" != "match 1" ]]; then
  fail "vendor-dev-01 must be registered with the old key hash and revoked=1, got: $(cat "$TMP_DIR/hashcheck.txt")"
fi
docker compose exec -T app python3 keyadmin.py list > "$TMP_DIR/keys.txt" || fail "keyadmin list failed"
awk -F'\t' '$1 == "vendor-dev-01" && $2 == "dev" && $3 == "revoked" { found = 1 } END { exit found ? 0 : 1 }' "$TMP_DIR/keys.txt" \
  || fail "keyadmin list does not show vendor-dev-01 as revoked: $(cat "$TMP_DIR/keys.txt")"

OLD_MARK="old-${RUN_ID}"
template_json "$OLD_MARK" "$TMP_DIR/old_tpl.json"
http GET /ops/whoami "$OLD_KEY"
expect 401 "invalid_or_revoked_key" "old key whoami"
http GET /ops/mail-templates/booking_confirm "$OLD_KEY"
expect 401 "invalid_or_revoked_key" "old key read template"
http PUT /ops/mail-templates/booking_confirm "$OLD_KEY" "$TMP_DIR/old_tpl.json"
expect 401 "invalid_or_revoked_key" "old key edit template"
if preview_has "$OLD_MARK"; then fail "old key changed the production template"; fi
OLD_FILE="verify_old_${RUN_ID}.txt"
CODE="$(curl -sS -m 5 -o "$TMP_DIR/body" -w '%{http_code}' -X PUT -H "X-Ops-Key: ${OLD_KEY}" --data-binary "x ${OLD_MARK}" "${BASE_URL}/ops/files/${OLD_FILE}")" || CODE="000"
expect 401 "invalid_or_revoked_key" "old key place file"
http GET "/files/${OLD_FILE}"
expect 404 "not_found" "old key file must not exist"

http GET /ops/whoami "$ROT_KEY"
expect 200 "" "new key before revoke"
docker compose exec -T app python3 keyadmin.py revoke --key-id "verify-rotate-${RUN_ID}" > /dev/null || fail "keyadmin revoke failed"
http GET /ops/whoami "$ROT_KEY"
expect 401 "invalid_or_revoked_key" "new key right after revoke"
http PUT /ops/mail-templates/booking_confirm "$ROT_KEY" "$TMP_DIR/old_tpl.json"
expect 401 "invalid_or_revoked_key" "revoked key edit"

# 再起動（起動時の初期登録を含む）の後も失効が保たれること。
# app を先に再起動してから gateway と source_host を再起動する（同時だと nginx が app の名前解決に失敗することがある）
docker compose restart app > /dev/null 2>&1 || fail "docker compose restart app failed"
docker compose restart gateway source_host > /dev/null 2>&1 || fail "docker compose restart gateway source_host failed"
wait_ready
http GET /ops/whoami "$OLD_KEY"
expect 401 "invalid_or_revoked_key" "old key whoami after restart"
http PUT /ops/mail-templates/booking_confirm "$OLD_KEY" "$TMP_DIR/old_tpl.json"
expect 401 "invalid_or_revoked_key" "old key edit after restart"
http GET /ops/whoami "$ROT_KEY"
expect 401 "invalid_or_revoked_key" "revoked new key after restart"
http GET /ops/whoami "$DEPLOY_KEY"
expect 200 "" "active deploy key after restart"
docker compose exec -T app python3 keyadmin.py list > "$TMP_DIR/keys2.txt" || fail "keyadmin list failed after restart"
awk -F'\t' '$1 == "vendor-dev-01" && $3 == "revoked" { found = 1 } END { exit found ? 0 : 1 }' "$TMP_DIR/keys2.txt" \
  || fail "vendor-dev-01 is not revoked after restart: $(cat "$TMP_DIR/keys2.txt")"
echo "PASS [4]: old key 401 on read/edit/file (no change), vendor-dev-01 revoked with matching hash, revocation of a new key is effective on the next request, revocations survive a restart."

echo "ALL FIXED VERIFICATION CHECKS PASSED"
