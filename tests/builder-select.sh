#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/.github/scripts/select-builds.sh"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf -- "${TEST_ROOT}"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

init_repo() {
    local repo="${TEST_ROOT}/repo"
    rm -rf -- "${repo}"
    mkdir -p "${repo}/.github/workflows" "${repo}/.github/scripts" "${repo}/rustatio" "${repo}/tests"
    git -C "${repo}" init -q -b main
    git -C "${repo}" config user.name "CI Test"
    git -C "${repo}" config user.email "ci-test@example.invalid"

    printf 'name: Rustatio\nversion: "1.0.9"\n' > "${repo}/rustatio/config.yaml"
    printf 'FROM scratch\n' > "${repo}/rustatio/Dockerfile"
    printf '#!/bin/bash\n' > "${repo}/rustatio/ha-entrypoint.sh"
    printf 'name: Builder\n' > "${repo}/.github/workflows/builder.yaml"
    printf 'name: Build app\n' > "${repo}/.github/workflows/build-app.yaml"
    printf 'name: Lint\n' > "${repo}/.github/workflows/lint.yaml"
    printf 'version: 2\n' > "${repo}/.github/dependabot.yml"
    printf '# README\n' > "${repo}/README.md"
    printf '#!/usr/bin/env bash\n' > "${repo}/tests/selective-resume.sh"
    printf '#!/usr/bin/env bash\n' > "${repo}/tests/container-smoke.sh"

    git -C "${repo}" add -A
    git -C "${repo}" commit -q -m "initial"
}

run_case() {
    local name="$1" event="$2" expected_rc="$3" expected_changed="$4" expected_publish="$5" custom_base="${6:-}"
    local repo="${TEST_ROOT}/repo"
    local base head out err rc=0

    head="$(git -C "${repo}" rev-parse HEAD)"
    if [[ -n "${custom_base}" ]]; then
        base="${custom_base}"
    else
        base="$(git -C "${repo}" rev-parse HEAD~1)"
    fi

    out="${TEST_ROOT}/out"
    err="${TEST_ROOT}/err"
    : > "${out}"
    : > "${err}"

    (
        cd "${repo}"
        EVENT_NAME="${event}" BASE_SHA="${base}" HEAD_SHA="${head}" APPS="rustatio" GITHUB_OUTPUT="${out}" \
            bash "${SCRIPT}" >/dev/null 2>"${err}"
    ) || rc=$?

    [[ "${rc}" -eq "${expected_rc}" ]] || fail "${name} (${event}): expected rc=${expected_rc}, got ${rc} (stderr: $(cat "${err}"))"
    if [[ "${expected_rc}" -eq 0 ]]; then
        grep -Fq "changed=${expected_changed}" "${out}" || fail "${name} (${event}): expected changed=${expected_changed}, got $(tr '\n' ' ' < "${out}")"
        grep -Fq "publish=${expected_publish}" "${out}" || fail "${name} (${event}): expected publish=${expected_publish}, got $(tr '\n' ' ' < "${out}")"
    else
        grep -Fq "without incrementing App version" "${err}" || fail "${name} (${event}): missing explicit version-bump error"
    fi
}

commit_change() {
    local repo="${TEST_ROOT}/repo"
    git -C "${repo}" add -A
    git -C "${repo}" commit -q -m "change"
}

# 1. Documentation only
init_repo
printf 'updated docs\n' >> "${TEST_ROOT}/repo/README.md"
commit_change
run_case "docs-only" pull_request 0 false false
run_case "docs-only" push 0 false false

# 2. Unit tests only (and lint workflow)
init_repo
printf '# test tweak\n' >> "${TEST_ROOT}/repo/tests/selective-resume.sh"
printf '# lint tweak\n' >> "${TEST_ROOT}/repo/.github/workflows/lint.yaml"
commit_change
run_case "unit-tests-only" pull_request 0 false false
run_case "unit-tests-only" push 0 false false

# 3. Workflow only (builder.yaml / build-app.yaml / container-smoke.sh)
init_repo
printf '# workflow tweak\n' >> "${TEST_ROOT}/repo/.github/workflows/builder.yaml"
commit_change
run_case "workflow-only" pull_request 0 true false
run_case "workflow-only" push 0 true false

# 4a. Dependabot config only
init_repo
printf '# dependabot tweak\n' >> "${TEST_ROOT}/repo/.github/dependabot.yml"
commit_change
run_case "dependabot-config-only" pull_request 0 false false
run_case "dependabot-config-only" push 0 false false

# 4b. Dependabot-style SHA bump in build-app.yaml + lint.yaml (no runtime change)
init_repo
printf '# bump action sha\n' >> "${TEST_ROOT}/repo/.github/workflows/build-app.yaml"
printf '# bump action sha\n' >> "${TEST_ROOT}/repo/.github/workflows/lint.yaml"
commit_change
run_case "dependabot-action-bump" pull_request 0 true false
run_case "dependabot-action-bump" push 0 true false

# 5. Dockerfile change without version bump
init_repo
printf 'LABEL test=1\n' >> "${TEST_ROOT}/repo/rustatio/Dockerfile"
commit_change
run_case "dockerfile-no-bump" pull_request 0 true false
run_case "dockerfile-no-bump" push 1 false false

# 6. Wrapper change without version bump
init_repo
printf '# wrapper fix\n' >> "${TEST_ROOT}/repo/rustatio/ha-entrypoint.sh"
commit_change
run_case "wrapper-no-bump" pull_request 0 true false
run_case "wrapper-no-bump" push 1 false false

# 7. New App version (runtime + version bump)
init_repo
printf 'name: Rustatio\nversion: "1.0.10"\n' > "${TEST_ROOT}/repo/rustatio/config.yaml"
printf '# wrapper fix\n' >> "${TEST_ROOT}/repo/rustatio/ha-entrypoint.sh"
commit_change
run_case "new-app-version" pull_request 0 true false
run_case "new-app-version" push 0 true true

# 8a. Mixed CI + runtime WITH version bump
init_repo
printf 'name: Rustatio\nversion: "1.0.10"\n' > "${TEST_ROOT}/repo/rustatio/config.yaml"
printf '# ci change\n' >> "${TEST_ROOT}/repo/.github/workflows/builder.yaml"
printf 'LABEL mixed=1\n' >> "${TEST_ROOT}/repo/rustatio/Dockerfile"
commit_change
run_case "mixed-ci-runtime-with-bump" pull_request 0 true false
run_case "mixed-ci-runtime-with-bump" push 0 true true

# 8b. Mixed CI + runtime WITHOUT version bump
init_repo
printf '# ci change\n' >> "${TEST_ROOT}/repo/.github/workflows/builder.yaml"
printf 'LABEL mixed=1\n' >> "${TEST_ROOT}/repo/rustatio/Dockerfile"
commit_change
run_case "mixed-ci-runtime-no-bump" pull_request 0 true false
run_case "mixed-ci-runtime-no-bump" push 1 false false

# 9. Unavailable Git base reference (all-zero SHA or missing SHA)
init_repo
run_case "missing-base-zero-sha" push 0 true false "0000000000000000000000000000000000000000"
run_case "missing-base-unknown-sha" push 0 true false "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"

echo "Builder build/publish selection tests passed."
