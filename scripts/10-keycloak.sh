#!/usr/bin/env bash
# 10-keycloak.sh — configure the OpenShell OIDC objects in a Red Hat build of
# Keycloak realm, by wrapping keycloak/configure-openshell-clients.sh.
#
# Purpose: create/reconcile the realm roles (openshell-admin/openshell-user),
# groups (openshell-admins/openshell-users), clients (openshell-api-<ns>,
# openshell-dashboard-<ns>, openshell-cli-<ns>) and audience mappers that the
# installer's oidc block requires, and fetch the dashboard client secret.
#
# Inputs: cluster.env (KEYCLOAK_URL, KEYCLOAK_REALM, KEYCLOAK_ADMIN_USER,
# KEYCLOAK_ADMIN_PASSWORD_FILE, NAMESPACE, APPS_DOMAIN; optional
# OIDC_CA_FILE, KEYCLOAK_ADMIN_REALM). Needs kcadm.sh on PATH (or KCADM).
# Changes: the Keycloak realm (external system); with --import-realm also a
# KeycloakRealmImport CR in the cluster.
# Manual steps:
#   - the Keycloak admin password file must exist (script stops otherwise)
#   - the script does NOT create users: afterwards, create your users in
#     Keycloak and add them to openshell-admins / openshell-users
#   - (optional, --import-realm) a brand-new realm can be imported instead;
#     delete the KeycloakRealmImport CR once it reports Done=true
#
# Output: $WORK_DIR/$NAMESPACE/secrets/dashboard-client-secret.txt (mode 0600)
# — the input for 20-render-config.sh.

set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib.sh"

IMPORT_NS=""

usage() {
    cat <<'EOF'
Usage: 10-keycloak.sh [-h | --help] [--dry-run] [--yes] [--import-realm KEYCLOAK_NS]

Creates or updates the OpenShell OIDC objects (roles, groups, clients,
mappers) in the Red Hat build of Keycloak realm from cluster.env, and fetches
the dashboard client secret. Wraps keycloak/configure-openshell-clients.sh.

Inputs : cluster.env; kcadm.sh on PATH; KEYCLOAK_ADMIN_PASSWORD_FILE
         (mode 0600 file with the admin password).
Changes: the Keycloak realm; with --import-realm also a
         KeycloakRealmImport CR (oc apply -n KEYCLOAK_NS).
Manual : 1) create the admin password file if missing;
         2) after this script: create users and add them to the groups
            openshell-admins / openshell-users (not done by scripts);
         3) with --import-realm: delete the import CR once Done=true.
Output : $WORK_DIR/$NAMESPACE/secrets/dashboard-client-secret.txt (0600).
EOF
}

# shellcheck disable=SC2034  # DRY_RUN/ASSUME_YES are read by lib.sh
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h | --help) usage; exit 0 ;;
        --dry-run) DRY_RUN=1 ;;
        --yes) ASSUME_YES=1 ;;
        --import-realm)
            [ "$#" -ge 2 ] || { printf 'ERROR: --import-realm needs the Keycloak CR namespace\n' >&2; exit 2; }
            IMPORT_NS="$2"; shift ;;
        *) printf 'ERROR: unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

lib::load_env
lib::require_vars NAMESPACE APPS_DOMAIN KEYCLOAK_URL KEYCLOAK_REALM KEYCLOAK_ADMIN_USER KEYCLOAK_ADMIN_PASSWORD_FILE

# --- manual step: Keycloak admin password file -------------------------------
kc_pw_file="$(lib::env_path "$KEYCLOAK_ADMIN_PASSWORD_FILE")"
if [ ! -s "$kc_pw_file" ]; then
    lib::action_required \
        "The Keycloak admin password file is missing or empty: $kc_pw_file" \
        "Create it (mode 0600, password on the first line, nothing else):" \
        "  umask 077 && printf '%s\\n' '<admin-password>' > $KEYCLOAK_ADMIN_PASSWORD_FILE" \
        "Set KEYCLOAK_ADMIN_PASSWORD_FILE in cluster.env if the path differs."
    exit 1
fi

if ! command -v kcadm.sh >/dev/null 2>&1 && [ -z "${KCADM:-}" ]; then
    lib::action_required \
        "kcadm.sh (Red Hat build of Keycloak admin CLI) not found on PATH." \
        "Install the RHBK admin CLI, or point KCADM at the binary:" \
        "  KCADM=/path/to/kcadm.sh bash scripts/10-keycloak.sh --yes"
    exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
    lib::action_required "python3 is required by keycloak/configure-openshell-clients.sh (JSON parsing)."
    exit 1
fi

work_ns="${WORK_DIR:?WORK_DIR empty}/$NAMESPACE"
work_ns="$(lib::env_path "$work_ns")"
mkdir -p "$work_ns/secrets"
chmod 700 "$work_ns" "$work_ns/secrets"

lib::info "Keycloak URL : $KEYCLOAK_URL (realm: $KEYCLOAK_REALM)"
lib::info "This changes the Keycloak realm: roles, groups, clients, mappers."
lib::confirm_change

# --- optional: realm import for a brand-new realm -----------------------------
if [ -n "$IMPORT_NS" ]; then
    if [ "$KEYCLOAK_REALM" != "openshell" ]; then
        lib::warn "keycloak/realm-import.yaml imports realm 'openshell' but KEYCLOAK_REALM is '$KEYCLOAK_REALM'; edit the file first."
    fi
    lib::info "Applying KeycloakRealmImport to namespace $IMPORT_NS ..."
    lib::run oc apply -n "$IMPORT_NS" -f "$REPO_DIR/keycloak/realm-import.yaml"
    lib::info "Watch: oc -n $IMPORT_NS get keycloakrealmimports/openshell-realm-import -o go-template='{{range .status.conditions}}CONDITION: {{.type}} STATUS: {{.status}} {{.message}}{{\"\\n\"}}{{end}}'"
    lib::action_required \
        "When the import reports Done=true and HasErrors=false, delete the CR:" \
        "  oc -n $IMPORT_NS delete keycloakrealmimport openshell-realm-import" \
        "The CR is one-shot: later changes go through this script again."
fi

# --- wrap configure-openshell-clients.sh --------------------------------------
# It writes secrets/dashboard-client-secret.txt relative to the CWD, so run it
# from the work directory.
kc_cacert="$(lib::env_path "${OIDC_CA_FILE:-}")"
wrapper_env=(
    env
    "KC_URL=$KEYCLOAK_URL"
    "KC_REALM=$KEYCLOAK_REALM"
    "OPENSHELL_NAMESPACE=$NAMESPACE"
    "CONSOLE_HOST=console.${APPS_DOMAIN}"
    "KC_ADMIN_USER=$KEYCLOAK_ADMIN_USER"
    "KC_ADMIN_PASSWORD_FILE=$kc_pw_file"
    "KC_ADMIN_REALM=${KEYCLOAK_ADMIN_REALM:-master}"
)
if [ -n "$kc_cacert" ]; then wrapper_env+=("KC_CACERT=$kc_cacert"); fi
(cd -- "$work_ns" && lib::run "${wrapper_env[@]}" bash "$REPO_DIR/keycloak/configure-openshell-clients.sh")

if [ "${DRY_RUN:-0}" != 1 ]; then
    [ -s "$work_ns/secrets/dashboard-client-secret.txt" ] ||
        lib::die "expected $work_ns/secrets/dashboard-client-secret.txt after the Keycloak step, but it is missing or empty"
fi
lib::info "Dashboard client secret: $work_ns/secrets/dashboard-client-secret.txt (never echoed)."

# --- manual step: users and groups --------------------------------------------
lib::action_required \
    "Now create your users in Keycloak yourself (this script does not create users):" \
    "  - add admin users to the group openshell-admins," \
    "  - add regular users to the group openshell-users," \
    "  - direct access grants are off on the CLI client, so at least one user" \
    "    needs one of the roles for the browser login in step 50." \
    "Then continue with: bash scripts/20-render-config.sh"
