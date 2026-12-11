#!/usr/bin/env bash
# 20-render-config.sh — render the installer config + values overlays into the
# gitignored work directory. Offline: this touches no cluster.
#
# Purpose: start from the checked-in installer config for IMAGE_SET
# (config/interim-odh.json or config/rhoai-3.6.json), fill in namespace,
# Keycloak issuer, client ids, audience, database mode and the values
# overlays, and copy the required secret files next to the rendered config
# (paths inside the config resolve relative to it).
#
# Inputs: cluster.env; the dashboard client secret from 10-keycloak.sh (or
# DASHBOARD_CLIENT_SECRET_FILE); OIDC_CA_FILE when set; DB_URI_FILE when
# DB_MODE=postgresql.
# Changes: files under $WORK_DIR only. Nothing on any cluster.
# Manual steps (script stops when a file is missing):
#   - dashboard client secret  (from 10-keycloak.sh)
#   - ingress CA file          (when OIDC_CA_FILE is set)
#   - PostgreSQL URI file      (when DB_MODE=postgresql)
#   Pass --dry-run-secrets-ok to continue with dummy placeholder files
#   instead (for offline syntax checks only — never install with them).
#
# Output: $WORK_DIR/$NAMESPACE/{config.json,secrets/,values/}

set -euo pipefail
umask 077
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib.sh"

SECRETS_OK=0

usage() {
    cat <<'EOF'
Usage: 20-render-config.sh [-h | --help] [--dry-run] [--dry-run-secrets-ok]

Renders $WORK_DIR/$NAMESPACE/config.json from config/<IMAGE_SET>.json plus
the values overlays, and copies the required secret files beside it.
Fully offline: no cluster access, no helm, no Keycloak calls.

Inputs : cluster.env; dashboard client secret (from 10-keycloak.sh);
         OIDC_CA_FILE when set; DB_URI_FILE when DB_MODE=postgresql.
Changes: files under $WORK_DIR only.
Manual : stops with ACTION REQUIRED when a secret file is missing.
         --dry-run-secrets-ok continues with dummy placeholder files
         (offline checks only; 30-install.sh will refuse to use them).

Output : $WORK_DIR/$NAMESPACE/{config.json,secrets/,values/}
EOF
}

# shellcheck disable=SC2034  # DRY_RUN/ASSUME_YES are read by lib.sh
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h | --help) usage; exit 0 ;;
        --dry-run) DRY_RUN=1 ;;
        --dry-run-secrets-ok) SECRETS_OK=1 ;;
        --yes) ASSUME_YES=1 ;;
        *) printf 'ERROR: unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

lib::load_env
lib::require_vars NAMESPACE KEYCLOAK_URL KEYCLOAK_REALM IMAGE_SET DB_MODE

# --- resolve paths -------------------------------------------------------------
work_ns="$(lib::env_path "${WORK_DIR:?WORK_DIR empty}/$NAMESPACE")"
src_config="$REPO_DIR/config/${IMAGE_SET}.json"

# Copy a secret file into the work dir; stop with ACTION REQUIRED when the
# source is missing (or write a dummy with --dry-run-secrets-ok).
# Usage: copy_secret <name> <source-path-or-empty> <work-relative-dest>
copy_secret() {
    local name="$1" src="$2" dst="$3"
    if [ -n "$src" ] && [ -f "$src" ] && [ -s "$src" ]; then
        if [ -e "$dst" ] && [ "$src" -ef "$dst" ]; then
            chmod 600 "$dst"
            lib::info "secret $name: already in place ($dst)"
            return 0
        fi
        cp -- "$src" "$dst"
        chmod 600 "$dst"
        lib::info "secret $name: copied from $src"
        return 0
    fi
    if [ "$SECRETS_OK" = 1 ]; then
        printf 'REPLACE-ME: dummy placeholder written by --dry-run-secrets-ok; never install with this.\n' >"$dst"
        chmod 600 "$dst"
        lib::warn "secret $name: DUMMY placeholder written to $dst (offline check only)"
        return 0
    fi
    local how
    case "$name" in
        dashboard-client-secret)
            how="Run bash scripts/10-keycloak.sh first, or save the dashboard client secret
(Keycloak -> Clients -> openshell-dashboard-$NAMESPACE -> Credentials) mode 0600 to:
  $src"
            ;;
        ingress-ca)
            how="Export the cluster ingress CA (it signs the Keycloak route):
  oc -n openshift-config-managed get configmap default-ingress-cert \\
    -o jsonpath='{.data.ca-bundle\\.crt}' > $src
Or set OIDC_CA_FILE= in cluster.env if Keycloak uses a publicly trusted certificate."
            ;;
        gateway-db-uri)
            how="Create the PostgreSQL URI file (mode 0600, one line):
  umask 077 && printf '%s\\n' 'postgresql://user:password@host:5432/db?sslmode=verify-full' > $src
Or set DB_MODE=sqlite in cluster.env for an evaluation install."
            ;;
    esac
    lib::action_required \
        "Required secret file is missing: $name ($src)" \
        "$how"
    exit 1
}

# --- sanity checks --------------------------------------------------------------
if [ "$DB_MODE" != "sqlite" ] && [ "$DB_MODE" != "postgresql" ]; then
    lib::die "DB_MODE must be sqlite or postgresql (got: $DB_MODE)"
fi
case "${RUNTIME_CLASS:-}" in
    "" | openshell-kata | openshell-kata-remote) ;;
    *) lib::die "RUNTIME_CLASS must be empty, openshell-kata or openshell-kata-remote (got: $RUNTIME_CLASS)" ;;
esac
if [ ! -f "$src_config" ]; then
    lib::die "unknown IMAGE_SET: $IMAGE_SET (no config/$IMAGE_SET.json)"
fi

gw_version="$(jq -r '.gateway.version' "$src_config")"
runtime_overlay=""
case "${RUNTIME_CLASS:-}" in
    openshell-kata) runtime_overlay="values/kata.yaml" ;;
    openshell-kata-remote) runtime_overlay="values/kata-remote.yaml" ;;
esac
# supervisor.network.additionalCaConfigMapName needs gateway chart >= 0.1.7;
# the installer rejects the value on older charts (e.g. rhoai-3.6 = 0.1.3).
ca_overlay=""
if lib::version_ge "$gw_version" "0.1.7"; then
    ca_overlay="values/ingress-ca.yaml"
else
    lib::warn "gateway chart $gw_version (< 0.1.7) cannot take the ingress-CA overlay; supervisors will not trust the cluster ingress CA via supervisor.network.additionalCaConfigMapName."
fi

# --- build values overlay list ---------------------------------------------------
values_json="$(jq -cn --arg rt "$runtime_overlay" --arg ca "$ca_overlay" \
    '[$rt, $ca] | map(select(. != ""))')"

# --- render ----------------------------------------------------------------------
mkdir -p "$work_ns/secrets" "$work_ns/values"
chmod 700 "$work_ns" "$work_ns/secrets" "$work_ns/values"

dashboard_secret_src="${DASHBOARD_CLIENT_SECRET_FILE:-}"
if [ -n "$dashboard_secret_src" ]; then
    dashboard_secret_src="$(lib::env_path "$dashboard_secret_src")"
else
    dashboard_secret_src="$work_ns/secrets/dashboard-client-secret.txt"
fi
oidc_ca_src="$(lib::env_path "${OIDC_CA_FILE:-}")"
db_uri_src="$(lib::env_path "${DB_URI_FILE:-}")"

copy_secret dashboard-client-secret "$dashboard_secret_src" "$work_ns/secrets/dashboard-client-secret.txt"
if [ -n "$oidc_ca_src" ]; then
    copy_secret ingress-ca "$oidc_ca_src" "$work_ns/secrets/ingress-ca.crt"
fi
if [ "$DB_MODE" = "postgresql" ]; then
    copy_secret gateway-db-uri "$db_uri_src" "$work_ns/secrets/gateway-db-uri.txt"
fi

for overlay in "$runtime_overlay" "$ca_overlay"; do
    [ -n "$overlay" ] || continue
    cp -- "$REPO_DIR/config/values/${overlay#values/}" "$work_ns/$overlay"
done

jq \
    --arg ns "$NAMESPACE" \
    --arg issuer "${KEYCLOAK_URL%/}/realms/$KEYCLOAK_REALM" \
    --arg client "openshell-dashboard-$NAMESPACE" \
    --arg audience "openshell-api-$NAMESPACE" \
    --arg dbmode "$DB_MODE" \
    --arg ca "$oidc_ca_src" \
    --argjson values "$values_json" \
    '
    .namespace = $ns
    | .oidc.issuer = $issuer
    | .oidc.client_id = $client
    | .oidc.audience = $audience
    | .oidc.client_secret_file = "secrets/dashboard-client-secret.txt"
    | (if $ca == "" then del(.oidc.ca_file) else .oidc.ca_file = "secrets/ingress-ca.crt" end)
    | .gateway.database.mode = $dbmode
    | (if $dbmode == "postgresql" then .gateway.database.uri_file = "secrets/gateway-db-uri.txt" else del(.gateway.database.uri_file) end)
    | .gateway.values_files = $values
    ' "$src_config" >"$work_ns/config.json"

lib::info "rendered config : $work_ns/config.json"
lib::info "values overlays : $values_json"
lib::info "database        : $DB_MODE"
lib::info "runtime class   : ${RUNTIME_CLASS:-runc (default)}"
lib::info "OIDC issuer     : ${KEYCLOAK_URL%/}/realms/$KEYCLOAK_REALM"
lib::info "Next: bash scripts/30-install.sh  (installs into the cluster)"
