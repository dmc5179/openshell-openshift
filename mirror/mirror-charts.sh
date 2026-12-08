#!/usr/bin/env bash
# mirror-charts.sh - copy the OpenShell Helm charts to the air-gapped mirror
# registry.
#
# oc-mirror v2 cannot mirror Helm charts: the ImageSetConfiguration API it
# validates (mirror.openshift.io/v2alpha1) has no `helm:` section - the field
# is rejected as unknown by `oc-mirror --v2` config validation. Run this script
# on the connected mirror host instead, after (or before) the oc-mirror run.
#
# The charts are OCI artifacts, not images, so they are copied with
# `skopeo copy --all` (preserves the artifact manifest) and verified against
# the digest recorded at pull time (2026-12-07, from `helm pull` / cross-checked
# with `skopeo inspect --raw | sha256sum`; see images.md).
#
# Inputs:
#   MIRROR    host[:port] of the mirror registry (no scheme), e.g.
#             registry.example.com:5000. Required.
#   AUTHFILE  path to a registry auth file passed to skopeo via --authfile
#             (e.g. a pull secret). Optional; when unset, skopeo uses the
#             default podman/docker credentials. The file is never printed.
#
# Usage:
#   MIRROR=registry.example.com:5000 AUTHFILE=/path/to/pull-secret ./mirror-charts.sh
#   ./mirror-charts.sh -h
set -euo pipefail

usage() {
  cat <<'EOF'
mirror-charts.sh - copy the OpenShell Helm charts to the mirror registry.

Environment inputs:
  MIRROR    host[:port] of the mirror registry (no scheme). Required.
  AUTHFILE  optional registry auth file for skopeo (--authfile); when unset
            the default podman/docker credentials are used. Never printed.

Charts copied to ${MIRROR}/openshell-charts/:
  helm-chart 0.1.7  (interim, ODH images v0.1.7-rhaiv.0)
  helm-chart 0.1.3  (RHOAI 3.6)
  console    0.1.5  (both installs)

Each copy is verified against its recorded OCI digest before the script
reports success. Set the installer config's gateway.chart / dashboard.chart
to oci://${MIRROR}/openshell-charts/helm-chart and
oci://${MIRROR}/openshell-charts/console afterwards.
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

: "${MIRROR:?Set MIRROR to the mirror registry host[:port] (run with -h for usage)}"

# Optional auth file; empty when unset so skopeo falls back to its defaults.
auth_args=()
if [[ -n "${AUTHFILE:-}" ]]; then
  auth_args=(--authfile "${AUTHFILE}")
fi

# source_ref|destination_tag|expected_digest|description
charts=(
  "ghcr.io/nvidia/openshell/helm-chart:0.1.7|helm-chart:0.1.7|sha256:3e5998c749390a6be3a4f553e52e488b6f692e19be7b8bf681a26285d1e18901|interim gateway chart (ODH images v0.1.7-rhaiv.0)"
  "ghcr.io/nvidia/openshell/helm-chart:0.1.3|helm-chart:0.1.3|sha256:44ec11bbf264fde0b65c804c856113a4dd322731a8b3803315724357855a434b|RHOAI 3.6 gateway chart"
  "quay.io/ai-openshell/charts/console:0.1.5|console:0.1.5|sha256:846dcc5faf4845629e594785f3fe1b7b1242f20a88bd080d41efcc7668eba63e|console/dashboard chart (both installs)"
)

copy_one() {
  local src="$1" dest_ref="$2" expected="$3" desc="$4"
  local actual
  printf 'copying %s (%s)\n' "${dest_ref}" "${desc}"
  skopeo copy --all "${auth_args[@]}" "docker://${src}" "docker://${MIRROR}/openshell-charts/${dest_ref}"
  actual="$(skopeo inspect --raw "${auth_args[@]}" "docker://${MIRROR}/openshell-charts/${dest_ref}" | sha256sum | cut -d' ' -f1)"
  if [[ "sha256:${actual}" != "${expected}" ]]; then
    printf 'ERROR: digest mismatch after copying %s\n' "${dest_ref}" >&2
    return 1
  fi
  printf 'verified %s digest ok\n' "${dest_ref}"
}

for entry in "${charts[@]}"; do
  IFS='|' read -r src dest expected desc <<<"${entry}"
  copy_one "${src}" "${dest}" "${expected}" "${desc}"
done

printf 'all charts mirrored to %s/openshell-charts/\n' "${MIRROR}"
