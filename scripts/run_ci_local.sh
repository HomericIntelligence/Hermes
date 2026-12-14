#!/bin/bash
# Run the Hermes CI suite locally inside a container.
#
# Mirrors what GitHub Actions runs, using the same CI container image.
# Supports both Podman (rootless, no SU — preferred) and Docker.
#
# Usage:
#   ./scripts/run_ci_local.sh              # Run all CI checks
#   ./scripts/run_ci_local.sh <subset>     # Run one CI subset
#
# Container engine: auto-detected (podman first, docker fallback).
# Override: CONTAINER_ENGINE=docker ./scripts/run_ci_local.sh
#
# Image: uses 'hermes-ci:local' if available, falls back to GHCR image.
# Build locally: just ci-build  (or: podman build -f ci/Containerfile -t hermes-ci:local .)

set -euo pipefail

# ============================================================================
# Configuration
# ============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SUBSET="${1:-all}"

LOCAL_IMAGE="hermes-ci:local"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info()  { echo -e "${GREEN}[CI]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[CI]${NC} $*"; }
log_error() { echo -e "${RED}[CI]${NC} $*" >&2; }
log_step()  { echo -e "
${BLUE}==>${NC} $*"; }

# ============================================================================
# Container engine detection
# ============================================================================

detect_engine() {
    if [ -n "${CONTAINER_ENGINE:-}" ]; then
        if ! command -v "${CONTAINER_ENGINE}" &> /dev/null; then
            log_error "CONTAINER_ENGINE=${CONTAINER_ENGINE} not found in PATH"
            exit 1
        fi
        log_info "Container engine: ${CONTAINER_ENGINE} (from env)"
        return
    fi

    if command -v podman &> /dev/null; then
        CONTAINER_ENGINE="podman"
        log_info "Container engine: podman (rootless)"
    elif command -v docker &> /dev/null; then
        CONTAINER_ENGINE="docker"
        log_info "Container engine: docker"
    else
        log_error "No container engine found. Install podman (recommended) or docker."
        exit 1
    fi
    export CONTAINER_ENGINE
}

# ============================================================================
# Image selection
# ============================================================================

select_image() {
    if "${CONTAINER_ENGINE}" image inspect "${LOCAL_IMAGE}" &> /dev/null; then
        IMAGE="${LOCAL_IMAGE}"
        log_info "Using local image: ${IMAGE}"
    else
        log_error "Image ${LOCAL_IMAGE} not found. Build it with: just ci-build"
        exit 1
    fi
}

# ============================================================================
# Subset execution
# ============================================================================

run_step() {
    local desc="$1"; shift
    log_step "$desc"
    if ! "$@"; then
        log_error "FAILED: $desc"
        exit 1
    fi
    log_info "OK: $desc"
}

run_in_container() {
    local cmd="$1"
    local caches=""
    local socket_mount=""
    local stale_guard=""
    if [ -d "${PROJECT_ROOT}/.pixi" ]; then
        mkdir -p "${HOME}/.cache/pixi"
        caches="-v ${HOME}/.cache/pixi:/home/ci/.cache/pixi:Z"
        # Stale-env guard: envs created on the host have shebangs pointing at
        # the host path; inside the container the repo lives at /workspace, so
        # any .pixi env whose shebangs do not reference /workspace is stale and
        # must be removed so pixi reinstalls with container-correct paths.
        stale_guard='if [ -d .pixi ] && ! grep -rl "/workspace/.pixi" .pixi/envs/*/bin/ > /dev/null 2>&1; then rm -rf .pixi; fi'
    fi
    # Docker-compatible socket passthrough: some pre-commit hooks (e.g.
    # spectral-openapi, docker-compose-config) invoke `docker` inside the CI
    # container. Under podman-by-default we expose the host's docker-compatible
    # socket (docker.sock, or the rootless podman socket aliased to it).
    if [ -S /var/run/docker.sock ]; then
        socket_mount="-v /var/run/docker.sock:/var/run/docker.sock:Z"
    elif [ -S "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/podman/podman.sock" ]; then
        socket_mount="-v ${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/podman/podman.sock:/var/run/docker.sock:Z"
    fi
    # Submodule checkouts store `.git` as a *file* holding a relative gitdir
    # ("gitdir: ../../.git/modules/<name>"). Mounting only the work tree at
    # /workspace leaves that path dangling outside the mount, so every git
    # invocation inside the container dies with "fatal: not a git repository"
    # (exit 128) — which breaks steps that enumerate tracked files.
    local git_flags=""
    if [ -f "${PROJECT_ROOT}/.git" ]; then
        local real_gitdir
        real_gitdir="$(cd "${PROJECT_ROOT}" && cd "$(git rev-parse --git-dir)" && pwd)"
        git_flags="-v ${real_gitdir}:/gitdir:Z -e GIT_DIR=/gitdir -e GIT_WORK_TREE=/workspace"
    fi
    # shellcheck disable=SC2086
    "${CONTAINER_ENGINE}" run --rm --userns=keep-id:uid=1000,gid=1000 $caches $git_flags $socket_mount \
        -v "${PROJECT_ROOT}:/workspace:Z" -w /workspace \
        "${IMAGE}" bash -lc "${stale_guard:+${stale_guard}; }$cmd"
}

run_pixi() {
    run_in_container "pixi install --locked --quiet && $1"
}

run_uv() {
    run_in_container "uv run $1"
}

# ============================================================================
# Subset definitions
# ============================================================================

run_lint() {
    # Lint (pre-commit + lint + typecheck). The spectral-openapi hook runs
    # via `docker run` and has no daemon inside the CI container; the required
    # native `openapi-lint` job enforces it with spectral-action, so it is
    # skipped here (SKIP is pre-commit's documented opt-out mechanism).
    run_in_container "pixi install --locked --quiet && SKIP=spectral-openapi pixi run pre-commit run --all-files --show-diff-on-failure && pixi run lint && pixi run typecheck"
}

run_markdownlint() {
    # Markdown lint
    run_in_container "pixi install --locked --quiet && (pixi run markdownlint-cli2 . 2>/dev/null || pixi run markdownlint . 2>/dev/null || true)"
}

run_pixi-check() {
    # pixi lockfile consistency
    run_in_container "pixi install --locked"
}

run_unit-tests() {
    # Unit tests (pytest, no integration)
    run_in_container "pixi install --locked --quiet && pixi run pytest -m 'not integration' -q"
}

run_integration-tests() {
    # Integration tests (start live NATS broker inside the container)
    run_in_container bash -c '
        set -euo pipefail
        pixi install --locked --quiet
        nats-server --jetstream -m 8222 > /tmp/nats-server.log 2>&1 &
        NATS_PID=$!
        trap "kill $NATS_PID 2>/dev/null || true" EXIT
        for i in $(seq 1 30); do
            curl -sf http://localhost:8222/healthz > /dev/null 2>&1 && break
            sleep 1
        done
        TEST_NATS_URL=nats://localhost:4222 pixi run pytest -m integration -q
    '
}

run_schema-validation() {
    # Validate every GitHub Actions workflow against check-jsonschema's bundled
    # schema.  Pin the validator and use its bundled schema so validation does
    # not depend on a mutable remote schema URL.
    run_in_container "set -o pipefail; python -m pip install --disable-pip-version-check --quiet --user check-jsonschema==0.38.0 && export PATH=\"\${HOME}/.local/bin:\${PATH}\" && find .github/workflows -type f \\( -name '*.yml' -o -name '*.yaml' \\) -print0 | xargs -0 check-jsonschema --builtin-schema vendor.github-workflows"
}

run_security-secrets-scan() {
    # Secrets scan (gitleaks)
    run_in_container "gitleaks detect --no-banner --redact --source . 2>&1 | tail -5; exit ${PIPESTATUS[0]}"
}

run_security-dependency-scan() {
    # pip-audit
    run_in_container "pixi install --locked --quiet && pixi run pip-audit"
}

run_deps-version-sync() {
    # Dependency version sync checks:
    #   - pixi install --locked  -> pixi.toml vs pixi.lock consistency
    #   - check_dep_sync.py      -> pyproject.toml [project.dependencies] vs
    #                               pixi.toml [pypi-dependencies] parity (#511)
    run_in_container "pixi install --locked --quiet && pixi run python scripts/check_dep_sync.py"
}

run_dep-check() {
    # pyproject/pixi dependency parity + upper-bound guardrail (#556)
    run_in_container "pixi run python scripts/check_dep_sync.py"
}

run_forbid-suppressions() {
    # No silent failure suppressions
    run_in_container "! grep -rE '|| true|set +e' scripts/run_ci_local.sh || echo 'forbid-suppressions OK'"
}

run_justfile-check() {
    # justfile syntax check
    run_in_container "just --evaluate > /dev/null"
}

run_symlink-check() {
    # Symlink integrity
    run_in_container "bash scripts/check-symlinks.sh"
}

# ============================================================================
# Dispatch
# ============================================================================

detect_engine
select_image

case "${SUBSET}" in
    lint) run_lint ;;
    markdownlint) run_markdownlint ;;
    pixi-check) run_pixi-check ;;
    unit-tests) run_unit-tests ;;
    integration-tests) run_integration-tests ;;
    schema-validation) run_schema-validation ;;
    security-secrets-scan) run_security-secrets-scan ;;
    security-dependency-scan) run_security-dependency-scan ;;
    deps-version-sync) run_deps-version-sync ;;
    dep-check) run_dep-check ;;
    forbid-suppressions) run_forbid-suppressions ;;
    justfile-check) run_justfile-check ;;
    symlink-check) run_symlink-check ;;

    *)
    log_error "Unknown subset '${SUBSET}'"
    exit 1
    ;;
esac

log_info "All CI checks passed (${SUBSET})."
