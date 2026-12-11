#!/usr/bin/env bash
# 30-install.sh — install OpenShell into $NAMESPACE on the target cluster.
#
# Purpose: create/label the namespace, apply the network manifests
# (EgressFirewall + gateway-ingress NetworkPolicy, with hosts filled in from
# cluster.env), create the ingress CA ConfigMap, then run the vendored
# installer: --check (offline render), --preflight (read-only cluster
# checks), and the real install.
#
# Inputs: cluster.env; the rendered config from 20-render-config.sh
# ($WORK_DIR/$NAMESPACE/config.json).
# Changes (cluster): namespace + label, EgressFirewall, NetworkPolicy,
# ConfigMap openshell-ingress-ca, and the Helm releases openshell /
# openshell-dashboard (via installer/install.py).
# Manual steps:
#   - run 20-render-config.sh first (this script stops if config.json is
#     missing)
#   - the installer creates the namespace; this script adds the ownership
#     label openshell.ai/installer=odh-dashboard that a rerun over existing
#     state requires
#
# Flags: --dry-run prints every cluster-changing command; --yes skips the
# interactive confirmation.

set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib.sh"

PYTHON_BIN="${PYTHON_BIN:-python3}"
ADOPT=0

usage() {
    cat <<'EOF'
Usage: 30-install.sh [-h | --help] [--dry-run] [--yes] [--adopt-existing]

Installs OpenShell: namespace + ownership label, network manifests
(EgressFirewall, gateway-ingress NetworkPolicy), ingress CA ConfigMap, then
installer/install.py --check, --preflight and the install itself.

Inputs : cluster.env; $WORK_DIR/$NAMESPACE/config.json (from
         20-render-config.sh); oc logged in; helm + kubectl on PATH.
Changes: the cluster (namespace, network policies, CA ConfigMap, both Helm
         releases). --dry-run only prints the commands.
Manual : render the config first (bash scripts/20-render-config.sh).
         The installer prints the gateway and dashboard URLs when done.
EOF
}

# shellcheck disable=SC2034  # DRY_RUN/ASSUME_YES are read by lib.sh
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h | --help) usage; exit 0 ;;
        --dry-run) DRY_RUN=1 ;;
        --yes) ASSUME_YES=1 ;;
        --adopt-existing) ADOPT=1 ;;
        *) printf 'ERROR: unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

lib::load_env
lib::require_vars NAMESPACE APPS_DOMAIN KEYCLOAK_URL KEYCLOAK_REALM

config="$(lib::env_path "${WORK_DIR:?WORK_DIR empty}/$NAMESPACE/config.json")"
if [ ! -f "$config" ]; then
    lib::action_required \
        "No rendered config at: $config" \
        "Render it first (offline): bash scripts/20-render-config.sh" \
        "Re-run this script afterwards."
    exit 1
fi
if ! command -v helm >/dev/null 2>&1 || ! command -v kubectl >/dev/null 2>&1; then
    lib::action_required "helm and kubectl must be on PATH for the installer (see PREREQUISITES.md)."
    exit 1
fi

lib::info "This creates/changes: namespace $NAMESPACE (+ label openshell.ai/installer=odh-dashboard),"
lib::info "EgressFirewall, NetworkPolicy openshell-gateway-ingress, ConfigMap openshell-ingress-ca,"
lib::info "and the Helm releases openshell + openshell-dashboard (installer/install.py)."
lib::confirm_change

# --- namespace with installer ownership label -----------------------------------
if ! oc get namespace "$NAMESPACE" >/dev/null 2>&1; then
    lib::run oc create namespace "$NAMESPACE"
fi
# The installer labels namespaces it creates; a rerun over existing state
# needs this label (or --adopt-existing).
lib::run oc label namespace "$NAMESPACE" openshell.ai/installer=odh-dashboard --overwrite

# --- network manifests, placeholders filled from cluster.env ---------------------
tmp_ef="$(mktemp "${TMPDIR:-/tmp}/egressfirewall.XXXXXX")"
tmp_np="$(mktemp "${TMPDIR:-/tmp}/networkpolicy.XXXXXX")"
trap 'rm -f "$tmp_ef" "$tmp_np"' EXIT

maas_host="$(lib::host_of "${MAAS_URL:-}")"
kc_host="$(lib::host_of "$KEYCLOAK_URL")"
if [ -z "$maas_host" ]; then
    maas_host="maas.invalid"
    lib::warn "MAAS_URL empty: the EgressFirewall MaaS allow rule gets a non-resolving placeholder host."
fi
sed -e "s#namespace: openshell-test#namespace: $NAMESPACE#" \
    -e "s#dnsName: maas\.apps\.example\.com#dnsName: $maas_host#" \
    -e "s#dnsName: keycloak\.apps\.example\.com#dnsName: $kc_host#" \
    "$REPO_DIR/network/egressfirewall.yaml" >"$tmp_ef"
sed -e "s#namespace: openshell-test#namespace: $NAMESPACE#" \
    "$REPO_DIR/network/networkpolicy-gateway-ingress.yaml" >"$tmp_np"

# Must exist before the chart install: the final EgressFirewall deny also
# blocks the kube API, so the 6443 allow has to be in place before the
# certgen hook Job runs.
lib::run oc apply -f "$tmp_ef"
lib::run oc apply -f "$tmp_np"

# --- ingress CA ConfigMap (public certificates only) -----------------------------
if [ "$DRY_RUN" = 1 ]; then
    lib::run bash "$REPO_DIR/config/ingress-ca-configmap.sh" --namespace "$NAMESPACE" --dry-run
else
    lib::run bash "$REPO_DIR/config/ingress-ca-configmap.sh" --namespace "$NAMESPACE"
fi

# --- installer: --check, --preflight, install -------------------------------------
install_cmd=("$PYTHON_BIN" "$REPO_DIR/installer/install.py" --config "$config" --namespace "$NAMESPACE")
if [ "$ADOPT" = 1 ]; then install_cmd+=(--adopt-existing); fi

lib::info "Step 1/3: --check (offline chart render, no cluster access)"
lib::run "${install_cmd[@]}" --check --apps-domain "$APPS_DOMAIN"

lib::info "Step 2/3: --preflight (read-only cluster checks)"
lib::run "${install_cmd[@]}" --preflight

lib::info "Step 3/3: install"
lib::run "${install_cmd[@]}"

lib::info "Install finished. The installer printed the gateway and dashboard URLs."
lib::info "Next: bash scripts/35-cli-login.sh (browser sign-in), then 40-maas-provider.sh (optional) and 50-validate.sh"
