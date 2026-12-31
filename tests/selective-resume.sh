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
attempts_file="${scratch}/requests"
post_file="${scratch}/post.json"
printf '0\n' > "${attempts_file}"
ready_after=60
ack=false
summary='{"success":true,"data":[]}'
summary_fail=0
alive=1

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
        -TERM) alive=0 ;;
        *) return 1 ;;
    esac
}

# shellcheck disable=SC2329,SC2317
wait() { [[ "$1" == "${NGINX_PID}" ]] && return 17; return 1; }

# shellcheck disable=SC2329,SC2317
start_nginx() {
    nginx_alive=1
    nginx_restarts=$((nginx_restarts + 1))
    NGINX_PID=789
}

# shellcheck disable=SC2329,SC2317
sleep() { echo "$1" >> "${scratch}/delays"; }

# shellcheck disable=SC2329,SC2317
curl() {
    local count prev='' arg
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
rm -f "${post_file}" "${RESUME_FILE}.invalid"
printf '{corrupt\n' > "${RESUME_FILE}"
SHUTDOWN_REQUESTED=0
alive=1
restore_running_instances 2>/dev/null
[[ ! -e "${RESUME_FILE}" && ! -e "${post_file}" ]]
[[ "$(cat "${RESUME_FILE}.invalid")" == '{corrupt' ]]
summary='{"success":true,"data":[{"id":"recovered","state":"running"}]}'
shutdown_handler
jq -e '. == ["recovered"]' "${RESUME_FILE}" >/dev/null

# Schema-invalid resume file (non-string elements) is also quarantined at startup.
rm -f "${post_file}" "${RESUME_FILE}.invalid"
printf '[123]\n' > "${RESUME_FILE}"
SHUTDOWN_REQUESTED=0
alive=1
restore_running_instances 2>/dev/null
[[ ! -e "${RESUME_FILE}" && ! -e "${post_file}" ]]
[[ "$(cat "${RESUME_FILE}.invalid")" == '[123]' ]]

# Corrupted resume file present at shutdown is quarantined so fresh state is still saved.
rm -f "${RESUME_FILE}.invalid"
printf 'not-json\n' > "${RESUME_FILE}"
SHUTDOWN_REQUESTED=0
alive=1
summary='{"success":true,"data":[{"id":"live-after-corrupt","state":"running"}]}'
shutdown_handler 2>/dev/null
[[ "$(cat "${RESUME_FILE}.invalid")" == 'not-json' ]]
jq -e '. == ["live-after-corrupt"]' "${RESUME_FILE}" >/dev/null

# A valid resume file is preserved if Rustatio cannot be queried or returns invalid JSON.
printf '["keep-me"]\n' > "${RESUME_FILE}"
SHUTDOWN_REQUESTED=0
alive=1
summary_fail=1
shutdown_handler
jq -e '. == ["keep-me"]' "${RESUME_FILE}" >/dev/null
SHUTDOWN_REQUESTED=0
alive=1
summary_fail=0
summary='{'
shutdown_handler
jq -e '. == ["keep-me"]' "${RESUME_FILE}" >/dev/null

# Neither shutdown nor an exited server should trigger further probes.
previous_count="$(cat "${attempts_file}")"
alive=1
if wait_for_rustatio; then exit 1; fi
SHUTDOWN_REQUESTED=0
alive=0
if wait_for_rustatio; then exit 1; fi
[[ "$(cat "${attempts_file}")" == "${previous_count}" ]]
echo "Selective resume tests passed."
