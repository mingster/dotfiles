#!/usr/bin/env bash
# Project-specific hook overrides for bin/pre-pr-check.sh.
# Source this file by naming it bin/pre-pr-check-hooks.sh in your project.
# pre-pr-check.sh sources it automatically when present.
# Override only the hooks you need; the defaults in pre-pr-check.sh apply otherwise.

# ---------------------------------------------------------------------------
# project_web_root: return the absolute path where your web linter runs.
# Set to "${REPO_ROOT}" when the web app lives at the repository root.
# Leave the default (empty) to skip the web lint step.
# ---------------------------------------------------------------------------
# project_web_root() { echo "${REPO_ROOT}/web"; }

# ---------------------------------------------------------------------------
# project_web_js_check <web_root> <file>...
# Override when your project uses npm or pnpm instead of Bun.
# ---------------------------------------------------------------------------
# project_web_js_check() {
#   local web_root="$1"; shift
#   (cd "${web_root}" && npx biome check --no-errors-on-unmatched -- "$@")
# }

# ---------------------------------------------------------------------------
# project_extra_checks: add project-specific gates.
# Return non-zero to fail the gate. All commands run with set -euo pipefail.
# ---------------------------------------------------------------------------
# project_extra_checks() {
#   bash bin/check-prisma.sh
#   bash bin/contract-tests.sh
# }
