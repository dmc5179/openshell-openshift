# shellcheck shell=bash
# lib.sh — shared helpers for the numbered OpenShell deploy scripts.
#
# Sourced by the scripts in this directory; never run directly. It provides:
#   - cluster.env loading (CLUSTER_ENV, default ./cluster.env) with a clear
#     error when the file is missing
#   - lib::require_vars: fail with one message naming every missing variable
#   - target banner + confirmation helpers (print `oc whoami --show-server`
#     and the namespace before any cluster change; require --yes or an
#     interactive "yes")
#   - lib::run: executes a command, or prints it verbatim under --dry-run
#   - log helpers and the boxed ACTION REQUIRED message for manual steps
#
# Conventions:
#   - Relative paths in cluster.env resolve against the directory that holds
#     cluster.env (lib::env_path).
#   - DRY_RUN=1 / ASSUME_YES=1 are set by each script's flag parsing before
#     the helpers are used.

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
DRY_RUN="${DRY_RUN:-0}"
ASSUME_YES="${ASSUME_YES:-0}"
ENV_DIR=""

lib::info() { printf '==> %s\n' "$*"; }
lib::warn() { printf 'WARNING: %s\n' "$*" >&2; }
lib::die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Boxed "ACTION REQUIRED:" message for a manual step. Arguments: message
# lines (multi-line arguments are split and each line gets the box prefix).
lib::action_required() {
    {
        echo '+--------------------------------------------------------------'
        echo '| ACTION REQUIRED:'
        local arg line
        for arg in "$@"; do
            while IFS= read -r line; do
                printf '| %s\n' "$line"
            done <<<"$arg"
        done
        echo '+--------------------------------------------------------------'
    } >&2
}

# Load ${CLUSTER_ENV:-./cluster.env} into the environment.
lib::load_env() {
    CLUSTER_ENV="${CLUSTER_ENV:-$REPO_DIR/cluster.env}"
    if [ ! -f "$CLUSTER_ENV" ]; then
        lib::action_required \
            "No cluster.env found (looked at: $CLUSTER_ENV)." \
            "Copy the template and fill it in:" \
            "  cp $REPO_DIR/cluster.env.example $REPO_DIR/cluster.env" \
            "Then edit cluster.env for this cluster, or point CLUSTER_ENV at" \
            "the file you want to use."
        exit 1
    fi
    ENV_DIR="$(cd -- "$(dirname -- "$CLUSTER_ENV")" && pwd)"

    set -a
    # shellcheck disable=SC1090
    . "$CLUSTER_ENV"
    set +a
    cd -- "$REPO_DIR" || lib::die "cannot cd into $REPO_DIR"
    lib::info "cluster.env: $CLUSTER_ENV"

    # OpenShell CLI defaults for every script: target this namespace's
    # gateway, and trust the CA bundle 35-cli-login.sh wrote (system CAs +
    # ingress CA) so CLI token refresh can reach Keycloak.
    if [ -n "${NAMESPACE:-}" ]; then
        export OPENSHELL_GATEWAY="${OPENSHELL_GATEWAY:-$NAMESPACE}"
        local bundle
        bundle="$(lib::env_path "${WORK_DIR:-./work}")/$NAMESPACE/cli-ca-bundle.pem"
        if [ -z "${SSL_CERT_FILE:-}" ] && [ -r "$bundle" ]; then
            export SSL_CERT_FILE="$bundle"
        fi
    fi
}

# Resolve a path from cluster.env: absolute stays, relative is against the
# directory that holds cluster.env. Collapses "/./" segments.
lib::env_path() {
    local p="$1"
    case "$p" in
        /*) ;;
        "") printf '%s\n' "" ;;
        *) p="$ENV_DIR/$p" ;;
    esac
    printf '%s\n' "$p" | sed -e 's#/\./#/#g'
}

# Fail with one clear message naming every missing variable.
# Usage: lib::require_vars VARNAME [VARNAME ...]
lib::require_vars() {
    local -a missing=()
    local var
    for var in "$@"; do
        if [ -z "${!var:-}" ]; then
            missing+=("  - $var")
        fi
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        lib::action_required \
            "cluster.env is missing required variables (empty counts as missing):" \
            "${missing[@]}" \
            "Set them in $CLUSTER_ENV (see $REPO_DIR/cluster.env.example)."
        exit 1
    fi
}

# Print the cluster target: server + namespace. Fails when oc is not logged in.
lib::target_banner() {
    local server
    server="$(oc whoami --show-server 2>/dev/null)" ||
        lib::die "oc is not logged in. Run 'oc login' against the target cluster first."
    lib::info "cluster server : $server"
    lib::info "namespace      : ${NAMESPACE:-<unset>}"
}

# Gate for cluster-changing work: always prints the target banner; with
# neither --yes nor --dry-run it demands an interactive "yes".
lib::confirm_change() {
    lib::target_banner
    [ "$ASSUME_YES" = 1 ] && return 0
    [ "$DRY_RUN" = 1 ] && return 0
    local reply
    read -r -p "Continue? Type 'yes' to continue: " reply
    [ "$reply" = "yes" ] || lib::die "aborted by user"
}

# Run a command, or print it verbatim when --dry-run is set.
lib::run() {
    if [ "$DRY_RUN" = 1 ]; then
        printf '[dry-run]'
        printf ' %q' "$@"
        printf '\n'
    else
        "$@"
    fi
}

# Host part of an https:// URL (scheme, userinfo, path and query stripped).
lib::host_of() {
    printf '%s\n' "$1" | sed -E 's#^[A-Za-z][A-Za-z0-9+.-]*://##; s#^[^@/]*@##; s#[/?].*$##'
}

# Chart version comparison: lib::version_ge 0.1.7 0.1.7 -> true
lib::version_ge() {
    [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$2" ]
}
