#!/usr/bin/env bash
# Assemble a self-contained RHOAI 3.6 OpenShell installer-host bundle.
set -euo pipefail

usage() {
  cat <<'EOF'
make-installer-host-bundle.sh [bundle-dir]

Required:
  OPENSHELL_CLI_BIN          linux/amd64 RHOAI 3.6 openshell binary

Optional local inputs (avoid all downloads):
  PYYAML_WHEEL_DIR           directory containing one or both pinned CPython
                             3.12 PyYAML 6.0.3 wheels
  GATEWAY_CHART_ARCHIVE      helm-chart-0.1.3.tgz
  DASHBOARD_CHART_ARCHIVE    console-0.1.5.tgz

When PYYAML_WHEEL_DIR is unset, the script downloads the two pinned wheels
anonymously from public PyPI with --require-hashes. When either chart archive
is unset, it runs an anonymous public 'helm pull' for that chart.

HELM_BIN, OC_BIN and OCMIRROR_BIN optionally copy already-downloaded tools
into tools/. HELM_BIN is also used for chart pulls when needed.
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd -- "${script_dir}/.." && pwd)"
bundle_dir="${1:-installer-host-bundle}"

if [[ -d "${bundle_dir}" && -n "$(find "${bundle_dir}" -mindepth 1 -print -quit)" ]]; then
  echo "error: bundle directory is not empty: ${bundle_dir}" >&2
  exit 1
fi

: "${OPENSHELL_CLI_BIN:?Set OPENSHELL_CLI_BIN to the extracted RHOAI 3.6 CLI binary}"

PYYAML_X86_64_SHA256="ba1cc08a7ccde2d2ec775841541641e4548226580ab850948cbfda66a1befcdc"
PYYAML_AARCH64_SHA256="9149cad251584d5fb4981be1ecde53a1ca46c891a79788c0df828d2f166bda28"
GATEWAY_CHART_SHA256="5a82e27d6cf4089fa16d96c87d9fc0fe62f65fa05341465bc749ba5ab91abb33"
DASHBOARD_CHART_SHA256="a58aaecb5cd811e27be583b691fc550e4bffef99f42b7d08b176b71aa60725e6"
OPENSHELL_CLI_SHA256="d4ca4f01c47b1bd448c45ec39887dd3ddaff0e480c6ec58c35745d55df79d400"

verify_sha256() {
  local file="$1" expected="$2" label="$3" actual
  [[ -f "${file}" ]] || {
    echo "error: missing ${label}: ${file}" >&2
    exit 1
  }
  actual="$(sha256sum "${file}" | cut -d' ' -f1)"
  if [[ "${actual}" != "${expected}" ]]; then
    echo "error: ${label} SHA-256 mismatch" >&2
    echo "  expected: ${expected}" >&2
    echo "  actual:   ${actual}" >&2
    exit 1
  fi
}

copy_verified() {
  local source="$1" destination="$2" expected="$3" label="$4"
  verify_sha256 "${source}" "${expected}" "${label}"
  cp -- "${source}" "${destination}"
  verify_sha256 "${destination}" "${expected}" "${label} (bundle copy)"
}

mkdir -p "${bundle_dir}"/{charts,cli,installer,wheels}

# install.py imports agent_telemetry from its own directory. Keep those files
# together; verify.py is included for the installer's documented checks.
for installer_file in install.py agent_telemetry.py verify.py PROVENANCE.md UPSTREAM-README.md; do
  cp -- "${repo_dir}/installer/${installer_file}" "${bundle_dir}/installer/"
done

req_file="${bundle_dir}/requirements-pyyaml.txt"
cat > "${req_file}" <<EOF
# Pinned dependency of installer/install.py. Install with --require-hashes.
PyYAML==6.0.3 \
    --hash=sha256:${PYYAML_X86_64_SHA256} \
    --hash=sha256:${PYYAML_AARCH64_SHA256}
EOF

if [[ -n "${PYYAML_WHEEL_DIR:-}" ]]; then
  shopt -s nullglob
  wheel_sources=("${PYYAML_WHEEL_DIR}"/pyyaml-6.0.3-cp312-cp312-manylinux*x86_64.whl
                 "${PYYAML_WHEEL_DIR}"/pyyaml-6.0.3-cp312-cp312-manylinux*aarch64.whl)
  shopt -u nullglob
  if ((${#wheel_sources[@]} == 0)); then
    echo "error: no supported PyYAML 6.0.3 CPython 3.12 wheels in PYYAML_WHEEL_DIR" >&2
    exit 1
  fi
  for wheel in "${wheel_sources[@]}"; do
    case "$(basename -- "${wheel}")" in
      *x86_64.whl) wheel_sha="${PYYAML_X86_64_SHA256}" ;;
      *aarch64.whl) wheel_sha="${PYYAML_AARCH64_SHA256}" ;;
      *) echo "error: unsupported wheel: ${wheel}" >&2; exit 1 ;;
    esac
    copy_verified "${wheel}" \
      "${bundle_dir}/wheels/$(basename -- "${wheel}")" \
      "${wheel_sha}" "PyYAML wheel"
  done
else
  echo "Downloading hash-pinned PyYAML wheels anonymously from public PyPI..."
  PIP_CONFIG_FILE=/dev/null PIP_DISABLE_PIP_VERSION_CHECK=1 \
    python3 -m pip download --index-url https://pypi.org/simple \
      -r "${req_file}" --require-hashes --only-binary=:all: \
      --python-version 3.12 \
      --platform manylinux2014_x86_64 --platform manylinux_2_28_x86_64 \
      -d "${bundle_dir}/wheels"
  PIP_CONFIG_FILE=/dev/null PIP_DISABLE_PIP_VERSION_CHECK=1 \
    python3 -m pip download --index-url https://pypi.org/simple \
      -r "${req_file}" --require-hashes --only-binary=:all: \
      --python-version 3.12 \
      --platform manylinux2014_aarch64 --platform manylinux_2_28_aarch64 \
      -d "${bundle_dir}/wheels"
fi

pull_chart() {
  local reference="$1" version="$2" destination="$3"
  local helm_cmd registry_config
  if [[ -n "${HELM_BIN:-}" ]]; then
    helm_cmd="${HELM_BIN}"
  else
    helm_cmd="$(command -v helm || true)"
  fi
  [[ -n "${helm_cmd}" ]] || {
    echo "error: set the local chart archive variable or provide helm" >&2
    exit 1
  }
  registry_config="$(mktemp)"
  printf '{}\n' > "${registry_config}"
  HELM_REGISTRY_CONFIG="${registry_config}" "${helm_cmd}" pull "${reference}" \
    --version "${version}" --destination "${bundle_dir}/charts"
  rm -f -- "${registry_config}"
  [[ -f "${destination}" ]] || {
    echo "error: helm did not create expected archive: ${destination}" >&2
    exit 1
  }
}

gateway_chart="${bundle_dir}/charts/helm-chart-0.1.3.tgz"
if [[ -n "${GATEWAY_CHART_ARCHIVE:-}" ]]; then
  copy_verified "${GATEWAY_CHART_ARCHIVE}" "${gateway_chart}" \
    "${GATEWAY_CHART_SHA256}" "gateway chart 0.1.3"
else
  pull_chart oci://ghcr.io/nvidia/openshell/helm-chart 0.1.3 "${gateway_chart}"
  verify_sha256 "${gateway_chart}" "${GATEWAY_CHART_SHA256}" "gateway chart 0.1.3"
fi

dashboard_chart="${bundle_dir}/charts/console-0.1.5.tgz"
if [[ -n "${DASHBOARD_CHART_ARCHIVE:-}" ]]; then
  copy_verified "${DASHBOARD_CHART_ARCHIVE}" "${dashboard_chart}" \
    "${DASHBOARD_CHART_SHA256}" "dashboard chart 0.1.5"
else
  pull_chart oci://quay.io/ai-openshell/charts/console 0.1.5 "${dashboard_chart}"
  verify_sha256 "${dashboard_chart}" "${DASHBOARD_CHART_SHA256}" "dashboard chart 0.1.5"
fi

# RHAI-156851: this binary prints "openshell 0.0.0". The release check is
# deliberately the supplied linux/amd64 binary SHA-256, not --version.
copy_verified "${OPENSHELL_CLI_BIN}" "${bundle_dir}/cli/openshell" \
  "${OPENSHELL_CLI_SHA256}" "RHOAI 3.6 OpenShell CLI"

copy_tool() {
  local source="$1" destination_name="$2"
  mkdir -p "${bundle_dir}/tools"
  cp -- "${source}" "${bundle_dir}/tools/${destination_name}"
}
if [[ -n "${HELM_BIN:-}" ]]; then copy_tool "${HELM_BIN}" helm; fi
if [[ -n "${OC_BIN:-}" ]]; then copy_tool "${OC_BIN}" oc; fi
if [[ -n "${OCMIRROR_BIN:-}" ]]; then copy_tool "${OCMIRROR_BIN}" oc-mirror; fi

(
  cd -- "${bundle_dir}"
  find . -type f ! -name SHA256SUMS -print0 |
    sort -z |
    xargs -0 sha256sum > SHA256SUMS
  sha256sum --check SHA256SUMS
)

echo "Bundle assembled and verified at ${bundle_dir}:"
find "${bundle_dir}" -maxdepth 2 -type f | sort
