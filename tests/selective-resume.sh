#!/usr/bin/env bash
set -Eeuo pipefail

# Load the lifecycle functions without starting services or accessing /data.
# shellcheck source=rustatio/ha-entrypoint.sh
source <(sed -n '/^RUSTATIO_API=/,/^trap shutdown_handler/{ /^trap shutdown_handler/!p; }' rustatio/ha-entrypoint.sh)

scratch="$(mktemp -d)"
trap 'rm -rf -- "${scratch}"' EXIT
RESUME_FILE="${scratch}/resume.json"
RUSTATIO_PID=123
attempts_file="${scratch}/requests"
post_file="${scratch}/post.json"
printf '0\n' > "${attempts_file}"
ready_after=60
ack=false
summary='{"success":true,"data":[]}'
alive=1

kill() {
    case "$1" in
        -0) [[ "${alive}" == 1 ]] ;;
        -TERM) alive=0 ;;
        *) return 1 ;;
    esac
}

sleep() { echo "$1" >> "${scratch}/delays"; }

curl() {
    local count prev='' arg
    case "${!#}" in
        */api/instances/summary)
            read -r count < "${attempts_file}"
            count=$((count + 1))
            echo "${count}" > "${attempts_file}"
            (( count > ready_after )) || return 22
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
RUSTATIO_READY=1
jq -e '.ids == ["pending","overlap"]' "${post_file}" >/dev/null
summary='{"success":true,"data":[{"id":"overlap","state":"running"},{"id":"new","state":"starting"},{"id":"idle","state":"stopped"}]}'
shutdown_handler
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

# Neither shutdown nor an exited server should trigger further probes.
previous_count="$(cat "${attempts_file}")"
alive=1
if wait_for_rustatio; then exit 1; fi
SHUTDOWN_REQUESTED=0
alive=0
if wait_for_rustatio; then exit 1; fi
[[ "$(cat "${attempts_file}")" == "${previous_count}" ]]
echo "Selective resume tests passed."
