#!/usr/bin/env bash
# 90-teardown.sh — remove the OpenShell install from $NAMESPACE, following
# docs/teardown.md. Wraps nothing destructive beyond oc/helm one-liners.
#
# Order (docs/teardown.md):
#   1. best-effort CLI cleanup (sandboxes, gateway registration)
#   2. helm uninstall of both releases (always -n "$NAMESPACE")
#   3. ClusterRole/ClusterRoleBinding openshell-node-reader-<namespace> —
#      deleted by EXACT NAME only, never a label selector (other teams on a
#      shared cluster may run identically-named reader roles)
#   4. certgen hook leftovers, hook key material + KEK, installer objects
#   5. CA ConfigMaps (openshell-ingress-ca and openshell-additional-ca-*)
#   6. PVCs and Sandbox CRs (listed first, deleted by name), network policy
#      and EgressFirewall
#   7. namespace delete
#   8. validate.py leftovers + node-reader final check
#
# Inputs: cluster.env (NAMESPACE); oc logged in; helm; validate.py.
# Changes: everything listed above — this is destructive (sandbox workspace
# data and the KEK-encrypted gateway database become unrecoverable).
# Manual steps:
#   - external objects are NOT touched: the PostgreSQL database/credentials
#     and the Keycloak realm objects (clients, roles, groups) follow the
#     customer's decommission policy
#   - confirm the KEK warning before answering yes

set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib.sh"

PYTHON_BIN="${PYTHON_BIN:-python3}"

usage() {
    cat <<'EOF'
Usage: 90-teardown.sh [-h | --help] [--dry-run] [--yes]

Tears the OpenShell install down in $NAMESPACE: helm uninstall of both
releases (with -n), cluster-scoped objects by exact name only
(openshell-node-reader-<namespace>), namespaced leftovers, namespace delete,
then validate.py leftovers as the final check.

Inputs : cluster.env; oc logged in; helm on PATH.
Changes: destructive — removes the Helm releases, key material (including the
         KEK: stored provider credentials become undecryptable), PVCs
         (workspace data), Sandbox CRs, the network manifests and the
         namespace. --dry-run only prints the commands.
Manual : PostgreSQL database/credentials and Keycloak realm objects are
         external and must be decommissioned separately.
EOF
}

# shellcheck disable=SC2034  # DRY_RUN/ASSUME_YES are read by lib.sh
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h | --help) usage; exit 0 ;;
        --dry-run) DRY_RUN=1 ;;
        --yes) ASSUME_YES=1 ;;
        *) printf 'ERROR: unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

lib::load_env
lib::require_vars NAMESPACE

lib::info "TEARDOWN of namespace: $NAMESPACE"
lib::info "This deletes the Helm releases, all key material (KEK included), PVCs (workspace data),"
lib::info "Sandbox CRs, the network manifests and the namespace itself. This cannot be undone:"
lib::info "stored provider credentials (e.g. MaaS keys) become permanently undecryptable once the"
lib::info "KEK openshell-credential-storage-key-encryption-key is gone — back it up with the database"
lib::info "first if that data must survive."
lib::confirm_change

# --- 1. best-effort CLI cleanup (gateway may already be down) -------------------
if command -v openshell >/dev/null 2>&1; then
    lib::info "Step 1: best-effort CLI cleanup (sandbox CRs and gateway registration)"
    if [ "$DRY_RUN" = 1 ]; then
        lib::run openshell gateway remove "$NAMESPACE"
    else
        openshell gateway remove "$NAMESPACE" 2>/dev/null ||
            lib::warn "CLI could not deregister (gateway already down?) — continuing"
    fi
else
    lib::warn "openshell CLI not found: skipping CLI sandbox cleanup; leftover Sandbox CRs are removed below."
fi

# --- 2. helm uninstall (always namespaced) ---------------------------------------
lib::info "Step 2: helm uninstall (namespaced)"
for release in openshell-dashboard openshell; do
    if [ "$DRY_RUN" = 1 ]; then
        lib::run helm uninstall "$release" -n "$NAMESPACE"
    elif helm status "$release" -n "$NAMESPACE" >/dev/null 2>&1; then
        lib::run helm uninstall "$release" -n "$NAMESPACE"
    else
        lib::info "helm release $release not present in $NAMESPACE"
    fi
done

# --- 3. cluster-scoped objects: EXACT NAME ONLY, never a label selector ----------
lib::info "Step 3: cluster-scoped RBAC by exact name"
lib::run oc delete clusterrole,clusterrolebinding "openshell-node-reader-$NAMESPACE" --ignore-not-found

# --- 4. certgen hook leftovers, key material, installer objects -------------------
lib::info "Step 4: certgen leftovers, key material (KEK), installer objects"
lib::run oc -n "$NAMESPACE" delete serviceaccount openshell-certgen \
    role openshell-certgen rolebinding openshell-certgen --ignore-not-found
lib::run oc -n "$NAMESPACE" delete secret openshell-server-tls openshell-client-tls openshell-jwt-keys \
    openshell-credential-storage-key-encryption-key --ignore-not-found
lib::run oc -n "$NAMESPACE" delete configmap openshell-installer openshell-oidc-ca --ignore-not-found
lib::run oc -n "$NAMESPACE" delete secret openshell-gateway-db openshell-dashboard-oidc --ignore-not-found

# --- 5. CA ConfigMaps (listed, then deleted by name) ------------------------------
lib::info "Step 5: CA ConfigMaps"
lib::run oc -n "$NAMESPACE" delete configmap openshell-ingress-ca --ignore-not-found
# No label selectors for deletes: list, then delete each by name.
while IFS= read -r cm; do
    [ -n "$cm" ] || continue
    lib::run oc -n "$NAMESPACE" delete "$cm" --ignore-not-found
done < <(oc -n "$NAMESPACE" get configmaps -o name 2>/dev/null | grep '^configmap/openshell-additional-ca-' || true)

# --- 6. PVCs (by name), Sandbox CRs, network manifests ----------------------------
# Workspace PVCs carry agents.x-k8s.io/sandbox-name-hash (not openshell.ai/managed-by);
# list by that label, delete each PVC by name (no selector deletes).
while IFS= read -r pvc; do
    [ -n "$pvc" ] || continue
    lib::run oc -n "$NAMESPACE" delete "$pvc" --ignore-not-found
done < <(oc -n "$NAMESPACE" get pvc -l agents.x-k8s.io/sandbox-name-hash -o name 2>/dev/null || true)
lib::run oc -n "$NAMESPACE" delete sandboxes.agents.x-k8s.io --all --ignore-not-found
lib::run oc -n "$NAMESPACE" delete networkpolicy openshell-gateway-ingress --ignore-not-found
lib::run oc -n "$NAMESPACE" delete egressfirewall default --ignore-not-found

# --- 7. namespace ------------------------------------------------------------------
lib::info "Step 7: namespace"
lib::run oc delete namespace "$NAMESPACE"

# --- 8. final check: validate.py leftovers + node-reader pair ----------------------
lib::info "Step 8: leftover check"
if command -v python3 >/dev/null 2>&1; then
    lib::run "$PYTHON_BIN" "$REPO_DIR/validate/validate.py" leftovers --namespace "$NAMESPACE"
fi
if [ "$DRY_RUN" = 1 ]; then
    lib::run oc get clusterrole,clusterrolebinding "openshell-node-reader-$NAMESPACE"
else
    if oc get clusterrole,clusterrolebinding "openshell-node-reader-$NAMESPACE" >/dev/null 2>&1; then
        lib::warn "clusterrole/clusterrolebinding openshell-node-reader-$NAMESPACE still present — delete it manually."
    else
        lib::info "node-reader pair gone"
    fi
fi

lib::action_required \
    "External objects are not touched by this script — decommission them separately:" \
    "  - the PostgreSQL database and credentials behind the gateway DB secret;" \
    "  - the Keycloak realm objects (clients openshell-api-<ns>, openshell-dashboard-<ns>," \
    "    openshell-cli-<ns>, roles, groups) per your decommission policy;" \
    "  - the local work directory with the client secret and DB URI: $(lib::env_path "${WORK_DIR:-./work}")"
lib::info "Teardown finished."
