#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 OpenShell on OpenShift research (repo owner)
#
# configure-openshell-clients.sh — create or update the OpenShell OIDC objects
# in a Red Hat build of Keycloak (RHBK) realm, using the kcadm.sh Admin CLI.
#
# Run this script from a scratch directory: it writes
# secrets/dashboard-client-secret.txt relative to the current directory
# (SECRET_FILE below), so a run from the wrong directory would overwrite
# whatever that path already holds.
#
# Tested against the RHBK 26.6.9 kcadm (keycloak-admin-cli-26.6.9.redhat-00002)
# on 2026-12-10 (observed in our testing (OpenShift 4.22, 2026-12)). That kcadm rejects "--config"
# before the subcommand ("Unknown options: '--config'", exit 2), so every call
# in this script appends the option after the subcommand arguments.
#
# Idempotent: realm roles, groups, clients, protocol mappers and the default
# client scope that carries the realm-roles claim are created when missing and
# reconciled when they already exist. Nothing is deleted.
#
# Objects managed (per docs/reference/keycloak-design.md section 3):
#   realm roles  openshell-admin, openshell-user
#   groups       openshell-admins (carries openshell-admin),
#                openshell-users  (carries openshell-user)
#   clients      openshell-api-<namespace>       public, no login flows
#                openshell-dashboard-<namespace> confidential, standard flow,
#                                                PKCE S256, oauth2-proxy
#                openshell-cli-<namespace>       public, standard flow, PKCE
#                                                S256, loopback redirects only
#                                                (override with CLI_CLIENT_ID;
#                                                the installer expects
#                                                openshell-cli-<namespace> by
#                                                default, install.py
#                                                cli_client_id())
#   mappers      audience mapper (oidc-audience-mapper) on both login clients,
#                targeting openshell-api-<namespace>
#   roles claim  the realm_access.roles claim, emitted by the built-in "realm
#                roles" mapper of the default `roles` client scope
#
# Admin authentication reads the password from KC_ADMIN_PASSWORD_FILE and hands
# it to kcadm.sh as the KC_CLI_PASSWORD environment variable; the value is
# never echoed and never placed on a command line (visible in `ps` output).
#
# Usage: configure-openshell-clients.sh [-h | --help] [--dry-run]
#
# Inputs (environment):
#   KC_URL                 Keycloak base URL (https), e.g. https://keycloak.example.com
#   KC_REALM               Realm to configure, e.g. openshell
#   OPENSHELL_NAMESPACE    Gateway namespace in the client IDs, e.g. openshell-team
#   CONSOLE_HOST           Console route host, e.g. console.apps.example.com
#   KC_ADMIN_USER          Master realm administrator user name
#   KC_ADMIN_PASSWORD_FILE File that holds that administrator's password
#   KC_ADMIN_REALM         Realm the administrator authenticates against
#                          (default: master)
#   KC_CACERT              Optional CA bundle (PEM) that signed the Keycloak
#                          TLS certificate when it is not in the system trust
#                          store. The script wraps the system CA bundle plus
#                          this file into a temporary PKCS12 truststore
#                          (public certificates only) in its private work
#                          directory and hands it to the JVM through KC_OPTS,
#                          which kcadm.sh passes on to java. It is NOT
#                          registered with the Admin CLI's truststore
#                          subcommand: on RHBK 26.6.9 a PEM registered there
#                          makes the next `config credentials` demand a
#                          truststore password (observed in our testing
#                          (OpenShift 4.22, 2026-12)). Must be a PEM bundle
#                          ("-----BEGIN CERTIFICATE-----"); JKS/PKCS12 stores
#                          are refused (security review SR-09). Convert with
#                          `keytool -importkeystore` or
#                          `openssl pkcs12 -in <store> -nokeys` first, or —
#                          simpler — install the CA into the system trust
#                          store and leave KC_CACERT unset.
#   CLI_CLIENT_ID          Optional override for the CLI client id
#                          (default: openshell-cli-${OPENSHELL_NAMESPACE})
#   KCADM                  Optional path to kcadm.sh (default: kcadm.sh on PATH)
#
# Output:
#   secrets/dashboard-client-secret.txt (mode 0600) holds the dashboard client
#   secret fetched from Keycloak. Only the path is printed; the value is not.
#
# Requires: kcadm.sh from a RHBK 26.x installation, python3 (JSON parsing).
# Docs: RHBK 26.6 Server Administration Guide chapter "Admin CLI"
# (Red Hat build of Keycloak 26.6 Server Administration Guide) and RHBK 26.6 Operator Guide
# chapter "Automating a realm import" (RHBK 26.6 Operator Guide).

set -euo pipefail
# Private-by-default file creation; secrets/ and the per-run kcadm config land
# here. Same hardening as the dev guide helper
# (installer/keycloak-dev-guide-create-openshell-clients.sh:33-34).
umask 077

usage() {
	cat <<'EOF'
Usage: configure-openshell-clients.sh [-h | --help] [--dry-run]

Creates or updates the OpenShell OIDC objects (realm roles, groups, clients,
audience mappers, realm-roles claim scope) in a Red Hat build of Keycloak
realm with kcadm.sh, and writes the dashboard client secret to
secrets/dashboard-client-secret.txt (mode 0600).

Required environment:
  KC_URL                 https base URL, e.g. https://keycloak.example.com
  KC_REALM               realm name, e.g. openshell
  OPENSHELL_NAMESPACE    gateway namespace, e.g. openshell-team
  CONSOLE_HOST           console route host, e.g. console.apps.example.com
  KC_ADMIN_USER          master realm administrator
  KC_ADMIN_PASSWORD_FILE file holding that password (never echoed)

Optional environment:
  KC_ADMIN_REALM     realm to authenticate against (default: master)
  KC_CACERT          PEM CA bundle for the Keycloak TLS certificate when
                     it is not in the system trust store; the script wraps
                     the system bundle plus this file into a temporary
                     PKCS12 truststore (public certs only) and hands it to
                     the JVM via KC_OPTS. Must contain
                     "-----BEGIN CERTIFICATE-----"; JKS/PKCS12 stores are
                     refused — they would need a password argument, visible
                     in `ps`. Alternative: install the CA into the system
                     trust store and leave KC_CACERT unset.
  CLI_CLIENT_ID      override for the CLI client id
                     (default: openshell-cli-<OPENSHELL_NAMESPACE>)
  KCADM              path to kcadm.sh (default: kcadm.sh on PATH)

Options:
  -h, --help   show this help
  --dry-run    print the kcadm.sh commands with secrets redacted; run nothing

The run is idempotent and safe to repeat. It never creates users: add people
to the openshell-admins / openshell-users groups (see README.md).
EOF
}

DRY_RUN=false
while [ "$#" -gt 0 ]; do
	case "$1" in
		-h | --help)
			usage
			exit 0
			;;
		--dry-run)
			DRY_RUN=true
			;;
		*)
			echo "error: unknown option: $1" >&2
			usage >&2
			exit 2
			;;
	esac
	shift
done

: "${KC_URL:?set KC_URL, for example https://keycloak.example.com}"
: "${KC_REALM:?set KC_REALM, for example openshell}"
: "${OPENSHELL_NAMESPACE:?set OPENSHELL_NAMESPACE, for example openshell-team}"
: "${CONSOLE_HOST:?set CONSOLE_HOST, for example console.apps.example.com}"
: "${KC_ADMIN_USER:?set KC_ADMIN_USER, a master realm administrator}"
: "${KC_ADMIN_PASSWORD_FILE:?set KC_ADMIN_PASSWORD_FILE to a file holding the admin password}"

KC_ADMIN_REALM="${KC_ADMIN_REALM:-master}"
KCADM="${KCADM:-kcadm.sh}"
API_ID="openshell-api-${OPENSHELL_NAMESPACE}"
DASH_ID="openshell-dashboard-${OPENSHELL_NAMESPACE}"
# The installer expects openshell-cli-<namespace> by default
# (installer/install.py cli_client_id(): oidc.cli_client_id or
# "openshell-cli-<namespace>"); CLI_CLIENT_ID overrides for a realm that
# already carries a differently named CLI client.
CLI_ID="${CLI_CLIENT_ID:-openshell-cli-${OPENSHELL_NAMESPACE}}"
SECRET_FILE="secrets/dashboard-client-secret.txt"

# Both URLs carry credentials or register OAuth origins, so refuse cleartext.
# Reused from installer/keycloak-dev-guide-create-openshell-clients.sh:44-53.
case "$KC_URL" in
	https://?*) ;;
	*)
		echo "error: KC_URL must be an https:// URL." >&2
		exit 1
		;;
esac
case "$CONSOLE_HOST" in
	https://*) CONSOLE_HOST="${CONSOLE_HOST#https://}" ;;
	http://*)
		echo "error: CONSOLE_HOST must not be plain http." >&2
		exit 1
		;;
esac
case "$CONSOLE_HOST" in
	*/*)
		echo "error: CONSOLE_HOST must be a bare host name, not a URL." >&2
		exit 1
		;;
esac
DASH_URL="https://${CONSOLE_HOST}"

WORK_DIR="$(mktemp -d)"
# On exit the whole work directory is deleted, including the temporary
# PKCS12 truststore built from KC_CACERT (truststore.p12), its
# per-certificate input files and its throwaway password file.
trap 'rm -rf "$WORK_DIR"' EXIT
KC_CONFIG="${WORK_DIR}/kcadm.config"
# System trust bundle the temporary PKCS12 truststore is seeded from
# (RHEL/Fedora update-ca-trust output); used only when it exists.
SYSTEM_CA_BUNDLE="${SYSTEM_CA_BUNDLE:-/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem}"
# Set by configure_tls() when KC_CACERT is used; TRUSTSTORE_PW is empty for a
# passwordless store (kept for clarity; the store built here always carries a
# throwaway password, see configure_tls).
TRUSTSTORE_P12=""
TRUSTSTORE_PW=""

# Run one kcadm.sh call against this run's private config file (the Admin CLI
# stores its tokens there; keep it out of $HOME/.keycloak, see
# RHBK 26.6 Server Administration Guide). --config is appended
# AFTER the subcommand: the RHBK 26.6.9 kcadm rejects it before the
# subcommand ("Unknown options: '--config'", exit 2; observed in our testing
# (OpenShift 4.22, 2026-12)), and appending it at the end of the argument list works for every
# call form, including the two-word `config credentials` subcommand. In
# --dry-run mode the command is printed instead, in the same order. No
# argument printed here ever contains a secret value: the admin password
# travels via KC_CLI_PASSWORD, the client secret is only ever received and
# written to a file, never reprinted.
kc() {
	if [ "$DRY_RUN" = true ]; then
		printf 'DRY-RUN: kcadm.sh'
		printf ' %s' "$@"
		printf ' --config %s' "$KC_CONFIG"
		printf '\n'
	else
		"$KCADM" "$@" --config "$KC_CONFIG"
	fi
}

die() {
	echo "error: $1" >&2
	exit 1
}

# GET an Admin REST resource; return 0 when found, 1 when the server said not
# found, and abort on anything else (auth, TLS, network) so a transient error
# is never mistaken for a missing object.
probe_out() {
	local out="$1"
	shift
	local err="${WORK_DIR}/probe.err"
	if kc get "$@" > "$out" 2> "$err"; then
		return 0
	fi
	if grep -qiE 'not found|404' "$err"; then
		return 1
	fi
	echo "error: kcadm.sh failed on GET $*:" >&2
	cat "$err" >&2
	exit 1
}

json_list_has_string() { # <json-file> <value>; 0 when the list contains it
	python3 -c 'import json,sys
items = json.load(open(sys.argv[1]))
sys.exit(0 if any(x == sys.argv[2] for x in items) else 1)' "$1" "$2"
}

# TLS trust material for kcadm.sh on RHBK 26.6.9. Registering a PEM with the
# Admin CLI's truststore subcommand succeeds, but the following
# `config credentials` then fails with "Console is not active, but truststore
# password is required" (observed in our testing (OpenShift 4.22, 2026-12)). Instead, the system
# CA bundle plus KC_CACERT are wrapped into a temporary PKCS12 store holding
# public certificates only, and the store is handed to the JVM through
# KC_OPTS, which kcadm.sh passes on to java.
configure_tls() {
	[ -n "${KC_CACERT:-}" ] || return 0
	[ -r "$KC_CACERT" ] || die "cannot read KC_CACERT: ${KC_CACERT}"
	command -v keytool > /dev/null 2>&1 ||
		die "keytool is required to build the temporary truststore (ships with the same JDK/JRE that runs kcadm.sh)"
	command -v openssl > /dev/null 2>&1 ||
		die "openssl is required to build the temporary truststore"
	# Only PEM bundles are accepted: they carry public certificates and are
	# readable without a password. JKS and PKCS12 input stores are refused —
	# reading them needs a password argument, which another local user could
	# see in `ps` (security review SR-09; the RHBK docs mark password command
	# options "generally not recommended",
	# RHBK 26.6 Server Administration Guide) — and a store can hold
	# private keys. Convert with `keytool -importkeystore` or
	# `openssl pkcs12 -in <store> -nokeys` first, or install the CA into the
	# system trust store and leave KC_CACERT unset.
	if ! grep -q -- '-----BEGIN CERTIFICATE-----' "$KC_CACERT"; then
		die "KC_CACERT must be a PEM bundle (expected '-----BEGIN CERTIFICATE-----' in ${KC_CACERT}); JKS/PKCS12 stores are not supported here — convert them first (keytool -importkeystore, or openssl pkcs12 -in <store> -nokeys), or install the CA into the system trust store and leave KC_CACERT unset"
	fi
	local bundle="${WORK_DIR}/truststore-input.pem"
	local cert_dir="${WORK_DIR}/certs"
	TRUSTSTORE_P12="${WORK_DIR}/truststore.p12"
	# Seed the store with the system trust bundle: setting
	# javax.net.ssl.trustStore REPLACES the JVM's default cacerts instead of
	# merging with it, so the default roots must be carried over. KC_CACERT
	# adds the private CA. Without a system bundle, KC_CACERT alone is used.
	{ cat "$SYSTEM_CA_BUNDLE" 2> /dev/null || true; cat "$KC_CACERT"; } > "$bundle"
	mkdir -p "$cert_dir"
	awk -v out="${cert_dir}/cert" \
		'/-----BEGIN CERTIFICATE-----/{n++; f=out "." n} f != "" {print > f} /-----END CERTIFICATE-----/{close(f); f=""}' \
		"$bundle"
	local n_certs
	n_certs="$(find "$cert_dir" -type f -name 'cert.*' | wc -l)"
	[ "$n_certs" -gt 0 ] || die "no certificates found in ${KC_CACERT} (and ${SYSTEM_CA_BUNDLE})"
	# Throwaway store password, generated per run and handed to keytool
	# through a file (-storepass:file), never as a command-line argument.
	# The password is not a secret: the store holds public CA certificates
	# only, and it is visible in `ps` anyway through java's
	# -Djavax.net.ssl.trustStorePassword property, by design. A passwordless
	# store was tried first (addendum preference) and rejected on evidence:
	# `openssl pkcs12 -export -nokeys -passout pass:` (openssl 3.5.9) builds
	# a PKCS12 that Java loads with zero visible entries — the encrypted
	# certificate bags cannot be read back with an empty password — so the
	# store cannot serve as a truststore (tested 2026-12-10, OpenJDK 25;
	# keytool itself refuses to create passwordless stores).
	local pw_file="${WORK_DIR}/truststore.pw"
	openssl rand -base64 24 > "$pw_file"
	local cert_file i=0
	for cert_file in "${cert_dir}"/cert.*; do
		i=$((i + 1))
		keytool -importcert -noprompt -alias "openshell-ca-${i}" -file "$cert_file" \
			-keystore "$TRUSTSTORE_P12" -storetype PKCS12 \
			-storepass:file "$pw_file" > /dev/null 2>&1 ||
			die "keytool could not import ${cert_file} into the temporary truststore"
	done
	TRUSTSTORE_PW="$(head -n 1 "$pw_file")"
	# Fail here, not at login, if the store did not build correctly.
	keytool -list -keystore "$TRUSTSTORE_P12" -storetype PKCS12 \
		-storepass:file "$pw_file" > /dev/null 2>&1 ||
		die "the temporary PKCS12 truststore did not build correctly"
	# kcadm.sh appends KC_OPTS to its java command line; exporting it here
	# covers the login and every kc() call in this run. The truststore
	# password property is required: without it the JVM falls back to its
	# default password and reads zero certificates from the store.
	export KC_OPTS="${KC_OPTS:-} -Djavax.net.ssl.trustStore=${TRUSTSTORE_P12} -Djavax.net.ssl.trustStoreType=PKCS12 -Djavax.net.ssl.trustStorePassword=${TRUSTSTORE_PW}"
	echo "Using a temporary PKCS12 truststore (public certs only) built from the system CA bundle and KC_CACERT."
}

login() {
	[ -r "$KC_ADMIN_PASSWORD_FILE" ] ||
		die "cannot read KC_ADMIN_PASSWORD_FILE: ${KC_ADMIN_PASSWORD_FILE}"
	# The RHBK 26.6 Admin CLI prompts for the password when --password is
	# omitted, unless KC_CLI_PASSWORD is set
	# (RHBK 26.6 Server Administration Guide). The docs mark password
	# command options as "generally not recommended"
	# (RHBK 26.6 Server Administration Guide), because arguments show up
	# in the process list; an environment assignment does not. The trade-off
	# versus a kcadm prompt is that the script cannot run without the file,
	# which is what non-interactive installs want anyway.
	KC_CLI_PASSWORD="$(cat "$KC_ADMIN_PASSWORD_FILE")"
	[ -n "$KC_CLI_PASSWORD" ] || die "${KC_ADMIN_PASSWORD_FILE} is empty"
	# Assignment-prefix, not an argument: the value stays out of `ps` output.
	# --config appended after the subcommand (RHBK 26.6.9 kcadm rejects it
	# before the subcommand; see kc() above).
	KC_CLI_PASSWORD="$KC_CLI_PASSWORD" "$KCADM" \
		config credentials --server "$KC_URL" --realm "$KC_ADMIN_REALM" \
		--user "$KC_ADMIN_USER" --config "$KC_CONFIG" > /dev/null ||
		die "kcadm.sh could not authenticate ${KC_ADMIN_USER} against ${KC_URL} (realm ${KC_ADMIN_REALM})"
	unset KC_CLI_PASSWORD
}

ensure_realm() {
	# Reused from installer/keycloak-dev-guide-create-openshell-clients.sh:179-192.
	if [ "$DRY_RUN" = true ]; then
		kc get "realms/${KC_REALM}"
		kc create realms -s "realm=${KC_REALM}" -s enabled=true -s displayName=OpenShell
		return 0
	fi
	if probe_out "${WORK_DIR}/realm.json" "realms/${KC_REALM}"; then
		echo "Keeping existing realm ${KC_REALM}."
	else
		echo "Creating realm ${KC_REALM}..."
		kc create realms -s "realm=${KC_REALM}" -s enabled=true -s displayName=OpenShell
	fi
}

ensure_role() { # <role-name>
	local role="$1"
	if [ "$DRY_RUN" = true ]; then
		kc get "roles/${role}" -r "$KC_REALM"
		kc create roles -r "$KC_REALM" -s "name=${role}"
		return 0
	fi
	# Reused from installer/keycloak-dev-guide-create-openshell-clients.sh:194-209.
	if probe_out "${WORK_DIR}/role.json" "roles/${role}" -r "$KC_REALM"; then
		echo "Keeping existing realm role ${role}."
	else
		echo "Creating realm role ${role}..."
		kc create roles -r "$KC_REALM" -s "name=${role}"
	fi
}

group_id() { # <group-name> <groups.json> -> id or empty
	python3 -c 'import json,sys
groups = json.load(open(sys.argv[2]))
match = [g["id"] for g in groups if g.get("name") == sys.argv[1]]
print(match[0] if match else "")' "$1" "$2"
}

group_has_role() { # <group-roles.json> <role-name>
	python3 -c 'import json,sys
roles = json.load(open(sys.argv[1]))
sys.exit(0 if any(r.get("name") == sys.argv[2] for r in roles) else 1)' "$1" "$2"
}

ensure_group_with_role() { # <group-name> <role-name>
	local group="$1" role="$2" gid
	if [ "$DRY_RUN" = true ]; then
		kc get groups -r "$KC_REALM"
		kc create groups -r "$KC_REALM" -s "name=${group}"
		kc get-roles -r "$KC_REALM" --gname "${group}"
		kc add-roles -r "$KC_REALM" --gname "${group}" --rolename "${role}"
		return 0
	fi
	if ! probe_out "${WORK_DIR}/groups.json" groups -r "$KC_REALM"; then
		die "cannot list groups in realm ${KC_REALM}"
	fi
	gid="$(group_id "$group" "${WORK_DIR}/groups.json")"
	if [ -z "$gid" ]; then
		echo "Creating group ${group}..."
		# Documented group operations: create groups, get groups
		# (RHBK 26.6 Server Administration Guide).
		kc create groups -r "$KC_REALM" -s "name=${group}"
		probe_out "${WORK_DIR}/groups.json" groups -r "$KC_REALM" ||
			die "cannot list groups in realm ${KC_REALM} after creation"
		gid="$(group_id "$group" "${WORK_DIR}/groups.json")"
		[ -n "$gid" ] || die "group ${group} not found after creation"
	else
		echo "Keeping existing group ${group}."
	fi
	# get-roles lists the roles assigned to a group
	# (RHBK 26.6 Server Administration Guide); check before adding so a
	# re-run does not trip a duplicate-mapping conflict.
	if kc get-roles -r "$KC_REALM" --gname "${group}" > "${WORK_DIR}/grouproles.json" 2> "${WORK_DIR}/probe.err"; then
		if group_has_role "${WORK_DIR}/grouproles.json" "$role"; then
			echo "Keeping existing role ${role} on group ${group}."
			return 0
		fi
	else
		die "cannot read role mappings of group ${group}: $(cat "${WORK_DIR}/probe.err")"
	fi
	echo "Adding realm role ${role} to group ${group}..."
	# add-roles with --gname adds realm roles to a group (realm roles need no
	# --cclientid) — RHBK 26.6 Server Administration Guide.
	kc add-roles -r "$KC_REALM" --gname "${group}" --rolename "${role}"
}

client_uuid() { # <clientId> -> uuid or empty
	# Reused from installer/keycloak-dev-guide-create-openshell-clients.sh:212-216
	# (lookup by clientId); documented as
	# kcadm.sh get clients -r <realm> --fields id,clientId
	# (RHBK 26.6 Server Administration Guide).
	if ! probe_out "${WORK_DIR}/clients.json" clients -r "$KC_REALM" --fields id,clientId; then
		return 0
	fi
	python3 -c 'import json,sys
clients = json.load(open(sys.argv[2]))
match = [c["id"] for c in clients if c.get("clientId") == sys.argv[1]]
print(match[0] if match else "")' "$1" "${WORK_DIR}/clients.json"
}

mapper_list_has_audience() { # <mappers.json> <audience>; 0 when present
	# Detection by mapper config, not by mapper name; reused from
	# installer/keycloak-dev-guide-create-openshell-clients.sh:217-222.
	python3 -c 'import json,sys
mappers = json.load(open(sys.argv[1]))
sys.exit(0 if any(m.get("protocolMapper") == "oidc-audience-mapper" and (m.get("config") or {}).get("included.client.audience") == sys.argv[2] for m in mappers) else 1)' "$1" "$2"
}

ensure_audience_mapper() { # <client-uuid> <client-label>
	# Reused from installer/keycloak-dev-guide-create-openshell-clients.sh:223-236:
	# an oidc-audience-mapper that adds the API client id to the access token
	# only. Required because the gateway checks aud == openshell-api-<ns>
	# (installer/keycloak-dev-guide.md:340-342).
	local uuid="$1" label="$2"
	local create_args=(
		create "clients/${uuid}/protocol-mappers/models" -r "$KC_REALM"
		-s name=openshell-api-audience
		-s protocol=openid-connect
		-s protocolMapper=oidc-audience-mapper
		-s "config={\"included.client.audience\":\"${API_ID}\",\"id.token.claim\":\"false\",\"access.token.claim\":\"true\"}"
	)
	if [ "$DRY_RUN" = true ]; then
		kc get "clients/${uuid}/protocol-mappers/models" -r "$KC_REALM"
		kc "${create_args[@]}"
		return 0
	fi
	if ! kc get "clients/${uuid}/protocol-mappers/models" -r "$KC_REALM" > "${WORK_DIR}/mappers.json" 2> "${WORK_DIR}/probe.err"; then
		die "cannot list protocol mappers of ${label}: $(cat "${WORK_DIR}/probe.err")"
	fi
	if mapper_list_has_audience "${WORK_DIR}/mappers.json" "$API_ID"; then
		echo "Keeping existing audience mapper on ${label}."
		return 0
	fi
	echo "Adding audience mapper to ${label}..."
	kc "${create_args[@]}"
}

ensure_roles_claim() { # <client-uuid> <client-label>
	# The realm_access.roles claim (the installer's oidc.roles_claim) is
	# emitted by the built-in "realm roles" mapper of the default `roles`
	# client scope. Keycloak attaches realm default client scopes to new
	# clients, but a realm whose defaults were trimmed would silently drop
	# realm_access.roles, so the script pins the scope onto both login
	# clients. The scope itself is not created or modified here.
	local uuid="$1" label="$2"
	if [ "$DRY_RUN" = true ]; then
		kc get "clients/${uuid}" -r "$KC_REALM" --fields clientId,defaultClientScopes
		kc get client-scopes -r "$KC_REALM"
		kc update "clients/${uuid}/default-client-scopes/<id-of-the-roles-scope>" -r "$KC_REALM"
		return 0
	fi
	if ! kc get "clients/${uuid}" -r "$KC_REALM" > "${WORK_DIR}/client.json" 2> "${WORK_DIR}/probe.err"; then
		die "cannot read client ${label}: $(cat "${WORK_DIR}/probe.err")"
	fi
	if python3 -c 'import json,sys
client = json.load(open(sys.argv[1]))
sys.exit(0 if "roles" in (client.get("defaultClientScopes") or []) else 1)' "${WORK_DIR}/client.json"; then
		echo "Keeping the roles default client scope on ${label}."
		return 0
	fi
	if ! probe_out "${WORK_DIR}/scopes.json" client-scopes -r "$KC_REALM"; then
		die "cannot list client scopes of realm ${KC_REALM}"
	fi
	local scope_id
	scope_id="$(python3 -c 'import json,sys
scopes = json.load(open(sys.argv[1]))
match = [s["id"] for s in scopes if s.get("name") == "roles"]
print(match[0] if match else "")' "${WORK_DIR}/scopes.json")"
	[ -n "$scope_id" ] ||
		die "realm ${KC_REALM} has no 'roles' client scope; restore it (Realm settings -> Client scopes) so login tokens carry realm_access.roles"
	echo "Attaching the roles default client scope to ${label}..."
	# Admin REST "add a default client scope to a client" mapping
	# (PUT clients/{uuid}/default-client-scopes/{scopeId}); the update command
	# pattern is documented in RHBK 26.6 Server Administration Guide.
	kc update "clients/${uuid}/default-client-scopes/${scope_id}" -r "$KC_REALM"
}

ensure_api_client() {
	if [ "$DRY_RUN" = true ]; then
		kc get clients -r "$KC_REALM" --fields id,clientId
		kc create clients -r "$KC_REALM" -s "clientId=${API_ID}" -s enabled=true \
			-s protocol=openid-connect -s publicClient=true \
			-s standardFlowEnabled=false -s directAccessGrantsEnabled=false
		return 0
	fi
	local uuid
	uuid="$(client_uuid "$API_ID")"
	if [ -z "$uuid" ]; then
		echo "Creating API audience client ${API_ID}..."
		# Shape reused from
		# installer/keycloak-dev-guide-create-openshell-clients.sh:238-246.
		# Newer Keycloak removed the bearer-only toggle; a public client with
		# every login flow disabled is the equivalent used by the dev guide.
		kc create clients -r "$KC_REALM" -s "clientId=${API_ID}" -s enabled=true \
			-s protocol=openid-connect -s publicClient=true \
			-s standardFlowEnabled=false -s directAccessGrantsEnabled=false
		uuid="$(client_uuid "$API_ID")"
		[ -n "$uuid" ] || die "client ${API_ID} not found after creation"
	else
		echo "Keeping existing API audience client ${API_ID}."
	fi
	# Reconcile the login flows so a client that was enabled by hand cannot
	# silently start accepting logins (create-or-update contract).
	kc update "clients/${uuid}" -r "$KC_REALM" -s publicClient=true \
		-s standardFlowEnabled=false -s directAccessGrantsEnabled=false
}

ensure_dashboard_client() {
	if [ "$DRY_RUN" = true ]; then
		kc get clients -r "$KC_REALM" --fields id,clientId
		kc create clients -r "$KC_REALM" -s "clientId=${DASH_ID}" -s enabled=true \
			-s protocol=openid-connect -s publicClient=false \
			-s standardFlowEnabled=true -s directAccessGrantsEnabled=false \
			-s "rootUrl=${DASH_URL}" -s "baseUrl=${DASH_URL}" \
			-s "redirectUris=[\"${DASH_URL}/oauth2/callback\"]" \
			-s "webOrigins=[\"${DASH_URL}\"]" \
			-s "attributes={\"post.logout.redirect.uris\":\"${DASH_URL}/*\",\"pkce.code.challenge.method\":\"S256\"}"
		kc get "clients/<dashboard-uuid>" -r "$KC_REALM"
		kc update "clients/<dashboard-uuid>" -r "$KC_REALM" \
			-s "redirectUris=[\"${DASH_URL}/oauth2/callback\"]" \
			-s "webOrigins=[\"${DASH_URL}\"]" \
			-s "attributes={\"post.logout.redirect.uris\":\"${DASH_URL}/*\",\"pkce.code.challenge.method\":\"S256\"}" \
			-s "rootUrl=${DASH_URL}" -s "baseUrl=${DASH_URL}"
		ensure_audience_mapper "<dashboard-uuid>" "$DASH_ID"
		ensure_roles_claim "<dashboard-uuid>" "$DASH_ID"
		return 0
	fi
	local uuid
	uuid="$(client_uuid "$DASH_ID")"
	if [ -z "$uuid" ]; then
		echo "Creating dashboard client ${DASH_ID}..."
		# Shape reused from
		# installer/keycloak-dev-guide-create-openshell-clients.sh:251-256
		# (confidential, standard flow only, PKCE S256, one callback URL,
		# post-logout attribute), with rootUrl/baseUrl from the console steps
		# (installer/keycloak-dev-guide.md:305). No secret here: Keycloak
		# generates one, which the script fetches at the end.
		kc create clients -r "$KC_REALM" -s "clientId=${DASH_ID}" -s enabled=true \
			-s protocol=openid-connect -s publicClient=false \
			-s standardFlowEnabled=true -s directAccessGrantsEnabled=false \
			-s "rootUrl=${DASH_URL}" -s "baseUrl=${DASH_URL}" \
			-s "redirectUris=[\"${DASH_URL}/oauth2/callback\"]" \
			-s "webOrigins=[\"${DASH_URL}\"]" \
			-s "attributes={\"post.logout.redirect.uris\":\"${DASH_URL}/*\",\"pkce.code.challenge.method\":\"S256\"}"
		uuid="$(client_uuid "$DASH_ID")"
		[ -n "$uuid" ] || die "client ${DASH_ID} not found after creation"
	else
		echo "Reconciling dashboard client ${DASH_ID} redirect settings..."
	fi
	# Reconcile loop equivalent to
	# installer/keycloak-dev-guide-create-openshell-clients.sh:260-295 (which
	# GETs the client, edits it and PUTs it back); updating just the
	# redirect-related fields has the same idempotent effect
	# (RHBK 26.6 Server Administration Guide).
	kc update "clients/${uuid}" -r "$KC_REALM" \
		-s "redirectUris=[\"${DASH_URL}/oauth2/callback\"]" \
		-s "webOrigins=[\"${DASH_URL}\"]" \
		-s "attributes={\"post.logout.redirect.uris\":\"${DASH_URL}/*\",\"pkce.code.challenge.method\":\"S256\"}" \
		-s "rootUrl=${DASH_URL}" -s "baseUrl=${DASH_URL}"
	ensure_audience_mapper "$uuid" "$DASH_ID"
	ensure_roles_claim "$uuid" "$DASH_ID"
	DASH_UUID="$uuid"
}

ensure_cli_client() {
	if [ "$DRY_RUN" = true ]; then
		kc get clients -r "$KC_REALM" --fields id,clientId
		kc create clients -r "$KC_REALM" -s "clientId=${CLI_ID}" -s enabled=true \
			-s protocol=openid-connect -s publicClient=true \
			-s standardFlowEnabled=true -s directAccessGrantsEnabled=false \
			-s "redirectUris=[\"http://127.0.0.1/*\",\"http://localhost/*\"]" \
			-s "attributes={\"pkce.code.challenge.method\":\"S256\"}"
		ensure_audience_mapper "<cli-uuid>" "$CLI_ID"
		ensure_roles_claim "<cli-uuid>" "$CLI_ID"
		return 0
	fi
	local uuid
	uuid="$(client_uuid "$CLI_ID")"
	if [ -z "$uuid" ]; then
		echo "Creating CLI client ${CLI_ID}..."
		# Shape reused from
		# installer/keycloak-dev-guide-create-openshell-clients.sh:301-306:
		# public, standard flow, PKCE S256, loopback-only redirects, no direct
		# access grants, no implicit flow, no device grant (device codes on a
		# public client can be used for phishing;
		# installer/keycloak-dev-guide.md:326-329).
		kc create clients -r "$KC_REALM" -s "clientId=${CLI_ID}" -s enabled=true \
			-s protocol=openid-connect -s publicClient=true \
			-s standardFlowEnabled=true -s directAccessGrantsEnabled=false \
			-s "redirectUris=[\"http://127.0.0.1/*\",\"http://localhost/*\"]" \
			-s "attributes={\"pkce.code.challenge.method\":\"S256\"}"
		uuid="$(client_uuid "$CLI_ID")"
		[ -n "$uuid" ] || die "client ${CLI_ID} not found after creation"
	else
		echo "Reconciling CLI client ${CLI_ID}..."
		kc update "clients/${uuid}" -r "$KC_REALM" \
			-s publicClient=true -s standardFlowEnabled=true \
			-s directAccessGrantsEnabled=false \
			-s "redirectUris=[\"http://127.0.0.1/*\",\"http://localhost/*\"]" \
			-s "attributes={\"pkce.code.challenge.method\":\"S256\"}"
	fi
	# Guard reused from
	# installer/keycloak-dev-guide-create-openshell-clients.sh:313-322: a
	# shared CLI client that collects audiences for several gateways lets
	# tokens from one gateway authenticate at another. Refuse to add a second
	# audience; use one realm per trust boundary instead
	# (installer/keycloak-dev-guide.md:37-40).
	if ! kc get "clients/${uuid}/protocol-mappers/models" -r "$KC_REALM" > "${WORK_DIR}/mappers.json" 2> "${WORK_DIR}/probe.err"; then
		die "cannot list protocol mappers of ${CLI_ID}: $(cat "${WORK_DIR}/probe.err")"
	fi
	if python3 -c 'import json,sys
mappers = json.load(open(sys.argv[1]))
sys.exit(0 if any((m.get("protocolMapper") == "oidc-audience-mapper" and (m.get("config") or {}).get("included.client.audience") or "") != sys.argv[2] for m in mappers) else 1)' "${WORK_DIR}/mappers.json" "$API_ID"; then
	echo "warning: ${CLI_ID} already carries an audience for another gateway; not adding ${API_ID}." >&2
	echo "warning: give each trust boundary its own realm (installer/keycloak-dev-guide.md:37-40)." >&2
	return 0
	fi
	ensure_audience_mapper "$uuid" "$CLI_ID"
	ensure_roles_claim "$uuid" "$CLI_ID"
}

fetch_dashboard_secret() {
	if [ "$DRY_RUN" = true ]; then
		echo "DRY-RUN: mkdir -p secrets (mode 0700)"
		echo "DRY-RUN: kcadm.sh get clients/<dashboard-uuid>/client-secret -r ${KC_REALM} --config ${KC_CONFIG}"
		echo "DRY-RUN: write the value from that response to ${SECRET_FILE} (mode 0600; value not printed)"
		return 0
	fi
	mkdir -p secrets
	chmod 700 secrets
	[ -n "$DASH_UUID" ] || die "dashboard client was not configured in this run"
	# Reused from installer/keycloak-dev-guide-create-openshell-clients.sh:324-335:
	# read the generated secret once (RHBK 26.6 Server Administration Guide),
	# stage it in the private work dir, then move it into place. umask 077 plus
	# the explicit chmods give dir 0700 and file 0600. Only the path is printed.
	if ! kc get "clients/${DASH_UUID}/client-secret" -r "$KC_REALM" > "${WORK_DIR}/secret.json" 2> "${WORK_DIR}/probe.err"; then
		die "cannot read the client secret of ${DASH_ID}: $(cat "${WORK_DIR}/probe.err")"
	fi
	python3 -c 'import json,sys
secret = json.load(open(sys.argv[1])).get("value", "")
sys.stdout.write(secret)' "${WORK_DIR}/secret.json" > "${WORK_DIR}/dashboard-client-secret.txt"
	[ -s "${WORK_DIR}/dashboard-client-secret.txt" ] ||
		die "Keycloak returned an empty client secret for ${DASH_ID}"
	chmod 600 "${WORK_DIR}/dashboard-client-secret.txt"
	mv -f "${WORK_DIR}/dashboard-client-secret.txt" "$SECRET_FILE"
	chmod 600 "$SECRET_FILE"
	echo "Dashboard client secret written to ${SECRET_FILE}"
}

main() {
	echo "Configuring OpenShell OIDC objects:"
	echo "  Keycloak:     ${KC_URL}"
	echo "  Realm:        ${KC_REALM} (created if missing)"
	echo "  Namespace:    ${OPENSHELL_NAMESPACE}"
	echo "  Console host: ${CONSOLE_HOST}"
	echo "  Admin user:   ${KC_ADMIN_USER} (realm ${KC_ADMIN_REALM})"
	echo "  Audience:     ${API_ID}"
	echo "  Dashboard:    ${DASH_ID} (callback ${DASH_URL}/oauth2/callback)"
	echo "  CLI:          ${CLI_ID} (public, PKCE)"
	echo "  Secret file:  ${SECRET_FILE}"
	if [ "$DRY_RUN" = true ]; then
		echo "Dry run: nothing will be changed or read from the server; the commands"
		echo "below assume a fresh realm. On an existing realm the GET probes find"
		echo "the objects and the create/update steps become keep/reconcile steps."
	fi

	if [ "$DRY_RUN" = true ]; then
		if [ -n "${KC_CACERT:-}" ]; then
			echo "DRY-RUN: keytool -importcert -storetype PKCS12 (one call per certificate): build the temporary ${WORK_DIR}/truststore.p12 from ${SYSTEM_CA_BUNDLE} + ${KC_CACERT} (public certs only; throwaway store password passed to keytool via -storepass:file)"
			echo "DRY-RUN: export KC_OPTS=\"\${KC_OPTS:-} -Djavax.net.ssl.trustStore=${WORK_DIR}/truststore.p12 -Djavax.net.ssl.trustStoreType=PKCS12 -Djavax.net.ssl.trustStorePassword=<throwaway, public certs only>\" (every kcadm.sh call below inherits this)"
		fi
		echo "DRY-RUN: (login) KC_CLI_PASSWORD=<redacted> kcadm.sh config credentials --server ${KC_URL} --realm ${KC_ADMIN_REALM} --user ${KC_ADMIN_USER} --config ${KC_CONFIG}"
	else
		command -v "$KCADM" > /dev/null 2>&1 ||
			die "kcadm.sh not found on PATH; install the RHBK 26.x Admin CLI or set KCADM"
		command -v python3 > /dev/null 2>&1 ||
			die "python3 is required for JSON parsing"
		configure_tls
		login
	fi

	ensure_realm
	ensure_role openshell-admin
	ensure_role openshell-user
	ensure_group_with_role openshell-admins openshell-admin
	ensure_group_with_role openshell-users openshell-user
	ensure_api_client
	ensure_dashboard_client
	ensure_cli_client
	fetch_dashboard_secret

	if [ "$DRY_RUN" = true ]; then
		echo "Dry run complete; nothing was changed."
	else
		echo "Done. Pass the OIDC values to the installer as described in README.md."
	fi
}

main "$@"
