#!/usr/bin/env bash
set -Eeuo pipefail

wrapper=rustatio/ha-entrypoint.sh
TEST_ROOT="$(mktemp -d)"
export TEST_ROOT
trap 'rm -rf -- "$TEST_ROOT"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

# Execute the startup block verbatim apart from redirecting its filesystem
# paths into the fixture. Stop before discovery or any service can start.
# TEST_ROOT is expanded when the generated script runs.
# shellcheck disable=SC2016
sed -n '/^supervisor_curl() {/q; p' "$wrapper" |
    sed -e 's|/data/options.json|"${TEST_ROOT}/options.json"|g' \
        -e 's|/ha_share|${TEST_ROOT}/ha_share|g' \
        -e 's| /torrents$| "${TEST_ROOT}/torrents"|' > "$TEST_ROOT/watch.sh"
mkdir -p "$TEST_ROOT/ha_share/"{torrents,'nested folder'} "$TEST_ROOT/outside"
ln -s "$TEST_ROOT/outside" "$TEST_ROOT/ha_share/escape"
ln -s 'nested folder' "$TEST_ROOT/ha_share/internal"

watch_case() {
    local name="$1" expected="$2" link="$TEST_ROOT/torrents"
    rm -f -- "$link" "$TEST_ROOT/options.json"
    if [[ $# == 3 ]]; then
        printf '%s' "$3" > "$TEST_ROOT/options.json"
    fi
    if bash "$TEST_ROOT/watch.sh" >"$TEST_ROOT/watch.out" 2>"$TEST_ROOT/watch.err"; then
        [[ -n "$expected" && "$(readlink "$link")" == "$TEST_ROOT/ha_share/$expected" ]] ||
            fail "$name: unexpected watch link"
    else
        [[ -z "$expected" && ! -L "$link" ]] || fail "$name: unexpected startup failure"
        grep -Fq '[HA wrapper] ERROR:' "$TEST_ROOT/watch.err" || fail "$name: missing validation error on stderr"
        [[ ! -s "$TEST_ROOT/watch.out" ]] || fail "$name: unexpected validation output on stdout"
    fi
}

watch_case 'missing options file' torrents
watch_case 'missing option' torrents '{}'
watch_case 'null option' torrents '{"watch_folder":null}'
watch_case 'relative path' torrents '{"watch_folder":"torrents"}'
watch_case 'normalized path' 'nested folder' '{"watch_folder":"///nested folder///"}'
watch_case 'internal symlink' 'nested folder' '{"watch_folder":"internal"}'
watch_case 'empty file' '' ''
watch_case 'invalid JSON' '' '{'
watch_case 'non-object options' '' '[]'
watch_case 'non-string value' '' '{"watch_folder":false}'
watch_case 'empty value' '' '{"watch_folder":""}'
watch_case 'blank value' '' '{"watch_folder":"   "}'
watch_case 'share root' '' '{"watch_folder":"///"}'
watch_case 'parent segment' '' '{"watch_folder":"torrents/../outside"}'
watch_case 'current directory segment' '' '{"watch_folder":"torrents/./child"}'
watch_case 'control character' '' '{"watch_folder":"torrents\nother"}'
watch_case 'escaping symlink' '' '{"watch_folder":"escape/child"}'

# Verify early token capture keeps tokens unexported and removes SUPERVISOR_TOKEN
# and HASSIO_TOKEN before child processes (such as jq, realpath, or nginx -t) run.
test_token='synthetic-supervisor-token'
test_hassio_token='synthetic-hassio-token'

cat "$TEST_ROOT/watch.sh" > "$TEST_ROOT/early-token.sh"
cat >> "$TEST_ROOT/early-token.sh" <<'EOF'
[[ ! -v SUPERVISOR_TOKEN && ! -v HASSIO_TOKEN ]] || exit 11
[[ "${SUPERVISOR_API_TOKEN:-}" == "${EXPECTED_CAPTURE}" ]] || exit 12
if env | grep -Eq '^(SUPERVISOR_TOKEN|HASSIO_TOKEN|SUPERVISOR_API_TOKEN)='; then
    exit 13
fi
EOF
rm -f -- "$TEST_ROOT/torrents" "$TEST_ROOT/options.json"
SUPERVISOR_API_TOKEN="pre-exported-stale" SUPERVISOR_TOKEN="$test_token" HASSIO_TOKEN="$test_hassio_token" EXPECTED_CAPTURE="$test_token" \
    bash "$TEST_ROOT/early-token.sh" >"$TEST_ROOT/early.out" 2>"$TEST_ROOT/early.err" ||
    fail 'early token capture: SUPERVISOR_TOKEN priority or export -n check failed'
if grep -Fq "$test_token" "$TEST_ROOT/early.out" "$TEST_ROOT/early.err" ||
    grep -Fq "$test_hassio_token" "$TEST_ROOT/early.out" "$TEST_ROOT/early.err" ||
    grep -Fq "pre-exported-stale" "$TEST_ROOT/early.out" "$TEST_ROOT/early.err"; then
    fail 'early token capture: token leaked in startup output'
fi

rm -f -- "$TEST_ROOT/torrents" "$TEST_ROOT/options.json"
env -u SUPERVISOR_TOKEN HASSIO_TOKEN="$test_hassio_token" EXPECTED_CAPTURE="$test_hassio_token" \
    bash "$TEST_ROOT/early-token.sh" >"$TEST_ROOT/early.out" 2>"$TEST_ROOT/early.err" ||
    fail 'early token capture: HASSIO_TOKEN fallback or unexport check failed'
if grep -Fq "$test_hassio_token" "$TEST_ROOT/early.out" "$TEST_ROOT/early.err"; then
    fail 'early token capture: HASSIO_TOKEN leaked in startup output'
fi

# Load the real discovery functions and replace only their external inputs.
# shellcheck source=/dev/null
source <(sed -n '/^supervisor_curl() {/,/^RUSTATIO_API=/{ /^RUSTATIO_API=/!p; }' "$wrapper")
# Consumed by register_discovery in the extracted wrapper.
# shellcheck disable=SC2034
SHUTDOWN_REQUESTED=0
expected_token="$test_token"
calls="$TEST_ROOT/calls"
captured_payload="$TEST_ROOT/payload"

# These mocks are called by the extracted discovery functions.
# shellcheck disable=SC2329,SC2317
hostname() { printf '%s\n' synthetic-host; }

# shellcheck disable=SC2329,SC2317
curl() {
    local header arg
    for arg in "$@"; do
        [[ "$arg" != *"$test_token"* && "$arg" != *"$test_hassio_token"* ]] || { touch "$TEST_ROOT/leak"; return 1; }
    done
    [[ ! -v SUPERVISOR_API_TOKEN && ! -v SUPERVISOR_TOKEN && ! -v HASSIO_TOKEN ]] || { touch "$TEST_ROOT/leak"; return 1; }
    IFS= read -r header
    [[ "$header" == "Authorization: Bearer $expected_token" ]] || { touch "$TEST_ROOT/bad-header"; return 1; }
    case "${!#}" in
        */addons/self/info)
            echo info >> "$calls"
            [[ "$scenario" != unavailable ]] || return 7
            if [[ "$scenario" == invalid-identity ]]; then
                echo '{'
            elif [[ "$scenario" == supervisor-host ]]; then
                echo '{"data":{"slug":"synthetic-app","hostname":"supervisor-assigned-host"}}'
            else
                echo '{"data":{"slug":"synthetic-app"}}'
            fi
            ;;
        */discovery)
            if [[ " $* " == *' -X POST '* ]]; then
                echo post >> "$calls"
                printf '%s\n' "${@: -2:1}" > "$captured_payload"
                if [[ "$scenario" == invalid-post ]]; then
                    echo '{'
                else
                    echo '{"data":{"uuid":"registered"}}'
                fi
            else
                echo list >> "$calls"
                case "$scenario" in
                    existing) echo '{"data":{"discovery":[{"app":"synthetic-app","service":"rustatio","uuid":"existing"}]}}' ;;
                    invalid-list) echo '{' ;;
                    *) echo '{"data":{"discovery":[]}}' ;;
                esac
            fi
            ;;
        *) touch "$TEST_ROOT/unexpected-call"; return 1 ;;
    esac
}

discovery_case() {
    local scenario="$1" expected_calls="$2" message="$3"
    : > "$calls"
    expected_token="$test_token"
    unset SUPERVISOR_API_TOKEN SUPERVISOR_TOKEN HASSIO_TOKEN
    if [[ "$scenario" == captured-only ]]; then
        # Consumed by register_discovery in the extracted wrapper.
        # shellcheck disable=SC2034
        SUPERVISOR_API_TOKEN="$test_token"
    elif [[ "$scenario" == hassio-only ]]; then
        export HASSIO_TOKEN="$test_hassio_token"
        expected_token="$test_hassio_token"
    elif [[ "$scenario" != missing-token ]]; then
        export SUPERVISOR_TOKEN="$test_token"
        export HASSIO_TOKEN="$test_hassio_token"
    fi
    register_discovery > "$TEST_ROOT/discovery.log" 2>&1
    [[ "$(paste -sd ' ' "$calls")" == "$expected_calls" ]] || fail "$scenario: unexpected requests"
    grep -Fq "$message" "$TEST_ROOT/discovery.log" || fail "$scenario: missing status message"
    [[ ! -v SUPERVISOR_API_TOKEN && ! -v SUPERVISOR_TOKEN && ! -v HASSIO_TOKEN &&
        ! -e "$TEST_ROOT/leak" && ! -e "$TEST_ROOT/bad-header" && ! -e "$TEST_ROOT/unexpected-call" ]] ||
        fail "$scenario: invalid request or token handling"
    if grep -Fq "$test_token" "$TEST_ROOT/discovery.log" ||
        grep -Fq "$test_hassio_token" "$TEST_ROOT/discovery.log"; then
        fail "$scenario: token in logs"
    fi
}

discovery_case existing 'info list' 'already registered (existing)'
discovery_case existing 'info list' 'already registered (existing)'
discovery_case missing-token '' 'SUPERVISOR_TOKEN is unavailable'
discovery_case captured-only 'info list post' 'Registered Home Assistant discovery (registered)'
discovery_case hassio-only 'info list post' 'Registered Home Assistant discovery (registered)'
discovery_case invalid-identity info 'did not return the app slug'
discovery_case unavailable info 'could not read app identity'
discovery_case new 'info list post' 'Registered Home Assistant discovery (registered)'
jq -e '. == {service:"rustatio",config:{host:"synthetic-host",port:8080}}' "$captured_payload" >/dev/null
discovery_case supervisor-host 'info list post' 'Registered Home Assistant discovery (registered)'
jq -e '. == {service:"rustatio",config:{host:"supervisor-assigned-host",port:8080}}' "$captured_payload" >/dev/null
discovery_case invalid-post 'info list post' 'invalid Supervisor discovery response'
# Current behavior under an invalid list: registration is attempted anyway.
discovery_case invalid-list 'info list post' 'Registered Home Assistant discovery (registered)'

# Verify tokens are unset before nginx -t, and nginx -t runs before Supervisor discovery.
unset_tokens_line="$(grep -n '^unset SUPERVISOR_TOKEN HASSIO_TOKEN$' "$wrapper" | head -n1 | cut -d: -f1)"
nginx_test_line="$(grep -n '^nginx -t$' "$wrapper" | cut -d: -f1)"
discovery_call_line="$(grep -n '^register_discovery$' "$wrapper" | cut -d: -f1)"
[[ -n "$unset_tokens_line" && -n "$nginx_test_line" && -n "$discovery_call_line" &&
    "$unset_tokens_line" -lt "$nginx_test_line" && "$nginx_test_line" -lt "$discovery_call_line" ]] ||
    fail 'startup order: expected token unset before nginx -t and nginx -t before register_discovery'

echo 'Watch-folder and Supervisor discovery tests passed.'
