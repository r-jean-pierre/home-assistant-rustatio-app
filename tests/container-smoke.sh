#!/usr/bin/env bash
set -Eeuo pipefail

IMAGE="${1:-rustatio-smoke:test}"
TEST_ROOT="$(mktemp -d)"
NET_NAME="rustatio-smoke-net-$$"
TRACKER_CONT="rustatio-smoke-tracker-$$"
APP_CONT="rustatio-smoke-app-$$"

cleanup() {
    docker rm -f "${APP_CONT}" "${TRACKER_CONT}" >/dev/null 2>&1 || true
    docker network rm "${NET_NAME}" >/dev/null 2>&1 || true
    # Clean root-owned files created in /data by the container before removing TEST_ROOT.
    docker run --rm --entrypoint sh -v "${TEST_ROOT}/data:/data" "${IMAGE}" -c 'rm -rf /data/* /data/.[!.]* /data/..?*' >/dev/null 2>&1 || true
    rm -rf -- "${TEST_ROOT}" 2>/dev/null || true
}
trap cleanup EXIT

read_data_file() {
    docker run --rm --entrypoint sh -v "${TEST_ROOT}/data:/data:ro" "${IMAGE}" -c 'cat "$1"' _ "$1"
}

data_file_exists() {
    docker run --rm --entrypoint sh -v "${TEST_ROOT}/data:/data:ro" "${IMAGE}" -c 'test -e "$1"' _ "$1"
}

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    docker logs "${APP_CONT}" 2>&1 | tail -n 80 >&2 || true
    exit 1
}

wait_healthy() {
    local name="$1" elapsed=0 st=""
    while [[ "${elapsed}" -lt 60 ]]; do
        st="$(docker inspect -f '{{.State.Status}}:{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${name}" 2>/dev/null || echo 'missing')"
        [[ "${st}" != "running:healthy" ]] || return 0
        sleep 1
        elapsed=$((elapsed + 1))
    done
    fail "container ${name} did not become healthy (state=${st})"
}

wait_api() {
    local name="$1" token="${2:-}" elapsed=0
    while [[ "${elapsed}" -lt 40 ]]; do
        if [[ -n "${token}" ]]; then
            if docker exec "${name}" curl -fsS --connect-timeout 2 --max-time 5 -H "Authorization: Bearer ${token}" http://127.0.0.1:8080/api/instances/summary >/dev/null 2>&1; then
                return 0
            fi
        else
            if docker exec "${name}" curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8080/api/instances/summary >/dev/null 2>&1; then
                return 0
            fi
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    fail "Rustatio API did not become ready in ${name}"
}

# Read exact RUST_LOG configured in rustatio/config.yaml so we test the real shipped value.
RUST_LOG_VALUE="$(awk '/^[[:space:]]*RUST_LOG:/ { sub(/^[[:space:]]*RUST_LOG:[[:space:]]*/, ""); print; exit }' rustatio/config.yaml)"
[[ -n "${RUST_LOG_VALUE}" ]] || fail "could not read RUST_LOG from rustatio/config.yaml"

mkdir -p "${TEST_ROOT}/share/torrents" "${TEST_ROOT}/data"
printf '{"watch_folder":"/torrents"}\n' > "${TEST_ROOT}/data/options.json"

# Generate three 100% synthetic .torrent files pointing only at our local mock tracker.
python3 - "${TEST_ROOT}/share/torrents" <<'PY'
import hashlib, os, sys

def bencode(v):
    if isinstance(v, int):
        return f"i{v}e".encode()
    if isinstance(v, bytes):
        return f"{len(v)}:".encode() + v
    if isinstance(v, str):
        b = v.encode()
        return f"{len(b)}:".encode() + b
    if isinstance(v, dict):
        return b"d" + b"".join(bencode(k) + bencode(v[k]) for k in sorted(v)) + b"e"
    raise TypeError(type(v))

out_dir = sys.argv[1]
specs = [
    ("alpha.torrent", "alpha-file.bin", "http://mock-tracker:18081/announce?passkey=SYNTHETIC_PASSKEY_ALPHA_12345"),
    ("beta.torrent", "beta-file.bin", "http://mock-tracker:18081/announce?passkey=SYNTHETIC_PASSKEY_BETA_67890"),
    ("gamma.torrent", "gamma-file.bin", "http://mock-tracker:18081/reject?passkey=SYNTHETIC_PASSKEY_GAMMA_55555"),
]
for fname, payload_name, announce in specs:
    piece = hashlib.sha1(payload_name.encode()).digest()
    torrent = {
        "announce": announce,
        "info": {
            "length": 16384,
            "name": payload_name,
            "piece length": 16384,
            "pieces": piece,
        },
    }
    with open(os.path.join(out_dir, fname), "wb") as f:
        f.write(bencode(torrent))
PY

docker network create "${NET_NAME}" >/dev/null

# Start a minimal local mock tracker returning valid bencoded announce / rejection responses.
cat > "${TEST_ROOT}/mock-tracker.py" <<'PY'
import http.server

OK_BODY = b"d8:completei5e10:incompletei2e8:intervali1800e5:peers0:e"
REJECT_BODY = b"d14:failure reason17:Torrent not founde"

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass
    def do_GET(self):
        body = REJECT_BODY if self.path.startswith("/reject") else OK_BODY
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

http.server.ThreadingHTTPServer(("0.0.0.0", 18081), Handler).serve_forever()
PY

docker run -d --name "${TRACKER_CONT}" --network "${NET_NAME}" --network-alias mock-tracker \
    -v "${TEST_ROOT}/mock-tracker.py:/mock-tracker.py:ro" \
    python:3.12-slim python3 /mock-tracker.py >/dev/null

start_app() {
    local extra_env=("$@")
    docker rm -f "${APP_CONT}" >/dev/null 2>&1 || true
    docker run -d --name "${APP_CONT}" --network "${NET_NAME}" \
        -v "${TEST_ROOT}/share:/ha_share:ro" \
        -v "${TEST_ROOT}/data:/data" \
        -e PORT=8080 \
        -e PUID=0 \
        -e PGID=0 \
        -e "RUST_LOG=${RUST_LOG_VALUE}" \
        -e SUPERVISOR_TOKEN=synthetic-supervisor-secret \
        -e HASSIO_TOKEN=synthetic-hassio-secret \
        -e SUPERVISOR_API_TOKEN=pre-exported-stale-secret \
        "${extra_env[@]}" \
        "${IMAGE}" >/dev/null
}

# --- RUN 1: Default HA Ingress mode (no AUTH_TOKEN) ---
start_app
wait_healthy "${APP_CONT}"
wait_api "${APP_CONT}"

# 1. Read-only /ha_share, /torrents symlink, and no leftover watch-check skip dir.
mount_opts="$(docker exec "${APP_CONT}" awk '$2 == "/ha_share" { print $4 }' /proc/mounts)"
[[ ",${mount_opts}," == *",ro,"* ]] || fail "/ha_share not mounted ro (${mount_opts})"
[[ "$(docker exec "${APP_CONT}" readlink /torrents)" == "/ha_share/torrents" ]] || fail "unexpected /torrents symlink"
docker exec "${APP_CONT}" test ! -e /__ha_readonly_watch_check_skip__ || fail "watch check skip directory was created"

# 2. Zero Supervisor tokens in nginx master and rustatio-server environments.
# Note: nginx worker processes drop privileges (dumpable=0), so /proc/<worker>/environ
# requires CAP_SYS_PTRACE (intentionally dropped in containers); workers inherit only
# the nginx master's environment, which is directly verified here.
env_check="$(docker exec "${APP_CONT}" sh -c '
    n=0; r=0; leaked=""
    for p in /proc/[0-9]*; do
        pid="${p#/proc/}"
        [ "$pid" = "1" ] && continue
        [ -r "$p/comm" ] || continue
        comm="$(cat "$p/comm" 2>/dev/null || true)"
        case "$comm" in
            nginx|rustatio-server)
                raw="$({ tr "\0" "\n" < "$p/environ"; } 2>/dev/null || true)"
                [ -n "$raw" ] || continue
                if [ "$comm" = "nginx" ]; then n=$((n + 1)); fi
                if [ "$comm" = "rustatio-server" ]; then r=$((r + 1)); fi
                hits="$(printf "%s\n" "$raw" | cut -d= -f1 | grep -Ex "(SUPERVISOR_TOKEN|HASSIO_TOKEN|SUPERVISOR_API_TOKEN)" || true)"
                if [ -n "$hits" ]; then leaked="${leaked}${comm}:${hits} "; fi
                ;;
        esac
    done
    printf "n=%d r=%d leaked=%s\n" "$n" "$r" "$leaked"
')"
[[ "${env_check}" == *"leaked="* && "${env_check##*leaked=}" == "" ]] || fail "token leaked in child env: ${env_check}"
[[ "${env_check}" != *"n=0 "* && "${env_check}" != *"r=0 "* ]] || fail "missing readable nginx or rustatio-server environ: ${env_check}"

# 3. Wait for all 3 synthetic torrents to be loaded by watch folder & validate HACS 1.1.2 contract.
loaded=0
for _ in $(seq 1 30); do
    summary_json="$(docker exec "${APP_CONT}" curl -fsS http://127.0.0.1:8080/api/instances/summary)"
    if jq -e '.success == true and (.data | length == 3)' <<<"${summary_json}" >/dev/null 2>&1; then
        loaded=1
        break
    fi
    sleep 1
done
[[ "${loaded}" == 1 ]] || fail "watch folder did not load all 3 synthetic torrents"

jq -e '
    .success == true
    and (.data | type == "array" and length == 3)
    and all(.data[];
        (.id | type == "string" and length > 0)
        and (.state | type == "string")
        and (.source | type == "string")
        and (.totalSize | type == "number")
        and (.uploaded | type == "number")
        and (.downloaded | type == "number")
        and (.currentUploadRate | type == "number")
        and (.currentDownloadRate | type == "number")
    )
' <<<"${summary_json}" >/dev/null || fail "HACS /api/instances/summary contract check failed"

watch_json="$(docker exec "${APP_CONT}" curl -fsS http://127.0.0.1:8080/api/watch/status)"
jq -e '
    .success == true
    and .data.enabled == true
    and .data.watch_dir == "/torrents"
    and .data.auto_start == false
    and .data.file_count == 3
    and .data.loaded_count == 3
' <<<"${watch_json}" >/dev/null || fail "HACS /api/watch/status contract check failed"

# 4. Start alpha (succeeds -> running) and gamma (rejected -> stopped in 2.21.0); leave beta stopped.
alpha_id="$(jq -r '.data[] | select(.name == "alpha-file.bin") | .id' <<<"${summary_json}")"
beta_id="$(jq -r '.data[] | select(.name == "beta-file.bin") | .id' <<<"${summary_json}")"
gamma_id="$(jq -r '.data[] | select(.name == "gamma-file.bin") | .id' <<<"${summary_json}")"
[[ -n "${alpha_id}" && -n "${beta_id}" && -n "${gamma_id}" ]] || fail "could not locate synthetic instance IDs"

docker exec "${APP_CONT}" curl -fsS -H 'Content-Type: application/json' -X POST \
    -d "$(jq -nc --arg a "${alpha_id}" --arg g "${gamma_id}" '{ids:[$a,$g]}')" \
    http://127.0.0.1:8080/api/grid/start >/dev/null

# Wait until alpha is running and gamma is stopped with tracker rejection.
states_ok=0
for _ in $(seq 1 20); do
    s="$(docker exec "${APP_CONT}" curl -fsS http://127.0.0.1:8080/api/instances/summary)"
    if jq -e --arg a "${alpha_id}" --arg b "${beta_id}" --arg g "${gamma_id}" '
        (.data[] | select(.id == $a) | .state == "running")
        and (.data[] | select(.id == $b) | .state == "stopped")
        and (.data[] | select(.id == $g) | .state == "stopped")
    ' <<<"${s}" >/dev/null 2>&1; then
        states_ok=1
        break
    fi
    sleep 1
done
[[ "${states_ok}" == 1 ]] || fail "expected alpha=running, beta=stopped, gamma=stopped (rejected)"

# 5. Verify passkey INFO leak mitigation: synthetic passkeys must NOT appear in container logs,
# while useful server INFO logs and tracker rejection WARN/ERROR diagnostics remain visible.
app_logs="$(docker logs "${APP_CONT}" 2>&1)"
if grep -Fq 'SYNTHETIC_PASSKEY_' <<<"${app_logs}"; then
    fail "synthetic passkey appeared in container logs under configured RUST_LOG"
fi
if grep -Fq 'Announcing to tracker:' <<<"${app_logs}" || grep -Fq 'Scraping tracker:' <<<"${app_logs}"; then
    fail "INFO announce/scrape tracker URL log was not suppressed by RUST_LOG"
fi
if ! grep -Fq 'Stopping faker because tracker issue requires attention' <<<"${app_logs}"; then
    fail "expected WARN diagnostic for tracker-rejected torrent was missing from logs"
fi

# 6. Verify Nginx auto-recovery via nginx -s quit without restarting Rustatio.
rust_pid_1="$(docker exec "${APP_CONT}" sh -c 'for p in /proc/[0-9]*; do if [ "$(cat "$p/comm" 2>/dev/null || true)" = "rustatio-server" ]; then printf "%s\n" "${p#/proc/}"; break; fi; done')"
nginx_pid_1="$(docker exec "${APP_CONT}" cat /run/nginx.pid)"
docker exec "${APP_CONT}" nginx -s quit
recovered=0
for _ in $(seq 1 20); do
    nginx_pid_2="$(docker exec "${APP_CONT}" cat /run/nginx.pid 2>/dev/null || true)"
    if [[ -n "${nginx_pid_2}" && "${nginx_pid_2}" != "${nginx_pid_1}" ]]; then
        recovered=1
        break
    fi
    sleep 1
done
[[ "${recovered}" == 1 ]] || fail "Nginx did not recover after nginx -s quit"
rust_pid_2="$(docker exec "${APP_CONT}" sh -c 'for p in /proc/[0-9]*; do if [ "$(cat "$p/comm" 2>/dev/null || true)" = "rustatio-server" ]; then printf "%s\n" "${p#/proc/}"; break; fi; done')"
[[ -n "${rust_pid_1}" && "${rust_pid_1}" == "${rust_pid_2}" ]] || fail "Rustatio PID changed during Nginx recovery (${rust_pid_1} -> ${rust_pid_2})"

# 7. Clean SIGTERM stop: only alpha (running) is saved in rustatio-resume.json (NOT beta, NOT rejected gamma).
docker stop -t 15 "${APP_CONT}" >/dev/null
data_file_exists /data/rustatio-resume.json || fail "rustatio-resume.json missing after clean stop"
resume_contents="$(read_data_file /data/rustatio-resume.json)"
jq -e --arg a "${alpha_id}" '. == [$a]' <<<"${resume_contents}" >/dev/null ||
    fail "unexpected resume file contents: ${resume_contents}"

# 8. Restart and confirm selective resume: alpha resumes, beta & rejected gamma stay stopped, resume file removed.
start_app
wait_healthy "${APP_CONT}"
wait_api "${APP_CONT}"
resumed_ok=0
for _ in $(seq 1 20); do
    s="$(docker exec "${APP_CONT}" curl -fsS http://127.0.0.1:8080/api/instances/summary)"
    if docker exec "${APP_CONT}" test ! -e /data/rustatio-resume.json && jq -e --arg a "${alpha_id}" --arg b "${beta_id}" --arg g "${gamma_id}" '
        (.data[] | select(.id == $a) | (.state == "running" or .state == "starting"))
        and (.data[] | select(.id == $b) | .state == "stopped")
        and (.data[] | select(.id == $g) | .state == "stopped")
    ' <<<"${s}" >/dev/null 2>&1; then
        resumed_ok=1
        break
    fi
    sleep 1
done
[[ "${resumed_ok}" == 1 ]] || fail "selective resume failed after restart"

# --- RUN 2: AUTH_TOKEN enabled mode ---
docker stop -t 15 "${APP_CONT}" >/dev/null
AUTH_SECRET="synthetic-auth-token-999"
start_app -e "AUTH_TOKEN=${AUTH_SECRET}"
wait_healthy "${APP_CONT}"
wait_api "${APP_CONT}" "${AUTH_SECRET}"

# Unauthenticated API call must be rejected with 401 while wrapper still restored alpha.
http_unauth="$(docker exec "${APP_CONT}" curl -sS -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/api/instances/summary)"
[[ "${http_unauth}" == "401" ]] || fail "expected 401 without bearer when AUTH_TOKEN is set (got ${http_unauth})"

# AUTH_TOKEN must NOT be inherited by nginx master.
nginx_auth_leak="$(docker exec "${APP_CONT}" sh -c '
    for p in /proc/[0-9]*; do
        if [ "$(cat "$p/comm" 2>/dev/null || true)" = "nginx" ]; then
            raw="$({ tr "\0" "\n" < "$p/environ"; } 2>/dev/null || true)"
            if [ -n "$raw" ]; then
                printf "%s\n" "$raw" | cut -d= -f1 | grep -Ex "AUTH_TOKEN" || true
            fi
        fi
    done
')"
[[ -z "${nginx_auth_leak}" ]] || fail "AUTH_TOKEN leaked into nginx environment"

# Wrapper must restore alpha and save it again on clean stop under AUTH_TOKEN.
auth_resumed=0
for _ in $(seq 1 20); do
    s="$(docker exec "${APP_CONT}" curl -fsS -H "Authorization: Bearer ${AUTH_SECRET}" http://127.0.0.1:8080/api/instances/summary)"
    if docker exec "${APP_CONT}" test ! -e /data/rustatio-resume.json && jq -e --arg a "${alpha_id}" '
        .data[] | select(.id == $a) | (.state == "running" or .state == "starting")
    ' <<<"${s}" >/dev/null 2>&1; then
        auth_resumed=1
        break
    fi
    sleep 1
done
[[ "${auth_resumed}" == 1 ]] || fail "selective resume with AUTH_TOKEN failed"

docker stop -t 15 "${APP_CONT}" >/dev/null
resume_auth_contents="$(read_data_file /data/rustatio-resume.json)"
jq -e --arg a "${alpha_id}" '. == [$a]' <<<"${resume_auth_contents}" >/dev/null ||
    fail "shutdown save with AUTH_TOKEN failed"

echo "Real-container smoke tests passed (Rustatio 2.21.0 + wrapper + HACS API + passkey mitigation + AUTH_TOKEN)."
