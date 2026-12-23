#!/usr/bin/env bash
# © Broadcom. All Rights Reserved.
# The term "Broadcom" refers to Broadcom Inc. and/or its subsidiaries.
# SPDX-License-Identifier: Apache-2.0
#
# Exercises testbed-registry.sh against a fake nimbus-ctl. No Nimbus access
# is needed. Run: ./hack/e2e/nimbus/test/registry_test.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REG="${HERE}/../testbed-registry.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

export VMOP_NIMBUS_HOME="${WORK}/home"
export VMOP_NIMBUS_SESSION="session-a"
export NIMBUS_CTL="${WORK}/fake-nimbus-ctl"
export FAKE_LIST="${WORK}/list.json"
export FAKE_CALLS="${WORK}/calls.log"
export FAKE_EXTEND_RC=0

# Fake nimbus-ctl: serves a canned testbed listing and records extensions.
cat > "${NIMBUS_CTL}" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"--testbed list"* ]]; then
    if [[ "$*" != *"--nimbus "* ]]; then
        echo "unscoped list: pass --nimbus <pod>" >&2
        exit 3
    fi
    cat "${FAKE_LIST}"
    exit 0
fi
if [[ "$*" == *"extend-lease"* ]]; then
    echo "$*" >> "${FAKE_CALLS}"
    exit "${FAKE_EXTEND_RC}"
fi
echo "unexpected: $*" >&2
exit 2
EOF
chmod +x "${NIMBUS_CTL}"

NOW="$(date +%s)"
# epoch-based expiry values: 3 days, 30 days remaining.
# Mirrors the real `nimbus-ctl --testbed list -F json` shape: a banner line,
# then json_info -> <pod> -> <testbedID> -> {name, lease}.
write_list() {
    python3 - "${FAKE_LIST}" "${NOW}" <<'PY'
import datetime, json, sys
path, now = sys.argv[1], int(sys.argv[2])
def lease(days):
    t = datetime.datetime.fromtimestamp(now + days * 86400, datetime.timezone.utc)
    return t.strftime("%Y-%m-%d %H:%M:%S +0000")
doc = {"json_info": {"lvn-cm5w1-vc1": {
    "AAAAAAA": {"name": "vmop-e2e-a", "lease": lease(3)},
    "BBBBBBB": {"name": "vmop-e2e-b", "lease": lease(30)}}}}
with open(path, "w") as f:
    f.write(".\n" + "=" * 80 + "\n\n" + json.dumps(doc) + "\n")
PY
}
write_list

PASS=0; FAIL=0
check() {
    local desc="$1"; shift
    if "$@"; then
        PASS=$((PASS + 1)); echo "ok   - ${desc}"
    else
        FAIL=$((FAIL + 1)); echo "FAIL - ${desc}"
    fi
}
reg() { bash "${REG}" "$@"; }

check "register rejects a testbed Nimbus does not know" \
    bash -c "! bash '${REG}' register vmop-missing --pod lvn-cm5w1-vc1 >/dev/null 2>&1"

check "register requires a pod, so Nimbus is never scanned unscoped" \
    bash -c "! bash '${REG}' register vmop-missing >/dev/null 2>&1"

check "register a known testbed with capabilities" \
    reg register vmop-e2e-a --pod lvn-cm5w1-vc1 --location sc --capability vds --capability vmservice

check "register refuses to overwrite without --force" \
    bash -c "! bash '${REG}' register vmop-e2e-a >/dev/null 2>&1"

reg register vmop-e2e-b --pod lvn-cm5w1-vc1 --location sc >/dev/null

check "registry entry is authorized and caches expiry" \
    bash -c "jq -e '.authorized==true and .expires_at>0' '${VMOP_NIMBUS_HOME}/testbeds/vmop-e2e-a.json' >/dev/null"

check "debug testbed (not registered) cannot be locked" \
    bash -c "! bash '${REG}' lock vmop-debug >/dev/null 2>&1"

check "first session takes the lock" reg lock vmop-e2e-a

check "re-entrant lock from same session is a no-op" reg lock vmop-e2e-a

check "second session is refused while lock is held" \
    bash -c "VMOP_NIMBUS_SESSION=session-b bash '${REG}' lock vmop-e2e-a >/dev/null 2>&1; test \$? -ne 0"

check "non-owner cannot unlock without --force" \
    bash -c "VMOP_NIMBUS_SESSION=session-b bash '${REG}' unlock vmop-e2e-a >/dev/null 2>&1; test \$? -ne 0"

check "owner unlocks" reg unlock vmop-e2e-a

check "stale lock (expired TTL) is taken over" \
    bash -c "
        mkdir -p '${VMOP_NIMBUS_HOME}/locks/vmop-e2e-a'
        echo '{\"session\":\"dead\",\"acquired_at\":1,\"expires_at\":2}' > '${VMOP_NIMBUS_HOME}/locks/vmop-e2e-a/owner.json'
        bash '${REG}' lock vmop-e2e-a >/dev/null 2>&1 && jq -e '.session==\"session-a\"' '${VMOP_NIMBUS_HOME}/locks/vmop-e2e-a/owner.json' >/dev/null"
reg unlock vmop-e2e-a >/dev/null

check "set-version records deployed versions" \
    bash -c "bash '${REG}' set-version vmop-e2e-a vm_operator_image=v1.2.3 crds=2026.12 >/dev/null && jq -e '.versions.vm_operator_image==\"v1.2.3\"' '${VMOP_NIMBUS_HOME}/testbeds/vmop-e2e-a.json' >/dev/null"

# renew-due: vmop-e2e-a (3 days left) is inside the 7-day window; -b (30 days) is not.
rm -f "${FAKE_CALLS}"
reg renew-due >/dev/null 2>&1
check "renew-due extends only testbeds inside the window" \
    bash -c "test -f '${FAKE_CALLS}' && grep -q 'vmop-e2e-a' '${FAKE_CALLS}' && ! grep -q 'vmop-e2e-b' '${FAKE_CALLS}'"
check "renewal requests a lease from now, bounded to 14 days" \
    bash -c "grep -q -- '--lease 14 --fromNow' '${FAKE_CALLS}'"

rm -f "${FAKE_CALLS}"
reg renew-due --dry-run >/dev/null 2>&1
check "renew-due --dry-run makes no extension call" \
    bash -c "! test -f '${FAKE_CALLS}'"

FAKE_EXTEND_RC=1 reg renew-due >/dev/null 2>&1
check "failed extension makes renew-due exit nonzero (retried later)" \
    bash -c "FAKE_EXTEND_RC=1 bash '${REG}' renew-due >/dev/null 2>&1; test \$? -ne 0"

check "unregister refuses a locked testbed" \
    bash -c "bash '${REG}' lock vmop-e2e-b >/dev/null && ! bash '${REG}' unregister vmop-e2e-b >/dev/null 2>&1; bash '${REG}' unlock vmop-e2e-b >/dev/null"

# register reads pod, location and testbed ID from testbedInfo.json.
cat > "${WORK}/testbedInfo.json" <<'EOF'
{"name":"vmop-e2e-a","podname":"lvn-cm5w1-vc1","nimbusLocation":"lvn","testbedID":"YAaPLOn"}
EOF
reg register vmop-e2e-a --testbed-info "${WORK}/testbedInfo.json" --force >/dev/null
check "register reads pod, location and testbed ID from testbedInfo" \
    bash -c "jq -e '.pod==\"lvn-cm5w1-vc1\" and .location==\"lvn\" and .testbed_id==\"YAaPLOn\"' '${VMOP_NIMBUS_HOME}/testbeds/vmop-e2e-a.json' >/dev/null"

# nimbus-ctl.sh: token exchange against a local stand-in for the Broadcom token endpoint.
PORT_FILE="${WORK}/port"
cat > "${WORK}/token_server.py" <<'EOF'
import http.server, json, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers.get("content-length", 0)))
        ok = self.headers.get("authorization", "") == "Basic b"
        body = json.dumps({"access_token": "tok-abc"} if ok else {"error": "invalid_client"}).encode()
        self.send_response(200 if ok else 401)
        self.send_header("content-type", "application/json")
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a): pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(srv.server_port))
srv.serve_forever()
EOF
python3 "${WORK}/token_server.py" "${PORT_FILE}" &
SERVER_PID=$!
trap 'kill ${SERVER_PID} 2>/dev/null; rm -rf "${WORK}"' EXIT
for _ in $(seq 50); do [[ -s "${PORT_FILE}" ]] && break; sleep 0.1; done
WRAP="${HERE}/../nimbus-ctl.sh"
cat > "${WORK}/fake-ctl-bin" <<'EOF'
#!/usr/bin/env bash
echo "jwt=${NIMBUS_JWT_ACCESS_TOKEN:-missing}"
EOF
chmod +x "${WORK}/fake-ctl-bin"

check "nimbus-ctl wrapper exchanges the refresh token for an access token" \
    bash -c "NIMBUS_CTL_BIN='${WORK}/fake-ctl-bin' NIMBUS_TOKEN_URL=http://127.0.0.1:$(cat "${PORT_FILE}")/token NIMBUS_BEARER_TOKEN=b NIMBUS_REFRESH_TOKEN=r NIMBUS_JWT_ACCESS_TOKEN= bash '${WRAP}' | grep -qx 'jwt=tok-abc'"

check "nimbus-ctl wrapper keeps an access token that is already set" \
    bash -c "NIMBUS_CTL_BIN='${WORK}/fake-ctl-bin' NIMBUS_JWT_ACCESS_TOKEN=preset bash '${WRAP}' | grep -qx 'jwt=preset'"

check "nimbus-ctl wrapper fails clearly when the token request is rejected" \
    bash -c "! NIMBUS_CTL_BIN='${WORK}/fake-ctl-bin' NIMBUS_TOKEN_URL=http://127.0.0.1:$(cat "${PORT_FILE}")/token NIMBUS_BEARER_TOKEN=wrong NIMBUS_REFRESH_TOKEN=r NIMBUS_JWT_ACCESS_TOKEN= bash '${WRAP}' 2>'${WORK}/err' ; grep -q invalid_client '${WORK}/err'"

check "nimbus-ctl wrapper fails when no credentials are present" \
    bash -c "! env -u NIMBUS_JWT_ACCESS_TOKEN -u NIMBUS_BEARER_TOKEN -u NIMBUS_REFRESH_TOKEN NIMBUS_CTL_BIN='${WORK}/fake-ctl-bin' bash '${WRAP}' >/dev/null 2>&1"

# Lock identity: owner label, worktree, and host are recorded and shown.
reg unlock vmop-e2e-a >/dev/null 2>&1 || true
reg lock vmop-e2e-a --owner smoke-runner >/dev/null
check "lock records owner label, worktree, host and timestamps" \
    bash -c "jq -e '.owner==\"smoke-runner\" and (.worktree|length>0) and (.host|length>0) and .acquired_at>0 and .expires_at>.acquired_at' '${VMOP_NIMBUS_HOME}/locks/vmop-e2e-a/owner.json' >/dev/null"

check "lock-info shows who holds the lock" \
    bash -c "bash '${REG}' lock-info vmop-e2e-a | grep -q 'owner:    smoke-runner'"

check "refused lock names the holder and how to reset it" \
    bash -c "out=\$(VMOP_NIMBUS_SESSION=session-b bash '${REG}' lock vmop-e2e-a 2>&1); grep -q 'unlock vmop-e2e-a --force' <<< \"\$out\""

check "refused lock message includes the holder owner label" \
    bash -c "out=\$(VMOP_NIMBUS_SESSION=session-b bash '${REG}' lock vmop-e2e-a 2>&1); grep -q 'smoke-runner' <<< \"\$out\""

check "holder re-locking extends the lease instead of failing" \
    bash -c "before=\$(jq .expires_at '${VMOP_NIMBUS_HOME}/locks/vmop-e2e-a/owner.json'); sleep 1; bash '${REG}' lock vmop-e2e-a --ttl-hours 8 >/dev/null; after=\$(jq .expires_at '${VMOP_NIMBUS_HOME}/locks/vmop-e2e-a/owner.json'); test \$after -gt \$before"

check "--force reset releases an abandoned lock and reports the displaced holder" \
    bash -c "out=\$(VMOP_NIMBUS_SESSION=session-b bash '${REG}' unlock vmop-e2e-a --force 2>&1); grep -q 'force-releasing lock held by' <<< \"\$out\" && test ! -d '${VMOP_NIMBUS_HOME}/locks/vmop-e2e-a'"

# Separate processes in the same agent session must share lock ownership.
check "unlock from a separate process in the same session succeeds" \
    bash -c "unset VMOP_NIMBUS_SESSION; export CLAUDE_CODE_SESSION_ID=agent-1; bash '${REG}' lock vmop-e2e-b >/dev/null && bash '${REG}' unlock vmop-e2e-b >/dev/null 2>&1"

echo
echo "passed: ${PASS}  failed: ${FAIL}"
[[ "${FAIL}" -eq 0 ]]
