#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 OpenShell on OpenShift research (repo owner)
#
# configure-maas-provider.sh — install the RHOAI MaaS provider profile and
# register the provider instance with the OpenShell gateway (chart 0.1.7 /
# ODH runtime flow; the same flow agent-ops validates against 0.1.7 in
# https://github.com/opendatahub-io/agent-ops/blob/main/guides/inference-routing-rhoai.md).
#
# Usage: configure-maas-provider.sh [-h | --help] [--dry-run] [--rotate]
#
# Inputs (environment):
#   MAAS_URL         https base URL of the MaaS gateway,
#                    e.g. https://maas.apps.example.com (route host only;
#                    the OpenAI-compatible paths live in the profile rules)
#   MAAS_MODEL       served model id, e.g. <served-model-id>. Informational:
#                    the model id is not a profile field (OpenShell provider
#                    attachment does not select a model); it is echoed only
#                    in the printed validation hint.
#   MAAS_TOKEN_FILE  file holding the MaaS API key (sk-oai-...), one line.
#                    Store it mode 0600 under secrets/ (git-ignored). The
#                    value is never echoed and never placed on a command line.
#
# Optional environment:
#   PROFILE_FILE     profile to install; default: maas-profile.yaml next to
#                    this script. Its placeholder host maas.apps.example.com
#                    is replaced with the MAAS_URL host in a temp copy.
#   PROVIDER_NAME    provider instance name (default: maas)
#   PROFILE_ID       profile id (default: maas-openai; cross-checked against
#                    the rendered profile)
#
# Token handling: the 0.1.7 CLI reads a `--credential KEY` value from the
# local environment variable of that name (ODH fork
# crates/openshell-cli/src/commands/common.rs:1055-1085; only the key name
# appears in argv — inference-routing-rhoai.md:88-90). The CLI has no
# read-from-file option, so this script is the file-to-env handoff: it moves
# MAAS_TOKEN_FILE into OPENAI_API_KEY inside the process environment and
# unsets it afterwards. The `--credential KEY=VALUE` form (value visible in
# `ps` and shell history) is deliberately not used. Trade-off: the token
# briefly exists in the script's own environment, which is why the token file
# should live in secrets/ (mode 0600) and the script never traces itself.
#
# Modes:
#   (default)   profile lint + import, then `provider create`
#   --rotate    profile lint + import (idempotent), then
#               `provider update <name> --credential OPENAI_API_KEY --wait`
#               for an already-registered provider
#   --dry-run   print the exact commands with the token redacted; nothing is
#               executed, no gateway or MaaS endpoint is contacted
#
# This script never calls the MaaS gateway itself; only `openshell` CLI
# traffic to the gateway happens. The chat-completion validation from inside
# a sandbox is described in README.md here.

set -euo pipefail
# Private-by-default for any file this script creates (same hardening as
# repo/keycloak/configure-openshell-clients.sh).
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_PROFILE_FILE="${SCRIPT_DIR}/maas-profile.yaml"
PROFILE_PLACEHOLDER_HOST="maas.apps.example.com"

usage() {
	cat <<'EOF'
Usage: configure-maas-provider.sh [-h | --help] [--dry-run] [--rotate]

Installs the RHOAI MaaS provider profile into the OpenShell gateway and
creates (or, with --rotate, refreshes) the provider instance.

Required environment:
  MAAS_URL         https base URL of the MaaS gateway,
                   e.g. https://maas.apps.example.com
  MAAS_MODEL       served model id (informational only, printed in the
                   validation hint; never sent anywhere by this script)
  MAAS_TOKEN_FILE  file holding the MaaS API key (sk-oai-...), one line;
                   keep it mode 0600 under secrets/. Never echoed.

Optional environment:
  PROFILE_FILE     profile to install (default: maas-profile.yaml beside
                   this script; its maas.apps.example.com placeholder host
                   is replaced with the MAAS_URL host in a temp copy)
  PROVIDER_NAME    provider instance name (default: maas)
  PROFILE_ID       expected profile id (default: maas-openai)

Options:
  -h, --help  this help
  --dry-run   print the commands with the token redacted; run nothing
  --rotate    refresh an existing provider instead of creating one
EOF
}

log() { printf '%s\n' "$*"; }

die() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

DRY_RUN=0
ROTATE=0
while [ "$#" -gt 0 ]; do
	case "$1" in
	-h | --help)
		usage
		exit 0
		;;
	--dry-run)
		DRY_RUN=1
		shift
		;;
	--rotate)
		ROTATE=1
		shift
		;;
	*)
		usage >&2
		die "unknown argument: $1"
		;;
	esac
done

: "${MAAS_URL:=}"
: "${MAAS_MODEL:=}"
: "${MAAS_TOKEN_FILE:=}"
PROFILE_FILE="${PROFILE_FILE:-${DEFAULT_PROFILE_FILE}}"
PROVIDER_NAME="${PROVIDER_NAME:-maas}"
PROFILE_ID="${PROFILE_ID:-maas-openai}"

[ -n "${MAAS_URL}" ] || die "MAAS_URL is required (e.g. https://maas.apps.example.com)"
[ -n "${MAAS_MODEL}" ] || die "MAAS_MODEL is required (the served model id; see README.md)"
[ -n "${MAAS_TOKEN_FILE}" ] || die "MAAS_TOKEN_FILE is required (file with the sk-oai- API key)"

case "${MAAS_URL}" in
https://*) ;;
*) die "MAAS_URL must start with https:// (got: ${MAAS_URL})" ;;
esac

# Route host only: no scheme, no path, no port. The profile pins port 443.
MAAS_HOST="${MAAS_URL#https://}"
MAAS_HOST="${MAAS_HOST%%/*}"
MAAS_HOST="${MAAS_HOST%%:*}"
[ -n "${MAAS_HOST}" ] || die "could not derive a route host from MAAS_URL=${MAAS_URL}"

# Validate the host as a DNS name before it reaches the sed substitution
# (security review SR-10): the regex admits only [a-z0-9.-], so sed
# metacharacters (&, \, newline, ...) can no longer corrupt the rendered
# profile silently, and a mistyped MAAS_URL fails here with a clear message
# instead of producing a wrong endpoint.
case "${MAAS_HOST}" in
*[!a-z0-9.-]* | [!a-z0-9]* | *[!a-z0-9.] )
	die "MAAS host '${MAAS_HOST}' is not a DNS name (expected labels of [a-z0-9-] separated by dots, e.g. maas.apps.example.com); refusing to substitute it into the profile"
	;;
*.* ) ;;
* )
	die "MAAS host '${MAAS_HOST}' has no domain part (expected a fully qualified route host, e.g. maas.apps.example.com)"
	;;
esac

[ -r "${PROFILE_FILE}" ] || die "profile file not readable: ${PROFILE_FILE}"
[ -f "${MAAS_TOKEN_FILE}" ] || die "MAAS_TOKEN_FILE does not exist: ${MAAS_TOKEN_FILE}"
[ -r "${MAAS_TOKEN_FILE}" ] || die "MAAS_TOKEN_FILE is not readable: ${MAAS_TOKEN_FILE}"

# Warn (not fail) when the token file is group/other readable.
TOKEN_PERM="$(stat -c '%a' -- "${MAAS_TOKEN_FILE}")"
if [ "$((8#${TOKEN_PERM} & 8#077))" -ne 0 ]; then
	log "WARNING: ${MAAS_TOKEN_FILE} is mode ${TOKEN_PERM}; chmod 600 recommended."
fi

# The rendered profile is the only artifact derived from the token file's
# neighborhood; the token itself never enters it.
TMPDIR_MAAP="$(mktemp -d "${TMPDIR:-/tmp}/maas-profile.XXXXXX")"
trap 'rm -rf -- "${TMPDIR_MAAP}"' EXIT
RENDERED_PROFILE="${TMPDIR_MAAP}/profile.yaml"

sed "s/${PROFILE_PLACEHOLDER_HOST}/${MAAS_HOST}/g" -- "${PROFILE_FILE}" \
	>"${RENDERED_PROFILE}"

RENDERED_ID="$(sed -n 's/^id:[[:space:]]*//p' -- "${RENDERED_PROFILE}" | head -n 1)"
[ "${RENDERED_ID}" = "${PROFILE_ID}" ] ||
	die "profile id mismatch: file says '${RENDERED_ID}', PROFILE_ID is '${PROFILE_ID}'"

if [ "${DRY_RUN}" -eq 1 ]; then
	log "DRY-RUN: no command is executed; no gateway or MaaS endpoint is contacted."
	log "DRY-RUN: sed 's/${PROFILE_PLACEHOLDER_HOST}/${MAAS_HOST}/g' ${PROFILE_FILE} > ${RENDERED_PROFILE}"
	log "DRY-RUN: export OPENAI_API_KEY  # value moved in from MAAS_TOKEN_FILE; never printed"
	log "DRY-RUN: openshell profile lint -f ${RENDERED_PROFILE}"
	log "DRY-RUN: openshell profile import -f ${RENDERED_PROFILE}"
	if [ "${ROTATE}" -eq 1 ]; then
		log "DRY-RUN: openshell provider update ${PROVIDER_NAME} --credential OPENAI_API_KEY --wait"
	else
		log "DRY-RUN: openshell provider create --name ${PROVIDER_NAME} --type ${PROFILE_ID} --credential OPENAI_API_KEY"
	fi
	log "DRY-RUN: unset OPENAI_API_KEY"
	log "DRY-RUN: token redacted: [REDACTED] (kept in the environment only)"
	log "DRY-RUN: validation hint (from inside a sandbox attached to provider ${PROVIDER_NAME})."
	log "DRY-RUN: The bearer token must stay off the command line (visible in \`ps\`): stage it"
	log "DRY-RUN: into a 0600 header file first, then pass that file with curl -H @file:"
	log "DRY-RUN:   umask 077"
	log "DRY-RUN:   printf 'Authorization: Bearer %s\\n' \"\${OPENAI_API_KEY}\" > \"\${TMPDIR:-/tmp}/maas-auth-header\""
	log "DRY-RUN:   curl -sS \"\${OPENAI_BASE_URL}/chat/completions\" -H @\"\${TMPDIR:-/tmp}/maas-auth-header\" \\"
	log "DRY-RUN:     -H 'Content-Type: application/json' \\"
	log "DRY-RUN:     -d '{\"model\":\"${MAAS_MODEL}\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}]}'"
	log "DRY-RUN:   rm -f \"\${TMPDIR:-/tmp}/maas-auth-header\""
	exit 0
fi

command -v openshell >/dev/null 2>&1 ||
	die "openshell CLI not found on PATH; see repo/installer and the RHOAI install"

log "Rendering ${PROFILE_FILE} for host ${MAAS_HOST}"
openshell profile lint -f "${RENDERED_PROFILE}"
openshell profile import -f "${RENDERED_PROFILE}"

# File-to-env handoff: the CLI reads the value from the environment
# (common.rs:1055-1085), so the token never appears on a command line.
OPENAI_API_KEY="$(tr -d '\r\n' <"${MAAS_TOKEN_FILE}")"
export OPENAI_API_KEY
[ -n "${OPENAI_API_KEY}" ] || die "MAAS_TOKEN_FILE is empty after stripping newlines"
case "${OPENAI_API_KEY}" in
sk-oai-*) ;;
*)
	OPENAI_API_KEY=""
	unset OPENAI_API_KEY
	die "MaaS inference endpoints accept only API keys with the sk-oai- prefix (see Red Hat OpenShift AI 3.5, Govern LLM access with Models-as-a-Service); regenerate the key"
	;;
esac

if [ "${ROTATE}" -eq 1 ]; then
	log "Refreshing provider ${PROVIDER_NAME} (profile ${PROFILE_ID})"
	openshell provider update "${PROVIDER_NAME}" --credential OPENAI_API_KEY --wait
else
	log "Creating provider ${PROVIDER_NAME} from profile ${PROFILE_ID}"
	openshell provider create \
		--name "${PROVIDER_NAME}" \
		--type "${PROFILE_ID}" \
		--credential OPENAI_API_KEY
fi

OPENAI_API_KEY=""
unset OPENAI_API_KEY

log "Provider ${PROVIDER_NAME} (${PROFILE_ID}) is registered with the gateway."
log "Attach it at sandbox create with --provider ${PROVIDER_NAME} and pass"
log "--env OPENAI_BASE_URL=https://${MAAS_HOST}/v1 (see the agent-ops guide guides/inference-routing-rhoai.md)."
log "Validation: from inside the sandbox run a minimal chat completion for"
log "model ${MAAS_MODEL}; the sandbox sees only a revisioned placeholder in its"
log "OPENAI_API_KEY (openshell:resolve:env:v<N>_...) — send that value verbatim as the"
log "bearer; a hard-coded or unversioned placeholder is rejected by the supervisor"
log "(HTTP 500 credential_unavailable), and the supervisor injects the real token on"
log "allowed requests."
