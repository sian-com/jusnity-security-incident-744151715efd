#!/usr/bin/env bash
# main（脆弱な構成）で4つの論点を再現する。127.0.0.1 上の自分のラボにだけ実行すること。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-24760}"
DB_PORT="${LAB_DB_PORT:-24761}"
BASE_URL="http://127.0.0.1:${PORT}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-lab-d206-site" and d.get("db")=="ok" and d.get("public_works")==3 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-lab-d206-site did not become ready on ${BASE_URL}" >&2
  exit 1
fi

pre_max="$(docker compose exec -T db psql -U postgres -d lab_site -t -A -c "SELECT coalesce(max(event_id), 0) FROM lab_audit_events;")"
if ! [[ "$pre_max" =~ ^[0-9]+$ ]]; then
  echo "ERROR: could not read lab_audit_events (got '${pre_max}')" >&2
  exit 1
fi

echo "=== [1] Segmentation: the subsidiary server can read the group core ledger ==="
docker compose exec -T site_app python3 - > "$TMP_DIR/seg.json" <<'PY'
import json, urllib.request
with urllib.request.urlopen("http://group_core:8000/api/group/records", timeout=3) as r:
    print(json.dumps({"status": r.status, "body": json.loads(r.read().decode("utf-8"))}, ensure_ascii=False))
PY
python3 - "$TMP_DIR/seg.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
codes = [x.get("record_code") for x in d["body"].get("items", [])]
if d["status"] != 200 or codes != ["GRP-LEDGER-7781", "GRP-LEDGER-7782"]:
    sys.exit(f"FAIL: expected site_app to read the group ledger on vulnerable main, got {d}")
print(f"REPRODUCED [1]: site_app reached group_core and read {len(codes)} group ledger records ({', '.join(codes)}).")
PY

echo "=== [2] Edge management: the management API is open to the outside and the leftover account still works ==="
code="$(curl -s -o "$TMP_DIR/login.json" -w '%{http_code}' -m 5 -H 'Content-Type: application/json' \
  -d '{"username":"lab_maint","password":"maint-0000"}' "${BASE_URL}/mgmt/login")"
if [[ "$code" != "200" ]]; then
  echo "FAIL: expected leftover account login from the outside to succeed on vulnerable main, got ${code}" >&2
  exit 1
fi
token="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["token"])' "$TMP_DIR/login.json")"
code="$(curl -s -o "$TMP_DIR/status.json" -w '%{http_code}' -m 5 -H "Authorization: Bearer ${token}" "${BASE_URL}/mgmt/status")"
python3 - "$code" "$TMP_DIR/status.json" <<'PY'
import json, pathlib, sys
code, path = sys.argv[1], sys.argv[2]
d = json.loads(pathlib.Path(path).read_text(encoding="utf-8"))
if code != "200" or d.get("device") != "sub-edge-01" or d.get("session_account") != "lab_maint":
    sys.exit(f"FAIL: expected /mgmt/status as lab_maint from the outside, got {code} {d}")
print("REPRODUCED [2]: logged in as the unused account lab_maint from the outside and read the device status of sub-edge-01.")
PY

echo "=== [3] Maintenance DB port is open on the host and the app DB role is SUPERUSER ==="
python3 - "$DB_PORT" <<'PY'
import socket, sys
s = socket.socket()
s.settimeout(2)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except OSError as exc:
    sys.exit(f"FAIL: expected DB port {sys.argv[1]} to be open on vulnerable main ({exc})")
finally:
    s.close()
PY
docker compose exec -T site_app python3 - > "$TMP_DIR/db.json" <<'PY'
import json, os, psycopg
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    sup = conn.execute("SELECT usesuper FROM pg_user WHERE usename = current_user").fetchone()[0]
    key = conn.execute("SELECT key_material FROM edge_uplink_keys LIMIT 1").fetchone()[0]
print(json.dumps({"is_super": sup, "key": key}))
PY
python3 - "$TMP_DIR/db.json" "$DB_PORT" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if d.get("is_super") is not True or not str(d.get("key", "")).startswith("demo-uplink-key-"):
    sys.exit(f"FAIL: expected SUPERUSER role that can read edge_uplink_keys on vulnerable main, got {d}")
print(f"REPRODUCED [3]: DB port {sys.argv[2]} is reachable from the host, lab_site_app is SUPERUSER and can read edge_uplink_keys.")
PY

echo "=== [4] Audit trail: logins and file access leave no audit events ==="
curl -s -o /dev/null -m 5 -H 'Content-Type: application/json' -d '{"username":"lab_netadmin","password":"wrong-password"}' "${BASE_URL}/mgmt/login"
curl -fsS -o /dev/null -m 5 -H "Authorization: Bearer tok_staff_demo_0001" "${BASE_URL}/files/DF-101"
curl -s -o /dev/null -m 5 "${BASE_URL}/files/DF-101"
post_new="$(docker compose exec -T db psql -U postgres -d lab_site -t -A -c "SELECT count(*) FROM lab_audit_events WHERE event_id > ${pre_max};")"
if [[ "$post_new" != "0" ]]; then
  echo "FAIL: expected 0 new audit events on vulnerable main, got ${post_new}" >&2
  exit 1
fi
echo "REPRODUCED [4]: management logins (success and failure) and design file access added 0 rows to lab_audit_events."
echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
