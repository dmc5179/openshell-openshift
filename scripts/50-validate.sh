#!/usr/bin/env bash
# 50-validate.sh — read-only post-install validation, wrapping
# validate/validate.py.
#
# Purpose: print the CLI login hint (browser sign-in is a manual step), then
# run `validate.py status` for the install posture (gateway StatefulSet,
# dashboard Deployment, CRD, CA config, supervisor logs, runtime classes).
# With --smoke, additionally run `validate.py lifecycle` (creates and deletes
# a throwaway sandbox — the only non-read-only part, gated behind --yes /
# confirmation).
#
# Inputs: cluster.env (NAMESPACE, RUNTIME_CLASS, OIDC_CA_FILE); oc logged in;
# python3 + PyYAML (or uv); kubectl on PATH.
# Changes: none by default; --smoke creates/deletes a temporary sandbox.
# Manual steps (printed, not blocking):
#   - OpenShell CLI login is interactive per user: `openshell gateway login`
#     opens a browser and waits ~120 s for the callback. Use a private window
#     if the browser already holds another Keycloak session, and export
#     SSL_CERT_FILE with the ingress CA so token refresh works.

set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib.sh"

SMOKE=0

usage() {
    cat <<'EOF'
Usage: 50-validate.sh [-h | --help] [--yes] [--smoke]

Read-only validation of the installed stack: validate.py status (gateway,
dashboard, CRD, CA config, supervisor log scan, runtime classes).
--smoke additionally runs validate.py lifecycle (creates/deletes one
temporary sandbox; needs --yes or an interactive confirmation).

Inputs : cluster.env; oc logged in; python3 + PyYAML (or uv); kubectl.
Changes: none by default; with --smoke a throwaway sandbox named
         validate-smoke is created and deleted.
Manual : CLI login is a per-user browser step (printed after the run):
         openshell gateway login  — waits ~120 s for the callback; use a
         private window if another Keycloak session is open; export
         SSL_CERT_FILE=<ingress CA> for token refresh.
EOF
}

# shellcheck disable=SC2034  # DRY_RUN/ASSUME_YES are read by lib.sh
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h | --help) usage; exit 0 ;;
        --yes) ASSUME_YES=1 ;;
        --smoke) SMOKE=1 ;;
        *) printf 'ERROR: unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

lib::load_env
lib::require_vars NAMESPACE

# The CLI picks the gateway via OPENSHELL_GATEWAY (env form of -g).
export OPENSHELL_GATEWAY="$NAMESPACE"

if ! command -v kubectl >/dev/null 2>&1; then
    lib::action_required "kubectl must be on PATH for validate.py."
    exit 1
fi

# Build the python invocation: plain python3 with PyYAML, else uv.
if command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' >/dev/null 2>&1; then
    run_py() { python3 "$REPO_DIR/validate/validate.py" "$@"; }
elif command -v uv >/dev/null 2>&1; then
    run_py() { uv run --no-project --python 3.12 --with pyyaml python3 "$REPO_DIR/validate/validate.py" "$@"; }
else
    lib::action_required "Need python3 with PyYAML, or uv (see PREREQUISITES.md)."
    exit 1
fi

lib::target_banner
lib::info "Running validate.py status (read-only) ..."
cli_args=(--openshell-bin "${OPENSHELL_CLI:-openshell}" --gateway "$NAMESPACE")
status_args=(status --namespace "$NAMESPACE" "${cli_args[@]}" --expect-additional-ca --log-lines 1000)
if [ -n "${RUNTIME_CLASS:-}" ]; then
    status_args+=(--expect-runtime-class "$RUNTIME_CLASS")
fi
run_py "${status_args[@]}"

if [ "$SMOKE" = 1 ]; then
    lib::info "--smoke: running validate.py lifecycle (creates and deletes sandbox validate-smoke)"
    lib::confirm_change
    run_py lifecycle --namespace "$NAMESPACE" "${cli_args[@]}" --yes --sandbox-name validate-smoke --timeout 300
fi

echo
lib::info "CLI login (manual, per user): bash scripts/35-cli-login.sh (later: openshell gateway login $NAMESPACE)"
lib::info "  - opens a browser and waits ~120 s for the callback;"
lib::info "  - use a private browser window if you already have a Keycloak session;"
if [ -n "${OIDC_CA_FILE:-}" ]; then
    lib::info "  - token refresh needs the ingress CA: export SSL_CERT_FILE=$(lib::env_path "$OIDC_CA_FILE")"
fi
lib::info "Further checks (browser login first): validate.py lifecycle | egress | ca-trust | maas"
lib::info "  see docs/runbook-connected.md section 8."
lib::info "Done."
