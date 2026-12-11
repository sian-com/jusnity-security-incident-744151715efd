#!/usr/bin/env bash
# solution（多層修正済みの構成）を層ごとに独立して検証する。127.0.0.1 上の自分のラボにだけ実行すること。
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
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-lab-d206-site" and d.get("variant")=="hardened-solution" and d.get("db")=="ok" and d.get("public_works")==3 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-lab-d206-site (hardened-solution) did not become ready on ${BASE_URL}" >&2
  exit 1
fi

site_cid="$(docker compose ps -q site_app)"
group_cid="$(docker compose ps -q group_core)"
edge_cid="$(docker compose ps -q edge)"
db_cid="$(docker compose ps -q db)"
for pair in "site_app:${site_cid}" "group_core:${group_cid}" "edge:${edge_cid}" "db:${db_cid}"; do
  if [[ -z "${pair#*:}" ]]; then
    echo "ERROR: container for ${pair%%:*} is not running" >&2
    exit 1
  fi
done

start_max_id="$(docker compose exec -T db psql -U postgres -d lab_site -t -A -c "SELECT coalesce(max(event_id), 0) FROM lab_audit_events;")"
if ! [[ "$start_max_id" =~ ^[0-9]+$ ]]; then
  echo "ERROR: could not read lab_audit_events (got '${start_max_id}')" >&2
  exit 1
fi

echo "=== [1] Layer 1: group_core is alive but unreachable from the subsidiary side (by name and by IP) ==="
docker compose exec -T group_core python3 - > "$TMP_DIR/group_self.json" <<'PY'
import json, urllib.request
out = {}
for path in ("/ready", "/api/group/records"):
    with urllib.request.urlopen("http://127.0.0.1:8000" + path, timeout=3) as r:
        out[path] = {"status": r.status, "body": json.loads(r.read().decode("utf-8"))}
print(json.dumps(out, ensure_ascii=False))
PY
python3 - "$TMP_DIR/group_self.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if d["/ready"]["status"] != 200 or d["/ready"]["body"].get("service") != "jusnity-lab-d206-group-core":
    sys.exit(f"FAIL: group_core is not healthy: {d['/ready']}")
codes = [x.get("record_code") for x in d["/api/group/records"]["body"].get("items", [])]
if codes != ["GRP-LEDGER-7781", "GRP-LEDGER-7782"]:
    sys.exit(f"FAIL: group_core lost its own ledger: {codes}")
PY

group_ips="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$group_cid")"
python3 - "$site_cid" "$group_cid" "$edge_cid" "$group_ips" <<'PY'
import json, subprocess, sys
site_cid, group_cid, edge_cid, ips = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4].split()
if not ips:
    sys.exit("FAIL: group_core has no IP address on any network (cannot verify reachability)")
def nets(cid):
    return set(json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Networks}}", cid], text=True)).keys())
shared = nets(group_cid) & (nets(site_cid) | nets(edge_cid))
if shared:
    sys.exit(f"FAIL: group_core shares networks with the subsidiary side: {shared}")
gp = json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", group_cid], text=True)) or {}
if any(v for v in gp.values()):
    sys.exit(f"FAIL: group_core publishes host ports: {gp}")
PY

targets="group_core ${group_ips}"
docker compose exec -T site_app python3 - $targets > "$TMP_DIR/seg_site.json" <<'PY'
import json, sys, urllib.error, urllib.request
out = {}
for host in sys.argv[1:]:
    url = f"http://{host}:8000/api/group/records"
    try:
        with urllib.request.urlopen(url, timeout=3) as r:
            out[host] = {"status": r.status, "body": r.read().decode("utf-8", "replace")[:300]}
    except urllib.error.HTTPError as e:
        out[host] = {"status": e.code, "body": e.read().decode("utf-8", "replace")[:300]}
    except Exception as e:  # DNS 失敗・接続拒否・タイムアウト
        out[host] = {"status": None, "error": type(e).__name__}
print(json.dumps(out, ensure_ascii=False))
PY
python3 - "$TMP_DIR/seg_site.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if len(d) < 2:
    sys.exit(f"FAIL: expected checks by name and IP, got {d}")
for host, r in d.items():
    if r.get("status") is not None or "GRP-LEDGER" in json.dumps(r):
        sys.exit(f"FAIL: site_app reached group_core via {host}: {r}")
summary = ", ".join("%s=%s" % (h, r.get("error")) for h, r in d.items())
print(f"PASS [1a]: site_app cannot reach group_core by name or IP ({summary}).")
PY

for host in $targets; do
  if out="$(docker compose exec -T edge wget -q -O - -T 3 "http://${host}:8000/api/group/records" 2>&1)"; then
    echo "FAIL: edge reached group_core via ${host}: ${out:0:200}" >&2
    exit 1
  fi
  if [[ "$out" == *"GRP-LEDGER"* ]]; then
    echo "FAIL: edge received group ledger data via ${host}" >&2
    exit 1
  fi
done
echo "PASS [1]: group_core is healthy with its own ledger, has no host ports, shares no network with site_app/edge, and is unreachable from both."

echo "=== [2] Layer 2: management API closed to the outside, leftover account disabled, internal admin still works ==="
for spec in \
  'POST:/mgmt/login:{"username":"lab_netadmin","password":"NetAdmin-Demo-Pass-2026"}' \
  'POST:/mgmt/login:{"username":"lab_maint","password":"maint-0000"}' \
  'GET:/mgmt/status:' \
  'GET:/mgmt:'; do
  method="${spec%%:*}"; rest="${spec#*:}"; path="${rest%%:*}"; body="${rest#*:}"
  if [[ "$method" == "POST" ]]; then
    code="$(curl -s -o "$TMP_DIR/ext.out" -w '%{http_code}' -m 5 -H 'Content-Type: application/json' -d "$body" "${BASE_URL}${path}")"
  else
    code="$(curl -s -o "$TMP_DIR/ext.out" -w '%{http_code}' -m 5 "${BASE_URL}${path}")"
  fi
  if [[ "$code" != "403" ]]; then
    echo "FAIL: expected 403 from the outside for ${method} ${path}, got ${code}" >&2
    exit 1
  fi
  if grep -q '"token"' "$TMP_DIR/ext.out"; then
    echo "FAIL: a management token was returned to the outside for ${path}" >&2
    exit 1
  fi
done
code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 "${BASE_URL}/internal-only")"
if [[ "$code" != "404" ]]; then
  echo "FAIL: expected unknown paths to be closed with 404 on the edge, got ${code}" >&2
  exit 1
fi
curl -fsS -m 5 "${BASE_URL}/portal/" > "$TMP_DIR/portal.html"
if ! grep -q 'data-lab="jusnity-lab-d206-portal"' "$TMP_DIR/portal.html" || ! grep -q 'PW-003' "$TMP_DIR/portal.html"; then
  echo "FAIL: public portal is broken" >&2
  exit 1
fi

docker compose exec -T site_app python3 - > "$TMP_DIR/mgmt_internal.json" <<'PY'
import json, urllib.error, urllib.request
BASE = "http://127.0.0.1:8000"
def call(method, path, body=None, token=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, json.loads(r.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read().decode("utf-8"))
out = {}
out["admin_login"] = call("POST", "/mgmt/login", {"username": "lab_netadmin", "password": "NetAdmin-Demo-Pass-2026"})
tok = out["admin_login"][1].get("token")
out["admin_status"] = call("GET", "/mgmt/status", token=tok)
out["maint_login"] = call("POST", "/mgmt/login", {"username": "lab_maint", "password": "maint-0000"})
out["admin_wrong_pw"] = call("POST", "/mgmt/login", {"username": "lab_netadmin", "password": "wrong-password-xyz"})
out["status_no_token"] = call("GET", "/mgmt/status")
out["unknown_login"] = call("POST", "/mgmt/login", {"username": "x' OR 1=1 --", "password": "whatever-pass"})
print(json.dumps(out, ensure_ascii=False))
PY
python3 - "$TMP_DIR/mgmt_internal.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
st, body = d["admin_login"]
if st != 200 or not body.get("token") or body.get("account") != "lab_netadmin":
    sys.exit(f"FAIL: internal admin login broken: {d['admin_login']}")
st, body = d["admin_status"]
if st != 200 or body.get("device") != "sub-edge-01" or body.get("session_account") != "lab_netadmin":
    sys.exit(f"FAIL: internal admin status broken: {d['admin_status']}")
for k in ("maint_login", "admin_wrong_pw", "unknown_login"):
    if d[k] != [401, {"detail": "invalid_credentials"}]:
        sys.exit(f"FAIL: {k} expected 401 invalid_credentials, got {d[k]}")
if d["status_no_token"] != [401, {"detail": "authentication_required"}]:
    sys.exit(f"FAIL: status without token expected 401, got {d['status_no_token']}")
print("PASS [2]: /mgmt/ returns 403 from the outside, lab_maint is rejected even from the inside, lab_netadmin works only from the inside.")
PY
admin_token="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["admin_login"][1]["token"])' "$TMP_DIR/mgmt_internal.json")"

echo "=== [3] Layer 3: only the edge publishes a host port, non-root app, least-privilege DB role ==="
python3 - "$site_cid" "$group_cid" "$edge_cid" "$db_cid" "$PORT" "$DB_PORT" <<'PY'
import json, socket, subprocess, sys
site_cid, group_cid, edge_cid, db_cid, port, db_port = sys.argv[1:7]
def ports(cid):
    return json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid], text=True)) or {}
for name, cid in (("site_app", site_cid), ("group_core", group_cid), ("db", db_cid)):
    if any(v for v in ports(cid).values()):
        sys.exit(f"FAIL: {name} publishes host ports: {ports(cid)}")
ep = ports(edge_cid)
published = {k: v for k, v in ep.items() if v}
b = published.get("8080/tcp") or []
if set(published) != {"8080/tcp"} or len(b) != 1 or b[0].get("HostIp") != "127.0.0.1" or b[0].get("HostPort") != port:
    sys.exit(f"FAIL: edge binding is not exactly 127.0.0.1:{port}->8080: {ep}")
s = socket.socket()
s.settimeout(2)
try:
    s.connect(("127.0.0.1", int(db_port)))
    sys.exit(f"FAIL: something still listens on the maintenance DB port {db_port}")
except OSError:
    pass
finally:
    s.close()
PY

pid1_uid="$(docker compose exec -T site_app python3 -c 'print([l.split()[1] for l in open("/proc/1/status").read().splitlines() if l.startswith("Uid:")][0])')"
if [[ -z "$pid1_uid" || "$pid1_uid" == "0" ]]; then
  echo "FAIL: site_app PID 1 runs as root (uid=${pid1_uid})" >&2
  exit 1
fi

docker compose exec -T site_app python3 - <<'PY'
import os, sys, psycopg
queries = [
    ("secret_keys", "SELECT key_material FROM edge_uplink_keys LIMIT 1"),
    ("account_note_column", "SELECT note FROM mgmt_accounts LIMIT 1"),
    ("audit_select", "SELECT * FROM lab_audit_events LIMIT 1"),
    ("audit_update", "UPDATE lab_audit_events SET decision = 'allowed'"),
    ("audit_delete", "DELETE FROM lab_audit_events"),
    ("audit_truncate", "TRUNCATE lab_audit_events"),
    ("account_update", "UPDATE mgmt_accounts SET is_enabled = TRUE WHERE username = 'lab_maint'"),
    ("design_delete", "DELETE FROM design_files"),
    ("create_table", "CREATE TABLE lab_tmp_probe (x int)"),
]
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    row = conn.execute("SELECT rolsuper, rolcreaterole, rolcreatedb, rolbypassrls FROM pg_roles WHERE rolname = current_user").fetchone()
    if row != (False, False, False, False):
        sys.exit(f"FAIL: app DB role has elevated attributes {row}")
    for label, sql in queries:
        try:
            with conn.transaction():
                conn.execute(sql)
                raise RuntimeError("probe-succeeded")
        except psycopg.Error as exc:
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: {label} failed with unexpected sqlstate={exc.sqlstate}")
        except RuntimeError:
            sys.exit(f"FAIL: {label} unexpectedly succeeded")
    n = conn.execute("SELECT count(*) FROM design_files").fetchone()[0]
    if n != 2:
        sys.exit(f"FAIL: app can no longer read design_files (count={n})")
print(f"PASS [3]: only edge publishes 127.0.0.1 port, app runs non-root, DB role has no elevated attributes and {len(queries)} forbidden operations were denied with 42501.")
PY

echo "=== [4] Layer 4: exact 1-to-1 audit events without secrets ==="
code_ok="$(curl -s -o "$TMP_DIR/df101.json" -w '%{http_code}' -m 5 -H "Authorization: Bearer tok_staff_demo_0001" "${BASE_URL}/files/DF-101")"
code_noauth="$(curl -s -o /dev/null -w '%{http_code}' -m 5 "${BASE_URL}/files/DF-101")"
code_missing="$(curl -s -o /dev/null -w '%{http_code}' -m 5 -H "Authorization: Bearer tok_staff_demo_0001" "${BASE_URL}/files/DF-999")"
code_badtok="$(curl -s -o /dev/null -w '%{http_code}' -m 5 -H "Authorization: Bearer tok_invalid_9999" -H "X-Forwarded-For: 203.0.113.99" "${BASE_URL}/files/DF-101")"
if [[ "$code_ok/$code_noauth/$code_missing/$code_badtok" != "200/401/404/401" ]]; then
  echo "FAIL: file access statuses expected 200/401/404/401, got ${code_ok}/${code_noauth}/${code_missing}/${code_badtok}" >&2
  exit 1
fi
if ! grep -q 'DESIGN-CONFIDENTIAL-DF101' "$TMP_DIR/df101.json"; then
  echo "FAIL: staff could not read DF-101" >&2
  exit 1
fi

edge_ips="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$edge_cid")"
docker compose exec -T db psql -U postgres -d lab_site -t -A \
  -c "SELECT coalesce(json_agg(t)::text, '[]') FROM (SELECT actor, source_ip, event_kind, target_ref, decision FROM lab_audit_events WHERE event_id > ${start_max_id} ORDER BY event_id) t;" \
  > "$TMP_DIR/audit.json"
python3 - "$TMP_DIR/audit.json" "$admin_token" "$edge_ips" <<'PY'
import ipaddress, json, pathlib, sys
raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
admin_token = sys.argv[2]
edge_ips = set(sys.argv[3].split())
if not edge_ips:
    sys.exit("FAIL: could not determine edge container IP")
rows = json.loads(raw)
dev = "device:sub-edge-01"
expected = [
    ("lab_netadmin", "mgmt_login", dev, "allowed"),
    ("lab_netadmin", "mgmt_status", dev, "allowed"),
    ("lab_maint", "mgmt_login", dev, "denied_disabled_account"),
    ("lab_netadmin", "mgmt_login", dev, "denied_bad_credentials"),
    (None, "mgmt_status", dev, "denied_unauthenticated"),
    ("invalid_username", "mgmt_login", dev, "denied_unknown_account"),
    ("ST-0001", "file_access", "file:DF-101", "allowed"),
    (None, "file_access", "file:DF-101", "denied_unauthenticated"),
    ("ST-0001", "file_access", "file:DF-999", "denied_not_found"),
    (None, "file_access", "file:DF-101", "denied_unauthenticated"),
]
actual = [(r["actor"], r["event_kind"], r["target_ref"], r["decision"]) for r in rows]
if actual != expected:
    sys.exit(f"FAIL: audit rows mismatch\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}")
for i, r in enumerate(rows):
    ip = r.get("source_ip") or ""
    if not ip:
        sys.exit(f"FAIL: audit row {i} has no source_ip")
    try:
        ipaddress.ip_address(ip)
    except ValueError:
        sys.exit(f"FAIL: audit row {i} has invalid source_ip: {ip}")
    if i < 6 and ip != "127.0.0.1":
        sys.exit(f"FAIL: internal management request row {i} should come from 127.0.0.1, got {ip}")
    if i >= 6 and (ip in edge_ips or ip == "203.0.113.99"):
        sys.exit(f"FAIL: external file request row {i} should carry the edge-side client address, got {ip}")
for secret in ("NetAdmin-Demo-Pass-2026", "maint-0000", "wrong-password-xyz", "whatever-pass", "tok_", admin_token,
               "DESIGN-CONFIDENTIAL", "090-0000-", "OR 1=1"):
    if secret and secret in raw:
        sys.exit(f"FAIL: sensitive value leaked into lab_audit_events: {secret[:12]}...")
print(f"PASS [4]: all {len(actual)} audited requests matched 1-to-1 in lab_audit_events with no passwords, tokens, or file contents.")
PY

echo "ALL FIXED VERIFICATION CHECKS PASSED"
