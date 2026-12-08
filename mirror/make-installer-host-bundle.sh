#!/usr/bin/env bash
# make-installer-host-bundle.sh - assemble the bundle for the offline
# (air-gapped) OpenShell installer host.
#
# Downloads the installer's pinned PyYAML 6.0.3 wheel for both architectures
# and records checksums. Everything else is documented, not downloaded here:
#   - helm, oc and the oc-mirror v2 plugin come from Red Hat's download
#     mirrors (see installer-host-bundle.md) - pass HELM_BIN, OC_BIN and
#     OCMIRROR_BIN to copy already-downloaded copies into the bundle.
#   - The OpenShell CLI is installed from the pinned upstream installer on a
#     connected host (see installer-host-bundle.md); pass OPENSHELL_CLI_BIN to
#     copy the resulting binary into the bundle.
#
# Usage:
#   ./make-installer-host-bundle.sh [bundle-dir]
#   HELM_BIN=./helm OC_BIN=./oc OCMIRROR_BIN=./oc-mirror \
#     OPENSHELL_CLI_BIN=/usr/local/bin/openshell ./make-installer-host-bundle.sh
set -euo pipefail

usage() {
  cat <<'EOF'
make-installer-host-bundle.sh [bundle-dir]

Assembles the offline installer-host bundle:
  <bundle-dir>/wheels/      PyYAML 6.0.3 wheels (x86_64 and aarch64, CPython 3.12)
  <bundle-dir>/requirements-pyyaml.txt
                            hash-pinned PyYAML requirement (the download and
                            the offline install both run --require-hashes)
  <bundle-dir>/SHA256SUMS   checksums for everything in the bundle
  <bundle-dir>/tools/       optional copies from HELM_BIN, OC_BIN, OCMIRROR_BIN
  <bundle-dir>/cli/         optional copy from OPENSHELL_CLI_BIN

Default bundle-dir: ./installer-host-bundle
See installer-host-bundle.md in repo/mirror/ for the full preparation guide.
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

bundle_dir="${1:-installer-host-bundle}"
mkdir -p "${bundle_dir}/wheels"

# PyYAML 6.0.3 wheel digests recorded at curation time on a trusted host
# (installer-host-bundle.md, "Measured wheels", 2026-12-07). SR-12: the
# download below runs with --require-hashes, so a compromised PyPI mirror or
# CDN cannot substitute a backdoored wheel and get it checksum-anchored into
# the air-gapped bundle (TOFU). If you ever bump the PyYAML pin, re-measure
# both digests on a trusted host and update them here AND in
# installer-host-bundle.md; the guards below refuse placeholder/empty values.
PYYAML_X86_64_SHA256="ba1cc08a7ccde2d2ec775841541641e4548226580ab850948cbfda66a1befcdc"
PYYAML_AARCH64_SHA256="9149cad251584d5fb4981be1ecde53a1ca46c891a79788c0df828d2f166bda28"

require_digest() {
  local name="$1" value="$2"
  if [[ ! "$value" =~ ^[0-9a-f]{64}$ ]]; then
    echo "error: ${name} is not a filled-in sha256 digest (got: '${value}')." >&2
    echo "       Paste the 64-hex-char digest recorded at curation time" >&2
    echo "       (installer-host-bundle.md, 'Measured wheels') before building" >&2
    echo "       the bundle; the script refuses to download without it." >&2
    exit 1
  fi
}
require_digest PYYAML_X86_64_SHA256 "${PYYAML_X86_64_SHA256}"
require_digest PYYAML_AARCH64_SHA256 "${PYYAML_AARCH64_SHA256}"

# Hash-pinned requirements file; it stays in the bundle so the offline host
# can reinstall from it with --require-hashes too.
req_file="${bundle_dir}/requirements-pyyaml.txt"
cat > "${req_file}" <<EOF
# Pinned dependency of deploy/rhoai/install.py (line 6:
# "# dependencies = [\"PyYAML==6.0.3\']"). Digests recorded at curation time;
# see installer-host-bundle.md. Install with --require-hashes.
PyYAML==6.0.3 \\
    --hash=sha256:${PYYAML_X86_64_SHA256} \\
    --hash=sha256:${PYYAML_AARCH64_SHA256}
EOF

echo "Downloading PyYAML 6.0.3 wheels (CPython 3.12, x86_64 and aarch64) with --require-hashes..."
# --only-binary keeps the download to wheels so the offline host never needs
# a compiler; --require-hashes makes pip verify every downloaded artifact
# against the digests in requirements-pyyaml.txt (SR-12). PyYAML 6.0.3 has no
# dependencies, so nothing unpinned is pulled in.
python3 -m pip download -r "${req_file}" --require-hashes \
  --only-binary=:all: \
  --python-version 3.12 \
  --platform manylinux2014_x86_64 --platform manylinux_2_28_x86_64 \
  -d "${bundle_dir}/wheels"
python3 -m pip download -r "${req_file}" --require-hashes \
  --only-binary=:all: \
  --python-version 3.12 \
  --platform manylinux2014_aarch64 --platform manylinux_2_28_aarch64 \
  -d "${bundle_dir}/wheels"

# Optional tool copies, if the caller already fetched them from Red Hat.
copy_tool() {
  local var_value="$1" dest_name="$2"
  mkdir -p "${bundle_dir}/tools"
  cp "${var_value}" "${bundle_dir}/tools/${dest_name}"
  echo "copied ${dest_name} into tools/"
}
if [[ -n "${HELM_BIN:-}" ]]; then copy_tool "${HELM_BIN}" helm; fi
if [[ -n "${OC_BIN:-}" ]]; then copy_tool "${OC_BIN}" oc; fi
if [[ -n "${OCMIRROR_BIN:-}" ]]; then copy_tool "${OCMIRROR_BIN}" oc-mirror; fi

if [[ -n "${OPENSHELL_CLI_BIN:-}" ]]; then
  mkdir -p "${bundle_dir}/cli"
  cp "${OPENSHELL_CLI_BIN}" "${bundle_dir}/cli/openshell"
  echo "copied the OpenShell CLI binary into cli/"
fi

(
  cd "${bundle_dir}"
  tmp_sums="$(mktemp)"
  find . -type f ! -name SHA256SUMS -print0 | sort -z |
    xargs -0 sha256sum > "${tmp_sums}"
  mv "${tmp_sums}" SHA256SUMS
)

echo
echo "Bundle assembled at ${bundle_dir}:"
find "${bundle_dir}" -maxdepth 2 -type f | sort
echo
echo "Not included (document only):"
echo "  - helm, oc, oc-mirror v2: download from Red Hat's mirrors; pass"
echo "    HELM_BIN / OC_BIN / OCMIRROR_BIN to include your copies. See"
echo "    installer-host-bundle.md."
echo "  - OpenShell CLI: install on a connected host with the pinned"
echo "    install-openshell-cli.sh from agent-ops, then pass OPENSHELL_CLI_BIN."
