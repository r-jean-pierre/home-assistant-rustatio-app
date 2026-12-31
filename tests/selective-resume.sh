#!/usr/bin/env bash
set -Eeuo pipefail

# Load the lifecycle functions without starting services or accessing /data.
# shellcheck source=/dev/null
source <(sed -n '/^RUSTATIO_API=/,/^trap shutdown_handler/{ /^trap shutdown_handler/!p; }' rustatio/ha-entrypoint.sh)

scratch="$(mktemp -d)"
trap 'rm -rf -- "${scratch}"' EXIT
RESUME_FILE="${scratch}/resume.json"
RUSTATIO_PID=123
NGINX_PID=456
nginx_alive=1
nginx_restarts=0
nginx_quit_sent=0
attempts_file="${scratch}/requests"
post_file="${scratch}/post.json"
printf '0\n' > "${attempts_file}"
ready_after=60
ack=false
summary='{"success":true,"data":[]}'
summary_fail=0
alive=1
block_quarantine=0
block_read=0

# shellcheck disable=SC2329,SC2317
ln() {
    [[ "${block_quarantine}" == 0 ]] || return 1
    command ln "$@"
}

# shellcheck disable=SC2329,SC2317
mv() {
    [[ "${block_quarantine}" == 0 || "$1" != "${RESUME_FILE}" ]] || return 1
    command mv "$@"
}

# shellcheck disable=SC2329,SC2317
cat() {
    [[ "${block_read}" == 0 || "${1:-}" != "${RESUME_FILE}" ]] || return 1
    command cat "$@"
}

# The extracted wrapper calls these mocks indirectly.
# shellcheck disable=SC2329,SC2317
kill() {
    case "$1" in
        -0)
            if [[ "$2" == "${NGINX_PID}" ]]; then
                [[ "${nginx_alive}" == 1 ]]
            else
                [[ "$2" == "${RUSTATIO_PID}" && "${alive}" == 1 ]]
            fi
            ;;
        -QUIT) nginx_quit_sent=$((nginx_quit_sent + 1)); nginx_alive=0 ;;
        -TERM) alive=0 ;;
        *) return 1 ;;
    esac
}

# shellcheck disable=SC2329,SC2317
wait() {
    if [[ -n "${NGINX_PID}" && "${1:-}" == "${NGINX_PID}" ]]; then
        return 17
    fi
    builtin wait "$@"
}

# shellcheck disable=SC2329,SC2317
start_nginx() {
    nginx_alive=1
    nginx_restarts=$((nginx_restarts + 1))
    NGINX_PID=789
    NGINX_STARTED_AT="${SECONDS}"
}

# shellcheck disable=SC2329,SC2317
sleep() { echo "$1" >> "${scratch}/delays"; }

# shellcheck disable=SC2329,SC2317
curl() {
    local count prev='' arg header=''
    if [[ -n "${AUTH_TOKEN:-}" ]]; then
        for arg in "$@"; do
            [[ "$arg" != *"${AUTH_TOKEN}"* ]] || { touch "${scratch}/auth-leak"; return 1; }
        done
        IFS= read -r header || true
        [[ "${header}" == "Authorization: Bearer ${AUTH_TOKEN}" ]] || { touch "${scratch}/auth-missing"; return 1; }
    fi
    case "${!#}" in
        */api/instances/summary)
            read -r count < "${attempts_file}"
            count=$((count + 1))
            echo "${count}" > "${attempts_file}"
            (( count > ready_after )) || return 22
            [[ "${summary_fail}" == 0 ]] || return 22
            printf '%s\n' "${summary}"
            ;;
        */api/grid/start)
            for arg in "$@"; do
                if [[ "${prev}" == -d ]]; then printf '%s\n' "${arg}" > "${post_file}"; fi
                prev="${arg}"
            done
            printf '{"success":%s}\n' "${ack}"
            ;;
        *) return 1 ;;
    esac
}

echo '["pending","overlap"]' > "${RESUME_FILE}"
wait_for_rustatio
[[ "$(cat "${attempts_file}")" == 61 ]]
[[ "$(tail -1 "${scratch}/delays")" == 5 ]]
restore_running_instances
# Consumed by shutdown_handler in the extracted wrapper.
# shellcheck disable=SC2034
RUSTATIO_READY=1
jq -e '.ids == ["pending","overlap"]' "${post_file}" >/dev/null
summary='{"success":true,"data":[{"id":"overlap","state":"running"},{"id":"new","state":"starting"},{"id":"idle","state":"stopped"}]}'
nginx_alive=0
recover_nginx
recover_nginx
[[ "${nginx_restarts}" == 1 && "${alive}" == 1 && "${SHUTDOWN_REQUESTED}" == 0 ]]
jq -e '. == ["pending","overlap"]' "${RESUME_FILE}" >/dev/null
shutdown_handler
nginx_alive=0
recover_nginx
[[ "${nginx_restarts}" == 1 ]]
jq -e 'sort == ["new","overlap","pending"]' "${RESUME_FILE}" >/dev/null

# On the following boot, acknowledge the combined list. A fresh shutdown
# snapshot must then reflect a user who stopped all instances.
SHUTDOWN_REQUESTED=0
alive=1
ack=true
restore_running_instances
jq -e '.ids | sort == ["new","overlap","pending"]' "${post_file}" >/dev/null
[[ ! -e "${RESUME_FILE}" ]]
summary='{"success":true,"data":[]}'
shutdown_handler
jq -e '. == []' "${RESUME_FILE}" >/dev/null

# Corrupted resume file at startup is quarantined and does not block future saves.
rm -f "${post_file}" "${RESUME_FILE}.invalid"*
printf '{corrupt\n' > "${RESUME_FILE}"
SHUTDOWN_REQUESTED=0
alive=1
restore_running_instances 2>/dev/null
[[ ! -e "${RESUME_FILE}" && ! -e "${post_file}" ]]
[[ "$(cat "${RESUME_FILE}.invalid")" == '{corrupt' ]]
summary='{"success":true,"data":[{"id":"recovered","state":"running"}]}'
shutdown_handler
jq -e '. == ["recovered"]' "${RESUME_FILE}" >/dev/null

# Existing quarantine file must never be overwritten; a unique name is created on collision.
rm -f "${post_file}"
printf '[123]\n' > "${RESUME_FILE}"
SHUTDOWN_REQUESTED=0
alive=1
restore_running_instances 2>/dev/null
[[ ! -e "${RESUME_FILE}" && ! -e "${post_file}" ]]
[[ "$(cat "${RESUME_FILE}.invalid")" == '{corrupt' ]]
shopt -s nullglob
collision_files=("${RESUME_FILE}.invalid."*)
shopt -u nullglob
[[ "${#collision_files[@]}" == 1 ]]
[[ "$(cat "${collision_files[0]}")" == '[123]' ]]

# Empty string ID in resume file is treated as schema-invalid and quarantined with a new unique name.
rm -f "${post_file}"
printf '[""]\n' > "${RESUME_FILE}"
SHUTDOWN_REQUESTED=0
alive=1
restore_running_instances 2>/dev/null
[[ ! -e "${RESUME_FILE}" && ! -e "${post_file}" ]]
[[ "$(cat "${RESUME_FILE}.invalid")" == '{corrupt' ]]
shopt -s nullglob
collision_files=("${RESUME_FILE}.invalid."*)
shopt -u nullglob
[[ "${#collision_files[@]}" == 2 ]]

# Corrupted resume file present at shutdown is quarantined without clobbering existing quarantines.
printf 'not-json\n' > "${RESUME_FILE}"
SHUTDOWN_REQUESTED=0
alive=1
summary='{"success":true,"data":[{"id":"live-after-corrupt","state":"running"}]}'
shutdown_handler 2>/dev/null
[[ "$(cat "${RESUME_FILE}.invalid")" == '{corrupt' ]]
shopt -s nullglob
collision_files=("${RESUME_FILE}.invalid."*)
shopt -u nullglob
[[ "${#collision_files[@]}" == 3 ]]
jq -e '. == ["live-after-corrupt"]' "${RESUME_FILE}" >/dev/null

# If quarantine fails during shutdown, abort replacing the resume file and preserve it untouched.
rm -f "${RESUME_FILE}.invalid"*
printf '{cannot-quarantine\n' > "${RESUME_FILE}"
SHUTDOWN_REQUESTED=0
alive=1
block_quarantine=1
summary='{"success":true,"data":[{"id":"should-not-overwrite","state":"running"}]}'
shutdown_handler 2>/dev/null
block_quarantine=0
[[ "$(cat "${RESUME_FILE}")" == '{cannot-quarantine' ]]
[[ ! -e "${RESUME_FILE}.invalid" && ! -e "${RESUME_FILE}.tmp" ]]

# Read/access errors must not be treated as corruption or trigger quarantine/replacement.
rm -f "${post_file}" "${RESUME_FILE}.invalid"*
printf '["unreadable-valid"]\n' > "${RESUME_FILE}"
SHUTDOWN_REQUESTED=0
alive=1
block_read=1
restore_running_instances 2>/dev/null
[[ ! -e "${post_file}" && ! -e "${RESUME_FILE}.invalid" ]]
summary='{"success":true,"data":[{"id":"should-not-overwrite","state":"running"}]}'
shutdown_handler 2>/dev/null
block_read=0
[[ "$(cat "${RESUME_FILE}")" == '["unreadable-valid"]' ]]
[[ ! -e "${RESUME_FILE}.invalid" && ! -e "${RESUME_FILE}.tmp" ]]

# Real filesystem permission denial (when running non-root) also leaves the file untouched.
if [[ "$(id -u)" -ne 0 ]]; then
    chmod 000 "${RESUME_FILE}"
    SHUTDOWN_REQUESTED=0
    alive=1
    restore_running_instances 2>/dev/null
    summary='{"success":true,"data":[{"id":"should-not-overwrite","state":"running"}]}'
    shutdown_handler 2>/dev/null
    chmod 600 "${RESUME_FILE}"
    [[ "$(cat "${RESUME_FILE}")" == '["unreadable-valid"]' ]]
    [[ ! -e "${RESUME_FILE}.invalid" && ! -e "${RESUME_FILE}.tmp" ]]
fi

# A valid resume file is preserved if Rustatio cannot be queried, returns invalid JSON,
# or returns running/starting entries with invalid instance IDs.
printf '["keep-me"]\n' > "${RESUME_FILE}"
SHUTDOWN_REQUESTED=0
alive=1
summary_fail=1
shutdown_handler
jq -e '. == ["keep-me"]' "${RESUME_FILE}" >/dev/null
for bad_summary in \
    '{' \
    '{"success":true,"data":[{"id":"","state":"running"}]}' \
    '{"success":true,"data":[{"id":42,"state":"starting"}]}' \
    '{"success":true,"data":[{"state":"running"}]}'
do
    SHUTDOWN_REQUESTED=0
    alive=1
    summary_fail=0
    summary="${bad_summary}"
    shutdown_handler 2>/dev/null
    jq -e '. == ["keep-me"]' "${RESUME_FILE}" >/dev/null
    [[ ! -e "${RESUME_FILE}.tmp" ]]
done

# Neither shutdown nor an exited server should trigger further probes.
previous_count="$(cat "${attempts_file}")"
alive=1
if wait_for_rustatio; then exit 1; fi
SHUTDOWN_REQUESTED=0
alive=0
if wait_for_rustatio; then exit 1; fi
[[ "$(cat "${attempts_file}")" == "${previous_count}" ]]

# Progressive Nginx recovery backoff prevents tight crash loops and resets after 30s uptime.
SHUTDOWN_REQUESTED=0
NGINX_PID=456
NGINX_STARTED_AT="${SECONDS}"
NGINX_BACKOFF=0
NGINX_NEXT_RETRY=0
nginx_restarts=0
nginx_alive=0
recover_nginx
[[ "${nginx_restarts}" == 1 && "${NGINX_BACKOFF}" == 2 ]]
nginx_alive=0
recover_nginx
[[ "${nginx_restarts}" == 1 && -z "${NGINX_PID}" && "${NGINX_BACKOFF}" == 4 ]]
SECONDS=$((NGINX_NEXT_RETRY))
recover_nginx
[[ "${nginx_restarts}" == 2 && "${nginx_alive}" == 1 ]]
SECONDS=$((NGINX_STARTED_AT + 31))
recover_nginx
[[ "${NGINX_BACKOFF}" == 0 ]]

# Graceful Nginx stop sends SIGQUIT and clears NGINX_PID.
nginx_quit_sent=0
stop_nginx
[[ "${nginx_quit_sent}" == 1 && -z "${NGINX_PID}" ]]

# Wrapper internal API calls pass AUTH_TOKEN via stdin header without leaking it in argv.
AUTH_TOKEN="synthetic-auth-bearer"
SHUTDOWN_REQUESTED=0
alive=1
ack=true
summary_fail=0
summary='{"success":true,"data":[{"id":"auth-inst","state":"running"}]}'
rm -f "${RESUME_FILE}" "${post_file}" "${scratch}/auth-leak" "${scratch}/auth-missing"
wait_for_rustatio
shutdown_handler
jq -e '. == ["auth-inst"]' "${RESUME_FILE}" >/dev/null
SHUTDOWN_REQUESTED=0
alive=1
restore_running_instances
jq -e '.ids == ["auth-inst"]' "${post_file}" >/dev/null
[[ ! -e "${RESUME_FILE}" && ! -e "${scratch}/auth-leak" && ! -e "${scratch}/auth-missing" ]]
unset AUTH_TOKEN

echo "Selective resume tests passed."
