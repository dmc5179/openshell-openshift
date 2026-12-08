#!/usr/bin/env bash
# Copy the OpenShift ingress CA bundle into the namespace ConfigMap that the
# OpenShell gateway chart's supervisor.network.additionalCaConfigMapName
# expects (config/values/ingress-ca.yaml; repo/config/README.md, option a).
# The source is the operator-managed bundle in openshift-config-managed, the
# same one that signs the cluster's route certificates. Certificates only, no
# secrets: the bundle is public trust material.
#
# Requires oc logged in to the target cluster and a gateway chart of 0.1.7 or
# newer (older charts do not read supervisor.network.additionalCaConfigMapName).

set -euo pipefail

BUNDLE_CONFIGMAP="default-ingress-cert"
BUNDLE_NAMESPACE="openshift-config-managed"
BUNDLE_KEY="ca-bundle.crt"
CA_CONFIGMAP="openshell-ingress-ca"
CA_KEY="ca.crt"

usage() {
    cat <<'EOF'
Usage: ingress-ca-configmap.sh --namespace NAME [--dry-run]

Reads the public OpenShift ingress CA bundle (configmap
default-ingress-cert in openshift-config-managed, key ca-bundle.crt) and
creates or updates configmap openshell-ingress-ca in NAME (the gateway's
namespace) with that bundle under key ca.crt. Certificates only, no secrets.

  --namespace NAME   Namespace of the OpenShell gateway (required)
  --dry-run          Print the oc commands without running them
  -h, --help         Show this help
EOF
}

namespace=""
dry_run=false
while [ "$#" -gt 0 ]; do
    case "$1" in
        --namespace)
            [ "$#" -ge 2 ] || {
                echo "error: --namespace needs a value" >&2
                usage >&2
                exit 2
            }
            namespace="$2"
            shift 2
            ;;
        --dry-run)
            dry_run=true
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            echo "error: unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done
[ -n "$namespace" ] || {
    echo "error: --namespace is required" >&2
    usage >&2
    exit 2
}

tmpfile="$(mktemp)"
trap 'rm -f "$tmpfile"' EXIT

get_bundle=(
    oc get configmap "$BUNDLE_CONFIGMAP" -n "$BUNDLE_NAMESPACE"
    # Escape the dot in the key: jsonpath would otherwise read it as a
    # nested path segment (ca-bundle.crt -> "ca-bundle" then "crt").
    -o "jsonpath={.data.${BUNDLE_KEY//./\\.}}"
)
create_configmap=(
    oc create configmap "$CA_CONFIGMAP" -n "$namespace"
    --from-file="$CA_KEY=$tmpfile" --dry-run=client -o yaml
)
print_cmd() {
    local item text=""
    for item in "$@"; do
        text+=" $(printf '%q' "$item")"
    done
    printf '  %s\n' "${text# }"
}

if [ "$dry_run" = true ]; then
    echo "dry-run: would run:"
    print_cmd "${get_bundle[@]}" ">" "$tmpfile"
    print_cmd "${create_configmap[@]}" "|" oc apply -f -
    exit 0
fi

if ! "${get_bundle[@]}" > "$tmpfile"; then
    echo "error: could not read $BUNDLE_CONFIGMAP/$BUNDLE_KEY in $BUNDLE_NAMESPACE (oc error above)" >&2
    exit 1
fi
if [ ! -s "$tmpfile" ]; then
    echo "error: $BUNDLE_CONFIGMAP/$BUNDLE_KEY in $BUNDLE_NAMESPACE is empty" >&2
    exit 1
fi
"${create_configmap[@]}" | oc apply -f -
echo "Updated configmap $CA_CONFIGMAP in namespace $namespace (certificates only, no secrets)."
