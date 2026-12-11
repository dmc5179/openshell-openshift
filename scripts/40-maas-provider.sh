#!/usr/bin/env bash
# 40-maas-provider.sh — optional: register the Red Hat OpenShift AI (RHOAI)
# MaaS provider with the OpenShell gateway, by wrapping
# providers/configure-maas-provider.sh.
#
# Purpose: install the MaaS provider profile into the gateway and create (or,
# with --rotate, refresh) the provider instance so sandboxes can call the
# served model.
#
# Inputs: cluster.env MAAS block (MAAS_URL, MAAS_MODEL, MAAS_TOKEN_FILE),
# the OpenShell CLI (OPENSHELL_CLI or on PATH). The wrapped script talks to
# the gateway with the CLI; the token is handed over via the environment,
# never argv.
# Changes: the gateway's provider/profile state (through the CLI); nothing on
# the Kubernetes cluster directly.
# Manual step (script stops without it): the MaaS API key file. The key is
# created by a person in the OpenShift AI dashboard (Gen AI studio -> API
# keys, shown once, sk-oai-... prefix) and saved mode 0600 to MAAS_TOKEN_FILE.
#
# Skips cleanly (exit 0) when MAAS_URL is empty.

set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib.sh"

ROTATE=0

usage() {
    cat <<'EOF'
Usage: 40-maas-provider.sh [-h | --help] [--dry-run] [--yes] [--rotate]

Registers the RHOAI MaaS model provider with the OpenShell gateway (wraps
providers/configure-maas-provider.sh). Optional step: skipped when MAAS_URL
is empty.

Inputs : cluster.env (MAAS_URL, MAAS_MODEL, MAAS_TOKEN_FILE); OpenShell CLI
         signed in as an openshell-admins member (run 35-cli-login.sh first).
Changes: gateway provider/profile state via the CLI. --dry-run prints the
         commands with the token redacted and contacts nothing.
Manual : MAAS_TOKEN_FILE must hold the MaaS API key (mode 0600). Create the
         key in the OpenShift AI dashboard -> Gen AI studio -> API keys;
         it is shown once. Never on a command line.
         --rotate refreshes the credential of an already-registered provider.
EOF
}

# shellcheck disable=SC2034  # DRY_RUN/ASSUME_YES are read by lib.sh
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h | --help) usage; exit 0 ;;
        --dry-run) DRY_RUN=1 ;;
        --yes) ASSUME_YES=1 ;;
        --rotate) ROTATE=1 ;;
        *) printf 'ERROR: unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

lib::load_env

if [ -z "${MAAS_URL:-}" ]; then
    lib::info "MAAS_URL is empty: model provider block disabled, nothing to do."
    exit 0
fi

lib::require_vars NAMESPACE MAAS_URL MAAS_MODEL MAAS_TOKEN_FILE

token_file="$(lib::env_path "$MAAS_TOKEN_FILE")"
if [ ! -s "$token_file" ]; then
    lib::action_required \
        "The MaaS API key file is missing or empty: $token_file" \
        "A person with dashboard access must create the key:" \
        "  OpenShift AI dashboard -> Gen AI studio -> API keys -> Create" \
        "  (the value starts with sk-oai- and is shown only once)" \
        "Save it straight into the file, mode 0600:" \
        "  umask 077 && printf '%s\\n' '<sk-oai-...>' > $MAAS_TOKEN_FILE" \
        "Never paste the key on a command line; scripts read it from this file only."
    exit 1
fi

# The wrapped script requires the CLI binary on PATH.
cli="${OPENSHELL_CLI:-openshell}"
case "$cli" in
    */*) if [ -x "$cli" ]; then cli_dir="$(dirname -- "$cli")"; export PATH="$cli_dir:$PATH"; fi ;;
    *) if ! command -v "$cli" >/dev/null 2>&1; then cli=""; fi ;;
esac
if [ -z "$cli" ] || ! command -v openshell >/dev/null 2>&1; then
    lib::action_required \
        "The OpenShell CLI was not found (needed to talk to the gateway)." \
        "Install it and either put 'openshell' on PATH or set OPENSHELL_CLI" \
        "in cluster.env to the binary path."
    exit 1
fi

lib::info "MaaS URL  : $MAAS_URL"
lib::info "This registers the provider profile with the gateway (CLI call)."
lib::confirm_change

wrapped_args=()
if [ "$DRY_RUN" = 1 ]; then wrapped_args+=(--dry-run); fi
if [ "$ROTATE" = 1 ]; then wrapped_args+=(--rotate); fi

lib::run env \
    MAAS_URL="$MAAS_URL" \
    MAAS_MODEL="$MAAS_MODEL" \
    MAAS_TOKEN_FILE="$token_file" \
    bash "$REPO_DIR/providers/configure-maas-provider.sh" "${wrapped_args[@]}"

lib::info "Done. Attach the provider at sandbox create:"
lib::info "  openshell sandbox create --name <name> --from <image> --provider maas \\"
lib::info "    --env \"OPENAI_BASE_URL=$MAAS_URL/v1\" -- sleep infinity"
lib::info "Send \$OPENAI_API_KEY verbatim inside the sandbox; never hard-code a placeholder."
lib::info "Check afterwards: python3 validate/validate.py maas -n $NAMESPACE --yes ..."
