#!/bin/bash
set -Eeuo pipefail

# Capture Supervisor tokens in an unexported shell variable and remove exported
# token variables before starting any child process (including nginx -t).
SUPERVISOR_API_TOKEN="${SUPERVISOR_TOKEN:-${HASSIO_TOKEN:-}}"
export -n SUPERVISOR_API_TOKEN
unset SUPERVISOR_TOKEN HASSIO_TOKEN

# Ingress, Supervisor discovery, and the health check use this internal port.
export PORT=8080

APP_VERSION="$(cat /ha-app-version 2>/dev/null || printf 'unknown')"
UPSTREAM_IMAGE="$(cat /ha-upstream-image 2>/dev/null || printf 'unknown')"

WATCH_OPTION="/torrents"
if [ -f /data/options.json ]; then
    if ! WATCH_OPTION="$(jq -ers '
        select(length == 1 and (.[0] | type == "object"))
        | .[0].watch_folder
        | if . == null then "/torrents" else . end
        | strings
        | select(test("[[:cntrl:]]") | not)
    ' /data/options.json)"; then
        echo "[HA wrapper] ERROR: invalid options.json or watch_folder (expected a string without control characters)." >&2
        exit 1
    fi
fi

shopt -s extglob
WATCH_RELATIVE="${WATCH_OPTION##+(/)}"
WATCH_RELATIVE="${WATCH_RELATIVE%%+(/)}"

if [[ -z "${WATCH_RELATIVE//[[:space:]]/}" ]]; then
    echo "[HA wrapper] ERROR: watch_folder must name a subdirectory of /share." >&2
    exit 1
fi

case "/${WATCH_RELATIVE}/" in
    *"/../"*|*"/./"*)
        echo "[HA wrapper] ERROR: watch_folder may not contain '.' or '..' path segments." >&2
        exit 1
        ;;
esac

if ! IFS= read -r -d '' WATCH_SOURCE < <(realpath -mz -- "/ha_share/${WATCH_RELATIVE}") ||
    [[ "${WATCH_SOURCE}" != /ha_share/* || "${WATCH_SOURCE}" == *[[:cntrl:]]* ]]; then
    echo "[HA wrapper] ERROR: watch_folder must resolve to a subdirectory of /share without control characters." >&2
    exit 1
fi

rm -rf /torrents
ln -s "${WATCH_SOURCE}" /torrents

echo ""
echo "============================================================"
echo " Rustatio Home Assistant App"
echo " App version    : ${APP_VERSION}"
echo " Upstream image : ${UPSTREAM_IMAGE}"
echo " Rustatio port  : ${PORT}"
echo " Ingress proxy  : http://127.0.0.1:8099"
echo " Watch option   : ${WATCH_OPTION}"
echo " Watch source   : ${WATCH_SOURCE} (read-only)"
echo " Rustatio path  : /torrents"
echo " Started at     : $(date -Iseconds)"
echo "============================================================"

if [ ! -d "${WATCH_SOURCE}" ]; then
    echo "[HA wrapper] WARNING: selected watch folder does not currently exist: ${WATCH_SOURCE}"
fi

supervisor_curl() {
    curl -fsS --connect-timeout 3 --max-time 10 --header @- "$@"
}

register_discovery() {
    local supervisor_token="${SUPERVISOR_API_TOKEN:-${SUPERVISOR_TOKEN:-${HASSIO_TOKEN:-}}}"
    unset SUPERVISOR_API_TOKEN SUPERVISOR_TOKEN HASSIO_TOKEN
    if [ -z "${supervisor_token}" ]; then
        echo "[HA wrapper] WARNING: SUPERVISOR_TOKEN is unavailable; skipping Home Assistant discovery."
        return 0
    fi

    local auth_header="Authorization: Bearer ${supervisor_token}"
    local addon_info addon_slug addon_host discoveries existing_uuid payload response discovery_uuid

    if ! addon_info="$(supervisor_curl http://supervisor/addons/self/info <<<"${auth_header}")"; then
        echo "[HA wrapper] WARNING: could not read app identity; skipping Home Assistant discovery."
        return 0
    fi

    [ "${SHUTDOWN_REQUESTED}" -eq 0 ] || return 0
    if ! addon_slug="$(jq -er '(.data.slug // .slug) | strings | select(length > 0)' <<<"${addon_info}")"; then
        echo "[HA wrapper] WARNING: Supervisor did not return the app slug; skipping discovery."
        return 0
    fi

    if discoveries="$(supervisor_curl http://supervisor/discovery 2>/dev/null <<<"${auth_header}")" &&
        existing_uuid="$(
            jq -r --arg addon "${addon_slug}" '
                first((.data.discovery // .discovery // [])[]?
                    | select((.app // .addon) == $addon and .service == "rustatio")
                    | .uuid | strings | select(length > 0)) // empty
            ' <<<"${discoveries}"
        )" && [ -n "${existing_uuid}" ]; then
        echo "[HA wrapper] Home Assistant discovery already registered (${existing_uuid})."
        return 0
    fi

    [ "${SHUTDOWN_REQUESTED}" -eq 0 ] || return 0
    addon_host="$(jq -r '(.data.hostname // .hostname) | strings | select(length > 0)' <<<"${addon_info}" 2>/dev/null || true)"
    if [ -z "${addon_host}" ]; then
        addon_host="$(hostname)"
    fi
    payload="$(
        jq -nc \
            --arg host "${addon_host}" \
            '{service:"rustatio",config:{host:$host,port:8080}}'
    )"

    if ! response="$(
        supervisor_curl \
            -H "Content-Type: application/json" \
            -X POST \
            -d "${payload}" \
            http://supervisor/discovery <<<"${auth_header}"
    )"; then
        echo "[HA wrapper] WARNING: failed to register Home Assistant discovery."
        return 0
    fi

    if ! discovery_uuid="$(jq -r '.data.uuid // .uuid // empty' <<<"${response}")"; then
        echo "[HA wrapper] WARNING: invalid Supervisor discovery response."
        return 0
    fi
    if [ -n "${discovery_uuid}" ]; then
        echo "[HA wrapper] Registered Home Assistant discovery (${discovery_uuid})."
    else
        echo "[HA wrapper] Registered Home Assistant discovery."
    fi
}

RUSTATIO_API="http://127.0.0.1:8080"
RESUME_FILE="/data/rustatio-resume.json"
RUSTATIO_PID=""
NGINX_PID=""
NGINX_STARTED_AT=0
NGINX_BACKOFF=0
NGINX_NEXT_RETRY=0
RUSTATIO_READY=0
SHUTDOWN_REQUESTED=0
WAIT_INTERRUPTED=0

RUSTATIO_CURL_TIMEOUT=(--connect-timeout 2 --max-time 5)

rustatio_curl() {
    if [ -n "${AUTH_TOKEN:-}" ]; then
        curl -fsS "${RUSTATIO_CURL_TIMEOUT[@]}" --header @- "$@" <<<"Authorization: Bearer ${AUTH_TOKEN}"
    else
        curl -fsS "${RUSTATIO_CURL_TIMEOUT[@]}" "$@"
    fi
}

interruptible_sleep() {
    local sleep_pid
    sleep "$1" &
    sleep_pid=$!
    wait "${sleep_pid}" 2>/dev/null || true
    if [ "${SHUTDOWN_REQUESTED}" -ne 0 ]; then
        kill "${sleep_pid}" 2>/dev/null || true
        wait "${sleep_pid}" 2>/dev/null || true
    fi
}

start_nginx() {
    env -u AUTH_TOKEN nginx -g 'daemon off;' &
    NGINX_PID=$!
    NGINX_STARTED_AT="${SECONDS}"
}

# Registered as the EXIT trap after Nginx starts.
# shellcheck disable=SC2329
stop_nginx() {
    [ -n "${NGINX_PID}" ] || return 0
    kill -0 "${NGINX_PID}" 2>/dev/null || return 0
    kill -QUIT "${NGINX_PID}" 2>/dev/null || true
    local waited=0
    while [ "${waited}" -lt 30 ] && kill -0 "${NGINX_PID}" 2>/dev/null; do
        sleep 0.1
        waited=$((waited + 1))
    done
    if kill -0 "${NGINX_PID}" 2>/dev/null; then
        kill -TERM "${NGINX_PID}" 2>/dev/null || true
    fi
    wait "${NGINX_PID}" 2>/dev/null || true
    NGINX_PID=""
}

recover_nginx() {
    [ "${SHUTDOWN_REQUESTED}" -eq 0 ] || return 0

    if [ -n "${NGINX_PID}" ] && kill -0 "${NGINX_PID}" 2>/dev/null; then
        if [ "${NGINX_BACKOFF}" -gt 0 ] && [ $((SECONDS - NGINX_STARTED_AT)) -ge 30 ]; then
            NGINX_BACKOFF=0
        fi
        return 0
    fi

    if [ -n "${NGINX_PID}" ]; then
        local status=0 uptime=0 delay=0
        wait "${NGINX_PID}" || status=$?
        NGINX_PID=""
        uptime=$((SECONDS - NGINX_STARTED_AT))
        [ "${SHUTDOWN_REQUESTED}" -eq 0 ] || return 0
        if [ "${uptime}" -ge 30 ]; then
            NGINX_BACKOFF=0
        fi
        if [ "${NGINX_BACKOFF}" -eq 0 ]; then
            NGINX_BACKOFF=2
            NGINX_NEXT_RETRY="${SECONDS}"
            echo "[HA wrapper] WARNING: Nginx exited with status ${status}; restarting Ingress proxy."
        else
            delay="${NGINX_BACKOFF}"
            NGINX_NEXT_RETRY=$((SECONDS + delay))
            NGINX_BACKOFF=$((NGINX_BACKOFF * 2))
            if [ "${NGINX_BACKOFF}" -gt 30 ]; then
                NGINX_BACKOFF=30
            fi
            echo "[HA wrapper] WARNING: Nginx exited with status ${status}; retrying Ingress proxy in ${delay}s."
        fi
    fi

    if [ "${SHUTDOWN_REQUESTED}" -eq 0 ] && [ "${SECONDS}" -ge "${NGINX_NEXT_RETRY}" ]; then
        start_nginx
    fi
}

wait_for_rustatio() {
    local attempts=0 delay=1

    while [ "${SHUTDOWN_REQUESTED}" -eq 0 ] && kill -0 "${RUSTATIO_PID}" 2>/dev/null; do
        recover_nginx
        if rustatio_curl "${RUSTATIO_API}/api/instances/summary" >/dev/null 2>&1; then
            return 0
        fi
        attempts=$((attempts + 1))
        if [ "${attempts}" -eq 60 ]; then
            delay=5
            echo "[HA wrapper] WARNING: Rustatio API is still unavailable; retrying every ${delay}s."
        fi
        [ "${SHUTDOWN_REQUESTED}" -eq 0 ] || break
        interruptible_sleep "${delay}"
    done

    return 1
}

check_resume_file() {
    local file="$1"
    local status=0

    if [ ! -f "${file}" ] || [ ! -r "${file}" ] || ! cat "${file}" >/dev/null 2>&1; then
        return 2
    fi

    jq -se 'length == 1 and (.[0] | type == "array" and all(.[]; type == "string" and length > 0))' "${file}" >/dev/null 2>&1 || status=$?
    case "${status}" in
        0) return 0 ;;
        2) return 2 ;;
        *) return 1 ;;
    esac
}

quarantine_invalid_resume_file() {
    local file="$1"
    local base="${RESUME_FILE}.invalid"
    local candidate="${base}"
    local stamp="" suffix=0

    while [ "${suffix}" -lt 100 ]; do
        if [ ! -e "${candidate}" ] && [ ! -L "${candidate}" ]; then
            if ln "${file}" "${candidate}" 2>/dev/null; then
                if rm -f "${file}" 2>/dev/null; then
                    echo "[HA wrapper] WARNING: invalid resume file moved to ${candidate}." >&2
                    return 0
                fi
                rm -f "${candidate}" 2>/dev/null || true
                break
            fi
            if [ ! -e "${candidate}" ] && [ ! -L "${candidate}" ]; then
                if mv "${file}" "${candidate}" 2>/dev/null; then
                    echo "[HA wrapper] WARNING: invalid resume file moved to ${candidate}." >&2
                    return 0
                fi
                break
            fi
        fi
        if [ -z "${stamp}" ]; then
            stamp="$(date -u +%Y%m%dT%H%M%SZ)"
        fi
        suffix=$((suffix + 1))
        candidate="${base}.${stamp}.${suffix}"
    done

    echo "[HA wrapper] WARNING: invalid resume file could not be quarantined; leaving it untouched." >&2
    return 1
}

# Called by shutdown_handler when Bash dispatches TERM or INT.
# shellcheck disable=SC2329
save_running_instances() {
    local response tmp_file pending_file="${1:-/dev/null}"
    local active_ids

    tmp_file="${RESUME_FILE}.tmp"

    if ! response="$(rustatio_curl "${RUSTATIO_API}/api/instances/summary" 2>/dev/null)"; then
        echo "[HA wrapper] WARNING: could not query Rustatio before shutdown; resume state was not updated."
        return 0
    fi

    if ! active_ids="$(jq -se '
        select(length == 1) | .[0]
        | select(.success == true and (.data | type == "array"))
        | [.data[] | select(type == "object" and (.state == "running" or .state == "starting")) | .id]
        | select(all(.[]; type == "string" and length > 0))
    ' <<<"${response}" 2>/dev/null)"; then
        echo "[HA wrapper] WARNING: could not build resume state; previous file was kept." >&2
        return 0
    fi

    if [ "${pending_file}" != "/dev/null" ] && [ -f "${pending_file}" ]; then
        local pending_status=0
        check_resume_file "${pending_file}" || pending_status=$?
        if [ "${pending_status}" -eq 2 ]; then
            echo "[HA wrapper] WARNING: could not read pending resume file; leaving it untouched." >&2
            return 0
        elif [ "${pending_status}" -ne 0 ]; then
            if ! quarantine_invalid_resume_file "${pending_file}"; then
                echo "[HA wrapper] WARNING: aborting resume file replacement because quarantine failed." >&2
                return 0
            fi
            pending_file="/dev/null"
        fi
    fi

    if ! jq -se --slurpfile pending "${pending_file}" '
        select(length == 1) | .[0]
        | select(type == "array" and all(.[]; type == "string" and length > 0))
        | if ($pending | length) == 0 then .
          elif ($pending | length) == 1 and ($pending[0] | type == "array" and all(.[]; type == "string" and length > 0))
          then (. + $pending[0]) | unique
          else error("invalid pending resume file") end
    ' <<<"${active_ids}" >"${tmp_file}"; then
        echo "[HA wrapper] WARNING: could not build resume state; previous file was kept." >&2
        rm -f "${tmp_file}"
        return 0
    fi

    chmod 600 "${tmp_file}" 2>/dev/null || true
    if ! mv "${tmp_file}" "${RESUME_FILE}"; then
        echo "[HA wrapper] WARNING: could not update the resume file." >&2
        rm -f "${tmp_file}"
        return 0
    fi
    echo "[HA wrapper] Saved $(jq 'length' "${RESUME_FILE}") instance(s) for restart."
}

restore_running_instances() {
    local payload count response status=0

    [ -f "${RESUME_FILE}" ] || return 0

    check_resume_file "${RESUME_FILE}" || status=$?
    if [ "${status}" -eq 2 ]; then
        echo "[HA wrapper] WARNING: could not read resume file; leaving it untouched." >&2
        return 0
    elif [ "${status}" -ne 0 ]; then
        quarantine_invalid_resume_file "${RESUME_FILE}" || true
        return 0
    fi

    count="$(jq 'length' "${RESUME_FILE}")"

    if [ "${count}" -eq 0 ]; then
        rm -f "${RESUME_FILE}"
        return 0
    fi

    payload="$(jq -c '{ids: .}' "${RESUME_FILE}")"

    if response="$(rustatio_curl \
        -H "Content-Type: application/json" \
        -X POST \
        -d "${payload}" \
        "${RUSTATIO_API}/api/grid/start")" &&
        jq -se 'length == 1 and (.[0].success == true)' <<<"${response}" >/dev/null 2>&1; then
        echo "[HA wrapper] Restart requested for ${count} previously active instance(s)."
        if [ "${SHUTDOWN_REQUESTED:-0}" -eq 0 ]; then
            rm -f "${RESUME_FILE}"
        fi
    else
        echo "[HA wrapper] WARNING: failed to restore active instances; keeping resume file."
    fi
}

# Registered as the TERM and INT trap below.
# shellcheck disable=SC2329
shutdown_handler() {
    WAIT_INTERRUPTED=1
    [ "${SHUTDOWN_REQUESTED}" -eq 0 ] || return 0
    SHUTDOWN_REQUESTED=1
    echo "[HA wrapper] Shutdown requested."

    if [ -n "${RUSTATIO_PID}" ] && kill -0 "${RUSTATIO_PID}" 2>/dev/null; then
        # Preserve the pending resume file if startup was interrupted.
        if [ "${RUSTATIO_READY}" -eq 1 ]; then
            # A file left after restore contains IDs still awaiting acknowledgement.
            if [ -f "${RESUME_FILE}" ]; then
                save_running_instances "${RESUME_FILE}" || true
            else
                save_running_instances || true
            fi
        fi
        echo "[HA wrapper] Forwarding SIGTERM to Rustatio (PID ${RUSTATIO_PID})."
        kill -TERM "${RUSTATIO_PID}" 2>/dev/null || true
    fi
}

trap shutdown_handler TERM INT

echo "[HA wrapper] Checking Nginx Ingress configuration..."
nginx -t
[ "${SHUTDOWN_REQUESTED}" -eq 0 ] || exit 0

register_discovery
[ "${SHUTDOWN_REQUESTED}" -eq 0 ] || exit 0

echo "[HA wrapper] Starting Nginx Ingress proxy..."
start_nginx
trap stop_nginx EXIT
[ "${SHUTDOWN_REQUESTED}" -eq 0 ] || exit 0

echo "[HA wrapper] Starting upstream Rustatio..."

# The upstream entrypoint checks whether WATCH_DIR is writable. The Home
# Assistant share is intentionally read-only, so give only that permission
# check a non-existent path. The actual server still receives /torrents.
REAL_WATCH_DIR="/torrents"
export WATCH_DIR="/__ha_readonly_watch_check_skip__"

/app/entrypoint.sh env WATCH_DIR="${REAL_WATCH_DIR}" "$@" &
RUSTATIO_PID=$!

if [ "${SHUTDOWN_REQUESTED}" -ne 0 ]; then
    kill -TERM "${RUSTATIO_PID}" 2>/dev/null || true
elif wait_for_rustatio && [ "${SHUTDOWN_REQUESTED}" -eq 0 ]; then
    restore_running_instances
    RUSTATIO_READY=1
fi

# Keep Rustatio running while restarting a failed proxy. Repeated launch
# failures back off progressively without restarting Rustatio.
while [ "${SHUTDOWN_REQUESTED}" -eq 0 ] && kill -0 "${RUSTATIO_PID}" 2>/dev/null; do
    recover_nginx
    interruptible_sleep 2
done

set +e
# Retry a wait interrupted by a trapped signal to collect the child's status.
while :; do
    WAIT_INTERRUPTED=0
    wait "${RUSTATIO_PID}"
    RUSTATIO_EXIT=$?
    [ "${WAIT_INTERRUPTED}" -eq 0 ] && break
done
set -e

echo "[HA wrapper] Rustatio exited with status ${RUSTATIO_EXIT}."
exit "${RUSTATIO_EXIT}"
