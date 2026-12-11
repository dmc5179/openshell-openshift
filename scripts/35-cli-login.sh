#!/usr/bin/env bash
# 35-cli-login.sh — register the OpenShell CLI with the new gateway and sign in.
#
# Purpose: build the CA bundle the CLI needs (system CAs + the ingress CA that
# signs the gateway and Keycloak routes), then run `openshell gateway add`
# with the issuer, CLI client id and audience that 20-render-config.sh used.
# The CLI opens a browser for the Keycloak sign-in — that part is manual.
#
# Inputs: cluster.env (NAMESPACE, KEYCLOAK_URL, KEYCLOAK_REALM, OIDC_CA_FILE,
# OPENSHELL_CLI, WORK_DIR); oc logged in (to read the gateway Route host).
# Changes: none on the cluster; writes the CLI's gateway config under
# ~/.config/openshell/ and the CA bundle under $WORK_DIR/$NAMESPACE/.

set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib.sh"

PRINT_URL=0

usage() {
    cat <<'EOF'
Usage: 35-cli-login.sh [-h | --help] [--print-url]

Registers the OpenShell CLI with the gateway in $NAMESPACE and signs you in
through Keycloak in a browser. Run it after 30-install.sh, as each person who
will use the CLI. Step 40 (model provider) needs an admin login from here.

Inputs : cluster.env; oc logged in; OpenShell CLI (OPENSHELL_CLI).
Changes: local only — the CLI gateway config and a CA bundle file.
Manual : sign in in the browser as a Keycloak user in openshell-admins or
         openshell-users. The CLI waits about 120 s for the sign-in.
         If your browser already holds another Keycloak session, the CLI
         may reuse it: use --print-url and open the URL (with
         &prompt=login added) in a private window instead.
Later  : before other CLI commands in a new shell, export the
         SSL_CERT_FILE this script prints, so token refresh can reach
         Keycloak. Re-run with `openshell gateway login <namespace>` when the
         token expires.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h | --help) usage; exit 0 ;;
        --print-url) PRINT_URL=1 ;;
        *) printf 'ERROR: unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

lib::load_env
lib::require_vars NAMESPACE KEYCLOAK_URL KEYCLOAK_REALM WORK_DIR

CLI="${OPENSHELL_CLI:-openshell}"
command -v "$CLI" >/dev/null 2>&1 || lib::die "OpenShell CLI not found: $CLI (set OPENSHELL_CLI)"
command -v oc >/dev/null 2>&1 || lib::die "oc not found"

host="$(oc get route openshell -n "$NAMESPACE" -o jsonpath='{.spec.host}' 2>/dev/null || true)"
[ -n "$host" ] || lib::die "no Route 'openshell' in namespace $NAMESPACE — run 30-install.sh first"
gateway_url="https://$host"

issuer="${KEYCLOAK_URL%/}/realms/$KEYCLOAK_REALM"
cli_client="${CLI_CLIENT_ID:-openshell-cli-$NAMESPACE}"
audience="openshell-api-$NAMESPACE"

# CA bundle: system trust plus the private ingress CA (when one is used).
work="$(lib::env_path "$WORK_DIR")/$NAMESPACE"
mkdir -p "$work"
bundle="$work/cli-ca-bundle.pem"
system_bundle=""
for p in /etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem /etc/ssl/certs/ca-certificates.crt /etc/ssl/cert.pem; do
    [ -r "$p" ] && { system_bundle="$p"; break; }
done
if [ -n "${OIDC_CA_FILE:-}" ]; then
    ca="$(lib::env_path "$OIDC_CA_FILE")"
    [ -r "$ca" ] || { lib::action_required "Ingress CA file not found: $ca" \
        "Export it (see OIDC_CA_FILE in cluster.env) and re-run."; exit 1; }
    if [ -n "$system_bundle" ]; then cat "$system_bundle" "$ca" > "$bundle.tmp"; else cat "$ca" > "$bundle.tmp"; fi
    mv -f "$bundle.tmp" "$bundle"
    export SSL_CERT_FILE="$bundle"
fi

# The gateway route is TLS passthrough with the gateway's own CA: the CLI needs
# that CA certificate (public, key ca.crt only) in its gateway config dir
# before `gateway add`, exactly as the installer's printed instructions do.
mtls_dir="${XDG_CONFIG_HOME:-$HOME/.config}/openshell/gateways/$NAMESPACE/mtls"
mkdir -p "$mtls_dir"
oc -n "$NAMESPACE" get secret openshell-client-tls -o jsonpath='{.data.ca\.crt}' | base64 -d > "$mtls_dir/ca.crt.tmp" ||
    lib::die "could not read ca.crt from secret openshell-client-tls in $NAMESPACE"
[ -s "$mtls_dir/ca.crt.tmp" ] || lib::die "secret openshell-client-tls in $NAMESPACE has no ca.crt"
mv -f "$mtls_dir/ca.crt.tmp" "$mtls_dir/ca.crt"

lib::info "Gateway       : $gateway_url"
lib::info "OIDC issuer   : $issuer"
lib::info "CLI client id : $cli_client   audience: $audience"

if [ "$PRINT_URL" = 1 ]; then
    # Capture the sign-in URL instead of letting the CLI open a browser.
    shim="$(mktemp -d)"
    trap 'rm -rf "$shim"' EXIT
    # shellcheck disable=SC2016  # the shim body must keep $@ and $a literal
    printf '#!/bin/sh\nfor a in "$@"; do case "$a" in http*) echo "$a" >> "%s/url";; esac; done\n' "$shim" > "$shim/xdg-open"
    chmod +x "$shim/xdg-open"
    for b in gio sensible-browser firefox open; do cp "$shim/xdg-open" "$shim/$b"; done
    export PATH="$shim:$PATH" BROWSER="$shim/xdg-open"
    unset DISPLAY WAYLAND_DISPLAY
    "$CLI" gateway add --name "$NAMESPACE" --oidc-issuer "$issuer" \
        --oidc-client-id "$cli_client" --oidc-audience "$audience" "$gateway_url" &
    pid=$!
    for _ in $(seq 1 15); do [ -s "$shim/url" ] && break; sleep 1; done
    if [ -s "$shim/url" ]; then
        lib::action_required "Open this URL in a private browser window within ~2 minutes and sign in:" \
            "$(head -1 "$shim/url")&prompt=login"
    fi
    wait "$pid"
else
    lib::info "A browser window opens for the Keycloak sign-in (about 120 s to complete)."
    "$CLI" gateway add --name "$NAMESPACE" --oidc-issuer "$issuer" \
        --oidc-client-id "$cli_client" --oidc-audience "$audience" "$gateway_url"
fi

status_out="$("$CLI" -g "$NAMESPACE" status 2>&1 || true)"
printf "%s\n" "$status_out"
if ! grep -q "Connected" <<<"$status_out"; then
    lib::action_required "The CLI is not connected to gateway $NAMESPACE (sign-in timed out or failed)." \
        "Re-run: bash scripts/35-cli-login.sh --print-url   (have the password ready; ~120 s limit)"
    exit 1
fi
if [ -n "${SSL_CERT_FILE:-}" ]; then
    lib::info "In new shells, before CLI commands: export SSL_CERT_FILE=$SSL_CERT_FILE"
fi
