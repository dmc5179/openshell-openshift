#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
declare -a RESULT_TARGETS=() RESULT_STATES=() RESULT_DETAILS=()
FAILURES=0
record() { RESULT_TARGETS+=("$1"); RESULT_STATES+=("$2"); RESULT_DETAILS+=("$3"); [[ $2 != FAIL ]] || FAILURES=$((FAILURES + 1)); }
ensure_kubeconform() {
  if command -v kubeconform >/dev/null 2>&1; then KUBECONFORM=$(command -v kubeconform); return; fi
  local version=v0.6.7 asset=kubeconform-linux-amd64.tar.gz base
  base="https://github.com/yannh/kubeconform/releases/download/${version}"
  curl --fail --location --silent --show-error "${base}/${asset}" -o "$TMP_DIR/$asset"
  curl --fail --location --silent --show-error "${base}/CHECKSUMS" -o "$TMP_DIR/CHECKSUMS"
  (cd "$TMP_DIR" && grep "  ${asset}$" CHECKSUMS | sha256sum --check --status -)
  tar -xzf "$TMP_DIR/$asset" -C "$TMP_DIR" kubeconform; KUBECONFORM="$TMP_DIR/kubeconform"
}
if command -v oc >/dev/null 2>&1; then KUSTOMIZE=(oc kustomize)
elif command -v kubectl >/dev/null 2>&1; then KUSTOMIZE=(kubectl kustomize)
elif command -v kustomize >/dev/null 2>&1; then KUSTOMIZE=(kustomize build)
else echo "ERROR: oc, kubectl, or kustomize is required" >&2; exit 2; fi
ensure_kubeconform
validate_rendered() { "$KUBECONFORM" -strict -summary -ignore-missing-schemas -schema-location default -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' "$@"; }
cd "$ROOT"
mapfile -t kustomizations < <(find . -type f \( -name kustomization.yaml -o -name kustomization.yml \) -not -path './.git/*' -not -path './out/*' -not -path './secrets/*' | sort)
for file in "${kustomizations[@]}"; do
  target=${file#./}; target=${target%/*}; output="$TMP_DIR/kustomize-${#RESULT_TARGETS[@]}.yaml"; log="$output.log"
  if ! "${KUSTOMIZE[@]}" "$target" >"$output" 2>"$log"; then cat "$log" >&2; record "kustomize:$target" FAIL "render failed"
  elif ! validate_rendered "$output" >"$log" 2>&1; then cat "$log" >&2; record "kustomize:$target" FAIL "schema validation failed"
  else cat "$log"; record "kustomize:$target" PASS "rendered and validated"; fi
done
mapfile -t charts < <(find . -type f -name Chart.yaml -not -path './.git/*' -not -path './out/*' -not -path './secrets/*' | sort)
mapfile -t remote_charts < <(grep -rhoE 'oci://[^"[:space:],}]+' . --include='*.json' --include='*.yaml' --include='*.yml' --exclude-dir=.git --exclude-dir=out --exclude-dir=secrets 2>/dev/null | sort -u || true)
for chart_file in "${charts[@]}"; do
  chart_dir=${chart_file#./}; chart_dir=${chart_dir%/*}; output="$TMP_DIR/helm-${#RESULT_TARGETS[@]}.yaml"; log="$output.log"; values_args=()
  while IFS= read -r f; do [[ ${f##*/} == values.yaml ]] || values_args+=(-f "$f"); done < <(find "$chart_dir" -maxdepth 1 -type f \( -name 'values*.yaml' -o -name 'values*.yml' \) | sort)
  if ! command -v helm >/dev/null 2>&1; then record "helm:$chart_dir" FAIL "helm is not installed"
  elif ! helm template ci-render-check "$chart_dir" "${values_args[@]}" >"$output" 2>"$log"; then cat "$log" >&2; record "helm:$chart_dir" FAIL "render failed"
  elif ! validate_rendered "$output" >"$log" 2>&1; then cat "$log" >&2; record "helm:$chart_dir" FAIL "schema validation failed"
  else cat "$log"; record "helm:$chart_dir" PASS "rendered and validated"; fi
done
for chart in "${remote_charts[@]}"; do record "helm:$chart" SKIP "remote OCI chart"; done
mapfile -t templates < <(find . -type f \( -name '*.yaml.tmpl' -o -name '*.yml.tmpl' \) -not -path './.git/*' -not -path './out/*' -not -path './secrets/*' | sort)
for template in "${templates[@]}"; do
  output="$TMP_DIR/template-${#RESULT_TARGETS[@]}.yaml"; sed -E 's/\$\{[A-Za-z_][A-Za-z0-9_]*\}/ci-example/g' "$template" >"$output"
  if yamllint -d '{extends: default, rules: {line-length: disable}}' "$output"; then record "template:${template#./}" PASS "dummy values rendered; YAML valid"; else record "template:${template#./}" FAIL "rendered YAML lint failed"; fi
done
# Plain Kubernetes manifests outside kustomizations and charts (schema check only).
mapfile -t plain_manifests < <(command grep -rlE --include='*.yaml' --include='*.yml' --exclude=Chart.yaml --exclude-dir=.git --exclude-dir=out --exclude-dir=secrets --exclude-dir=gitops '^kind:' . | sort)
if ((${#plain_manifests[@]} == 0)); then record manifests SKIP "no plain manifests"
elif log="$(validate_rendered "${plain_manifests[@]}" 2>&1)"; then printf '%s\n' "$log" | tail -1; record manifests PASS "${#plain_manifests[@]} plain manifest files validated"
else printf '%s\n' "$log" >&2; record manifests FAIL "schema validation failed"; fi
mapfile -t yaml_files < <(find . -type f \( -name '*.yaml' -o -name '*.yml' -o -name '*.yaml.tmpl' -o -name '*.yml.tmpl' \) -not -path './.git/*' -not -path './out/*' -not -path './secrets/*' | sort)
if ((${#yaml_files[@]} == 0)); then record yamllint PASS "no YAML files found"
elif [[ -f .yamllint ]] && yamllint -c .yamllint "${yaml_files[@]}"; then record yamllint PASS "all repository YAML"
elif [[ ! -f .yamllint ]] && yamllint -d '{extends: default, rules: {line-length: disable}}' "${yaml_files[@]}"; then record yamllint PASS "all repository YAML"
else record yamllint FAIL "repository YAML lint failed"; fi
if ((${#kustomizations[@]} == 0)); then record kustomize SKIP "no local kustomizations"; fi
if ((${#charts[@]} == 0 && ${#remote_charts[@]} == 0)); then record helm SKIP "no local or remote OCI charts"; fi
printf '\n%-55s %-6s %s\n' TARGET RESULT DETAIL; printf '%-55s %-6s %s\n' '-------------------------------------------------------' '------' '------'
for i in "${!RESULT_TARGETS[@]}"; do printf '%-55s %-6s %s\n' "${RESULT_TARGETS[$i]}" "${RESULT_STATES[$i]}" "${RESULT_DETAILS[$i]}"; done
((FAILURES == 0))
