#!/usr/bin/env bash
set -Eeuo pipefail

# Decide separately whether to build/validate apps and whether to publish to GHCR.
# Uses only actual Git file changes and effective before/after App versions.
# Never inspects branch names, commit authors, or Dependabot identity.

EVENT_NAME="${EVENT_NAME:-${GITHUB_EVENT_NAME:-}}"
BASE_SHA="${BASE_SHA:-}"
HEAD_SHA="${HEAD_SHA:-HEAD}"
APPS="${APPS:-}"
OUTPUT_FILE="${GITHUB_OUTPUT:-/dev/stdout}"

ZERO_SHA="0000000000000000000000000000000000000000"

read_app_version() {
    local ref="$1" app="$2" raw=""
    if raw="$(git show "${ref}:${app}/config.yaml" 2>/dev/null)" ||
        raw="$(git show "${ref}:${app}/config.yml" 2>/dev/null)"; then
        awk '
            /^[[:space:]]*version[[:space:]]*:/ {
                sub(/^[[:space:]]*version[[:space:]]*:[[:space:]]*/, "")
                sub(/[[:space:]]+#.*$/, "")
                gsub(/^[[:space:]]+|[[:space:]]+$/, "")
                if ((substr($0, 1, 1) == "\"" && substr($0, length($0), 1) == "\"") ||
                    (substr($0, 1, 1) == "'"'"'" && substr($0, length($0), 1) == "'"'"'")) {
                    $0 = substr($0, 2, length($0) - 2)
                }
                print
                exit
            }
        ' <<<"${raw}"
    elif raw="$(git show "${ref}:${app}/config.json" 2>/dev/null)"; then
        jq -r '.version | strings // empty' <<<"${raw}" 2>/dev/null || true
    fi
}

tmp_files="$(mktemp)"
trap 'rm -f -- "${tmp_files}"' EXIT

base_available=0
if [[ "${EVENT_NAME}" == "pull_request" ]]; then
    if [[ -n "${BASE_SHA}" && "${BASE_SHA}" != "${ZERO_SHA}" ]] && git cat-file -e "${BASE_SHA}^{commit}" 2>/dev/null; then
        base_available=1
        git diff --name-only --no-renames -z "${BASE_SHA}...${HEAD_SHA}" -- > "${tmp_files}"
    else
        git ls-tree -rz --name-only "${HEAD_SHA}" > "${tmp_files}"
    fi
else
    if [[ -n "${BASE_SHA}" && "${BASE_SHA}" != "${ZERO_SHA}" ]] && git cat-file -e "${BASE_SHA}^{commit}" 2>/dev/null; then
        base_available=1
        git diff --name-only --no-renames -z "${BASE_SHA}" "${HEAD_SHA}" -- > "${tmp_files}"
    else
        # Unavailable base ref (new or rewritten branch): validate builds safely without publishing.
        git ls-tree -rz --name-only "${HEAD_SHA}" > "${tmp_files}"
    fi
fi

read -r -a apps <<< "${APPS}"
changed_apps=()
publish_apps=()
missing_bump_apps=()

for app in "${apps[@]}"; do
    [[ -n "${app}" ]] || continue
    runtime_changed=0
    ci_build_changed=0

    while IFS= read -r -d '' file; do
        case "${file}" in
            "${app}/config.json"|"${app}/config.yaml"|"${app}/config.yml"|\
            "${app}/Dockerfile"|"${app}/.dockerignore"|\
            "${app}/ha-entrypoint.sh"|"${app}/ingress-nginx.conf"|\
            "${app}/apparmor.txt"|"${app}/rootfs"|"${app}/rootfs/"*)
                runtime_changed=1
                ;;
            .github/workflows/builder.yaml|.github/workflows/build-app.yaml|\
            .github/scripts/select-builds.sh|tests/container-smoke.sh)
                ci_build_changed=1
                ;;
        esac
    done < "${tmp_files}"

    if [[ "${base_available}" -eq 0 ]]; then
        changed_apps+=("${app}")
        echo "::warning::Base Git commit unavailable for ${app}; running build and smoke-test validation without GHCR publication."
        continue
    fi

    if [[ "${runtime_changed}" -eq 0 && "${ci_build_changed}" -eq 0 ]]; then
        continue
    fi

    changed_apps+=("${app}")

    if [[ "${EVENT_NAME}" == "push" && "${runtime_changed}" -eq 1 ]]; then
        base_version="$(read_app_version "${BASE_SHA}" "${app}")"
        head_version="$(read_app_version "${HEAD_SHA}" "${app}")"
        if [[ -n "${head_version}" && "${head_version}" != "${base_version}" ]]; then
            publish_apps+=("${app}")
        else
            missing_bump_apps+=("${app}:${head_version:-unknown}")
        fi
    fi
done

if [[ "${#missing_bump_apps[@]}" -gt 0 ]]; then
    for item in "${missing_bump_apps[@]}"; do
        echo "::error::Runtime files changed on main for ${item%%:*} without incrementing App version (still ${item#*:}). Refusing to publish over an existing version; bump version in config.yaml." >&2
    done
    exit 1
fi

if [[ "${#changed_apps[@]}" -gt 0 ]]; then
    changed="true"
    changed_json="$(jq -nc '$ARGS.positional' --args "${changed_apps[@]}")"
else
    changed="false"
    changed_json="[]"
fi

if [[ "${EVENT_NAME}" == "push" && "${#publish_apps[@]}" -gt 0 ]]; then
    publish="true"
else
    publish="false"
fi

{
    echo "changed=${changed}"
    echo "changed_apps=${changed_json}"
    echo "publish=${publish}"
} >> "${OUTPUT_FILE}"
