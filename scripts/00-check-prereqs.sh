#!/usr/bin/env bash
# 00-check-prereqs.sh — read-only preflight for the OpenShell deploy scripts.
#
# Purpose: verify, without changing anything, that this workstation and the
# target cluster are ready for scripts 10-50.
#
# Inputs: cluster.env (see cluster.env.example); nothing else.
# Changes: NOTHING (read-only: oc get/read calls, curl HEAD-style probes).
# Manual steps: none; failures tell you what to install or configure first.
#
# Checks:
#   - workstation tools: oc, helm, kubectl, python3(+PyYAML) or uv, jq,
#     kcadm.sh (Red Hat build of Keycloak admin CLI), OpenShell CLI
#   - oc is logged in (prints the server)
#   - Red Hat build of Agent Sandbox CSV is Succeeded
#   - CRD sandboxes.agents.x-k8s.io serves v1beta1
#   - when RUNTIME_CLASS is set: OpenShift sandboxed containers CSV is
#     Succeeded, RuntimeClass exists (KataConfig presence is a warning)
#   - Keycloak issuer is reachable over TLS (with OIDC_CA_FILE when set) and
#     reports the expected issuer string
#   - MaaS URL is reachable when MAAS_URL is set

set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib.sh"

usage() {
    cat <<'EOF'
Usage: 00-check-prereqs.sh [-h | --help]

Read-only preflight: checks workstation tools, cluster prerequisites (Agent
Sandbox operator/CRD, optional Kata), and reachability of Keycloak and MaaS.
Makes no changes to the cluster or to any system.

Inputs : cluster.env (CLUSTER_ENV overrides the path).
Changes: none.
Manual : none — failures describe what is missing.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h | --help) usage; exit 0 ;;
        *) printf 'ERROR: unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
done

lib::load_env
lib::require_vars NAMESPACE KEYCLOAK_URL KEYCLOAK_REALM

FAILS=0
ok()   { lib::info "PASS: $*"; }
bad()  { lib::warn "FAIL: $*"; FAILS=$((FAILS + 1)); }

# --- workstation tools -----------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

for tool in oc helm kubectl jq; do
    if have "$tool"; then ok "tool on PATH: $tool"; else bad "tool not found on PATH: $tool"; fi
done

if have python3 && python3 -c 'import yaml' >/dev/null 2>&1; then
    ok "python3 with PyYAML"
elif have uv; then
    ok "uv found (run the installer as: uv run --with pyyaml installer/install.py ...)"
else
    bad "need python3 with PyYAML, or uv (installer cannot run without one of them)"
fi

if have kcadm.sh; then
    ok "kcadm.sh on PATH (Keycloak admin CLI)"
elif [ -n "${KCADM:-}" ] && [ -x "${KCADM:-}" ]; then
    ok "kcadm at KCADM=$KCADM"
else
    lib::warn "WARN: kcadm.sh not found — only needed if you run 10-keycloak.sh yourself (install the RHBK admin CLI or set KCADM)"
fi

if [ -n "${OPENSHELL_CLI:-}" ] && [ -x "${OPENSHELL_CLI:-}" ]; then
    ok "OpenShell CLI at OPENSHELL_CLI=$OPENSHELL_CLI"
elif have "${OPENSHELL_CLI:-openshell}"; then
    ok "OpenShell CLI on PATH: ${OPENSHELL_CLI:-openshell}"
else
    bad "OpenShell CLI not found (needed by 40-maas-provider.sh and CLI login); set OPENSHELL_CLI"
fi

# --- cluster ----------------------------------------------------------------
server="$(oc whoami --show-server 2>/dev/null)" ||
    { bad "oc is not logged in; run 'oc login' first"; }
if [ -n "${server:-}" ]; then
    ok "oc logged in; server: $server"
    lib::info "target namespace: $NAMESPACE"
fi

csv_names="$(oc get csv -A -o jsonpath='{range .items[*]}{.metadata.name}={.status.phase}{"\n"}{end}' 2>/dev/null || true)"
if grep -q '^agent-sandbox-operator.*=Succeeded' <<<"$csv_names"; then
    ok "Red Hat build of Agent Sandbox CSV is Succeeded"
else
    bad "no Succeeded agent-sandbox-operator CSV (Red Hat build of Agent Sandbox; see PREREQUISITES.md)"
fi

crd_versions="$(oc get crd sandboxes.agents.x-k8s.io -o jsonpath='{range .spec.versions[*]}{.name}{" "}{end}' 2>/dev/null || true)"
if grep -qw v1beta1 <<<"$crd_versions"; then
    ok "CRD sandboxes.agents.x-k8s.io serves v1beta1"
else
    bad "CRD sandboxes.agents.x-k8s.io missing or does not serve v1beta1 (got: ${crd_versions:-none})"
fi

# --- Kata (only when RUNTIME_CLASS is set) ----------------------------------
if [ -n "${RUNTIME_CLASS:-}" ]; then
    if grep -q '^sandboxed-containers-operator.*=Succeeded' <<<"$csv_names"; then
        ok "OpenShift sandboxed containers CSV is Succeeded"
    else
        bad "RUNTIME_CLASS=$RUNTIME_CLASS but no Succeeded sandboxed-containers-operator CSV"
    fi
    if oc get runtimeclass "$RUNTIME_CLASS" >/dev/null 2>&1; then
        ok "RuntimeClass $RUNTIME_CLASS exists"
    else
        bad "RuntimeClass $RUNTIME_CLASS not found (see PREREQUISITES.md and docs/runbook-kata-aws.md)"
    fi
    if oc get kataconfig >/dev/null 2>&1; then
        ok "KataConfig present"
    else
        lib::warn "WARN: no KataConfig found (needed for Kata workloads; see docs/runbook-kata-aws.md)"
    fi
else
    ok "RUNTIME_CLASS empty -> runc sandboxes (Kata checks skipped)"
fi

# --- Keycloak issuer --------------------------------------------------------
ca_file="$(lib::env_path "${OIDC_CA_FILE:-}")"
curl_opts=(-sS --max-time 15)
if [ -n "$ca_file" ]; then
    if [ -r "$ca_file" ]; then
        curl_opts+=(--cacert "$ca_file")
    else
        lib::warn "WARN: OIDC_CA_FILE set but not readable: $ca_file (probing without a custom CA)"
    fi
fi
expected_issuer="${KEYCLOAK_URL%/}/realms/${KEYCLOAK_REALM}"
discovery="$KEYCLOAK_URL/realms/$KEYCLOAK_REALM/.well-known/openid-configuration"
if issuer="$(curl "${curl_opts[@]}" "$discovery" 2>/dev/null | jq -r '.issuer // empty' 2>/dev/null)" &&
    [ -n "$issuer" ]; then
    if [ "$issuer" = "$expected_issuer" ]; then
        ok "Keycloak issuer reachable and matches: $issuer"
    else
        bad "Keycloak issuer mismatch: got '$issuer', config expects '$expected_issuer'"
    fi
else
    bad "Keycloak discovery not reachable: $discovery (check URL, CA and network)"
fi

# --- MaaS (optional block) ---------------------------------------------------
if [ -n "${MAAS_URL:-}" ]; then
    code="$(curl "${curl_opts[@]}" -o /dev/null -w "%{http_code}" "${MAAS_URL%/}/v1/models" 2>/dev/null || true)"
    if [ -n "$code" ] && [ "$code" != "000" ]; then
        ok "MaaS URL reachable (HTTP $code; 401/403 is fine without a key)"
    else
        bad "MaaS URL not reachable: $MAAS_URL (check URL, OIDC_CA_FILE for a private CA, and network)"
    fi
else
    ok "MAAS_URL empty -> model provider skipped"
fi

echo
if [ "$FAILS" -gt 0 ]; then
    lib::action_required \
        "$FAILS prerequisite check(s) failed — fix them, then re-run scripts/00-check-prereqs.sh." \
        "Operator install steps (if you still need them): operators/README.md."
    exit 1
fi
lib::info "All prerequisite checks passed."
