# OpenShell Keycloak configuration

This directory configures OpenShell OIDC access on an existing **Red Hat build
of Keycloak (RHBK) 26.x** server. It holds:

| File | Purpose |
|---|---|
| `configure-openshell-clients.sh` | Idempotent create-or-update of roles, groups, clients and mappers via `kcadm.sh`; writes the dashboard client secret to `secrets/` |
| `realm-import.yaml` | `KeycloakRealmImport` CR for a **new** `openshell` realm on an operator-managed Keycloak; no secrets |
| `dry-run.txt` | Saved example output of `configure-openshell-clients.sh --dry-run` |
| `DESIGN-keycloak.md` | Design decisions behind these objects |

No secrets, real hostnames or customer names belong in committed files
(`DESIGN.md:76-77`); examples use `keycloak.example.com` and
`console.apps.example.com`. `secrets/` is git-ignored at the repo root.

## Which method when

| Situation | Use |
|---|---|
| Realm already exists (corporate realm, or a realm the CR imported earlier) | `configure-openshell-clients.sh` |
| Brand-new dedicated `openshell` realm on an instance managed by the RHBK operator | `realm-import.yaml`, then the script for day-2 changes |
| Any change to an existing realm (new namespace -> new client IDs) | `configure-openshell-clients.sh` |

The deciding fact, from the RHBK 26.6 operator guide
(`docs-rhbk-operator-guide.txt:905-907`):

> If a Realm with the same name already exists in Red Hat build of Keycloak, it
> will not be overwritten.
>
> The Realm Import CR only supports creation of new realms and does not update
> or delete those. Changes to the realm performed directly on Red Hat build of
> Keycloak are not synced back in the CR.

So `KeycloakRealmImport` is one-shot: it can create the `openshell` realm but
cannot reconcile it later. The operator guide also says to delete the CR after
a successful import so it cleans up its import Job and Pod
(`docs-rhbk-operator-guide.txt:909`). The script is safe to re-run at any time.

## Objects managed (both methods)

Per `DESIGN-keycloak.md` section 3, exactly what the installer's `oidc` block
needs (`installer/config-examples/config.example-rhoai-3.6-postgresql-keycloak.json`):

- Realm roles `openshell-admin`, `openshell-user` — realm-wide
  (`installer/keycloak-dev-guide.md:37-40`), so keep one realm per trust
  boundary.
- Groups `openshell-admins` (carries `openshell-admin`) and `openshell-users`
  (carries `openshell-user`); membership is how people get roles.
- Clients, all `protocol: openid-connect`:
  - `openshell-api-<namespace>`: public, every login flow off. Exists only so
    the audience mapper has a target (`installer/keycloak-dev-guide.md:291-297`).
  - `openshell-dashboard-<namespace>`: confidential, standard flow only, PKCE
    S256, redirect `https://console.apps.example.com/oauth2/callback`, web
    origin and post-logout `https://console.apps.example.com`
    (`installer/keycloak-dev-guide.md:301-316`).
  - `openshell-cli-<namespace>`: public, standard flow, PKCE S256, redirect
    URIs `http://127.0.0.1/*` and `http://localhost/*` only, no direct access
    grants, no implicit flow, no device grant
    (`installer/keycloak-dev-guide.md:318-333`; the installer resolves the
    CLI client id to `openshell-cli-<namespace>` by default —
    `install.py` `cli_client_id()` — overridable per install with
    `oidc.cli_client_id`, and in the script with `CLI_CLIENT_ID`).
- Audience mapper (`oidc-audience-mapper`, access token only) on both login
  clients, adding `openshell-api-<namespace>` — required because the gateway
  checks `aud` against `oidc.audience` (`installer/keycloak-dev-guide.md:340-342`).
- The `realm_access.roles` claim (the installer's `roles_claim`), emitted by
  the built-in "realm roles" mapper of the default `roles` client scope.

## Method 1: configure-openshell-clients.sh (existing realm)

Requires `kcadm.sh` from a RHBK 26.x installation (`bin/kcadm.sh`,
`docs-rhbk-server-admin-guide-26-6.txt:14020-14026`) and `python3` for JSON
parsing. Nothing is run against a cluster or server by this repository; the
script itself is what an operator runs. Run it from a scratch directory: it
writes `secrets/dashboard-client-secret.txt` relative to the current
directory. Tested against the RHBK 26.6.9 kcadm
(`keycloak-admin-cli-26.6.9.redhat-00002`) on 2026-12-10 (FINDINGS.md
section 22, L-T11); that kcadm rejects `--config` before the subcommand, so
the script appends the option after the subcommand arguments on every call.

```shell
export KC_URL='https://keycloak.example.com'
export KC_REALM='openshell'
export OPENSHELL_NAMESPACE='openshell-team'   # matches the gateway namespace
export CONSOLE_HOST='console.apps.example.com'
export KC_ADMIN_USER='openshell-admin'
umask 077
printf '%s\n' '<admin password>' > /run/openshell-kc-admin-pw   # or any 0600 file
export KC_ADMIN_PASSWORD_FILE=/run/openshell-kc-admin-pw
# Optional, when the Keycloak TLS certificate is not in the system trust store:
# export KC_CACERT=/path/to/ingress-ca.crt

./configure-openshell-clients.sh --dry-run   # inspect first; see dry-run.txt
./configure-openshell-clients.sh
```

Output: `secrets/dashboard-client-secret.txt` (dir 0700, file 0600). Only the
path is printed; the value is never echoed.

How the password is handled: `kcadm.sh config credentials` is called without
`--password`; the RHBK 26.6 Admin CLI then takes the password from the
`KC_CLI_PASSWORD` environment variable
(`docs-rhbk-server-admin-guide-26-6.txt:14085`). The docs call password
command options "generally not recommended"
(`docs-rhbk-server-admin-guide-26-6.txt:14057`) because arguments are visible
in the process list; an environment assignment is not. Trade-off versus
letting kcadm prompt: the script needs the password file up front, which is
what non-interactive installs want. The file is read once, and the value is
never echoed, never logged, and never passed as a command argument.

Idempotency: every object is probed first (GET), created only when missing,
and reconciled to the design values otherwise (dashboard redirect settings,
login-flow flags, default client scopes, audience mappers). Nothing is
deleted, and users are never created or modified.

`KC_CACERT` (when set) is wrapped — together with the system CA bundle — into
a temporary PKCS12 truststore holding public certificates only, and that
store is handed to the JVM with
`KC_OPTS="-Djavax.net.ssl.trustStore=<p12> -Djavax.net.ssl.trustStoreType=PKCS12 -Djavax.net.ssl.trustStorePassword=<throwaway>"`,
which `kcadm.sh` passes on to java; the store is deleted with the script's
work directory on exit. It **must be a PEM bundle** (the script checks for
`-----BEGIN CERTIFICATE-----` and refuses anything else). JKS/PKCS12 stores
are deliberately not accepted as input: reading them needs a password
argument, which is visible in `ps` output to other local users (security
review SR-09; the RHBK docs mark password command options "generally not
recommended", `docs-rhbk-server-admin-guide-26-6.txt:14057`). Convert a
store to PEM first (`keytool -importkeystore`, or
`openssl pkcs12 -in <store> -nokeys`).

Why not `kcadm.sh config truststore` with the PEM: on RHBK 26.6.9 that call
succeeds, but the next `config credentials` fails with "Console is not
active, but truststore password is required" (FINDINGS.md section 22, L-T11).
The store password itself exists because a passwordless PKCS12 does not
work: a store built with `openssl pkcs12 -export -nokeys -passout pass:`
(openssl 3.5.9) loads in Java with zero visible entries (tested 2026-12-10,
OpenJDK 25), so the store is built with `keytool -importcert` and a throwaway
password generated per run, passed to keytool through a file
(`-storepass:file`), never as a command-line argument. The password protects
nothing — the store holds public CA certificates only — and it is visible in
`ps` through the java property by design. The system bundle is included
because setting `javax.net.ssl.trustStore` replaces (not merges) the JVM's
default cacerts.

Alternative, often simpler: install the ingress CA into the system trust
store (RHEL: copy the PEM to `/etc/pki/ca-trust/source/anchors/` and run
`update-ca-trust extract`) and leave `KC_CACERT` unset; kcadm.sh then uses
the JVM defaults. The KC_OPTS mechanism itself was what the live L-T11 run
used successfully; the in-script store build is verified by a local store
build + JDK trust-manager load test, not against a live Keycloak.

## Method 2: realm-import.yaml (new realm)

Prerequisite: the RHBK operator manages a `Keycloak` CR named `keycloak` in
the target namespace (the dev guide deploys one,
`installer/keycloak-dev-guide.md:189-221`; production instances normally
already have one). The import CR must live in the **same namespace** as that
CR (`docs-rhbk-operator-guide.txt:917-920`).

```shell
# replace the console host, then apply
oc apply -n keycloak -f realm-import.yaml
oc get keycloakrealmimports/openshell-realm-import \
  -o go-template='{{range .status.conditions}}CONDITION: {{.type}} STATUS: {{.status}} {{.message}}{{"\n"}}{{end}}'
# Done=true, HasErrors=false -> delete the CR (operator cleans up its Job/Pod)
oc -n keycloak delete keycloakrealmimport openshell-realm-import
```

The dashboard client is created **without a secret**, so Keycloak generates
one. Read it once and put it where the installer expects it
(`docs-rhbk-server-admin-guide-26-6.txt:14434`):

```shell
DASH_UUID="$(kcadm.sh config credentials --server "$KC_URL" --realm master --user "$KC_ADMIN_USER" >/dev/null; \
  kcadm.sh get clients -r openshell --fields id,clientId | jq -r '.[] | select(.clientId=="openshell-dashboard-openshell-team") | .id')"
kcadm.sh get "clients/${DASH_UUID}/client-secret" -r openshell \
  | jq -r .value > secrets/dashboard-client-secret.txt   # secrets/ is mode 0700
chmod 600 secrets/dashboard-client-secret.txt
```

For later changes (new namespace, role changes), switch to the script: it
probes first and reconciles what the CR created instead of duplicating it.

`realm-import.yaml` also pins the token lifetimes from `DESIGN-keycloak.md`
section 4; adjust before applying if the customer's policy differs.

## CA for `ca_file`, and issuer verification

Private PKI is normal on air-gapped clusters
(`DESIGN-keycloak.md:19`). The Keycloak Route is edge-terminated by the
OpenShift router, so its certificate is signed by the **ingress CA**:

```shell
oc -n openshift-config-managed get configmap default-ingress-cert \
  -o jsonpath='{.data.ca-bundle\.crt}' > ingress-ca.crt
```

(same export the dev guide uses, `installer/keycloak-dev-guide.md:369-372`).
If Keycloak is served by a certificate from another CA, export that CA
instead. `ingress-ca.crt` is the value for the installer's `oidc.ca_file`.

Verify the issuer before wiring it into the installer:

```shell
curl --cacert ingress-ca.crt \
  'https://keycloak.example.com/realms/openshell/.well-known/openid-configuration' \
  | jq -r .issuer
# expected: https://keycloak.example.com/realms/openshell
```

`oidc.issuer` must match this string exactly. The same CA (as `KC_CACERT`)
also serves for kcadm.sh's TLS trust (see Method 1: a temporary PKCS12
truststore passed to the JVM with `KC_OPTS`).

## Outputs -> installer `oidc` block

| `oidc` field | Where it comes from |
|---|---|
| `provider` | Fixed: `keycloak-oidc` |
| `issuer` | `KC_URL` + `/realms/` + `KC_REALM` (verify with the `curl` above) |
| `client_id` | `openshell-dashboard-<OPENSHELL_NAMESPACE>` (the script's/CR's dashboard client) |
| `client_secret_file` | `secrets/dashboard-client-secret.txt` (script output; or fetched once after the CR import) |
| `ca_file` | `ingress-ca.crt` from `openshift-config-managed/default-ingress-cert` (or the CA that signed the Keycloak route) |
| `audience` | `openshell-api-<OPENSHELL_NAMESPACE>` (target of the audience mappers) |
| `roles_claim` | `realm_access.roles` (default `roles` client scope; checked/pinned by the script) |
| `admin_role` | `openshell-admin` (realm role, carried by group `openshell-admins`) |
| `user_role` | `openshell-user` (realm role, carried by group `openshell-users`) |
| `allowed_roles` | `["openshell-admin", "openshell-user"]` |
| `scope` | `openid email profile` (nothing here changes scopes) |

## Adding users via groups

The script and the CR never create users. Add people to the groups, never to
the roles directly (`DESIGN-keycloak.md:27-28`):

- Console: **Users** -> create/enable user, **Email verified** on (oauth2-proxy
  rejects unverified email, `installer/keycloak-dev-guide.md:516-518`) ->
  **Groups** -> **Join Group** -> `openshell-admins` or `openshell-users`
  (console steps: `docs-rhbk-server-admin-guide-26-6.txt:5554-5562`).
- CLI: `kcadm.sh update users/USER_ID/groups/GROUP_ID -r openshell -s ...`
  (`docs-rhbk-server-admin-guide-26-6.txt:14620-14623`).

Users inherit the group's role
(`docs-rhbk-server-admin-guide-26-6.txt:2103`), which lands in
`realm_access.roles` on the next token. Groups may also come from LDAP/AD
federation; the objects here do not depend on how membership arrives.

## Token lifetime settings

Design values (`DESIGN-keycloak.md:37`): access token 5 min, SSO idle 30 min,
SSO max 10 h; the customer may tighten them. Set in the admin console
(**Realm settings** -> **Sessions**/**Tokens**) or in `realm-import.yaml`
(`ssoSessionIdleTimeout: 1800`, `ssoSessionMaxLifespan: 36000`,
`accessTokenLifespan: 300`); the fields are documented at
`docs-rhbk-server-admin-guide-26-6.txt:5229` (SSO Session Idle), `:5235`
(SSO Session Max) and `:5331` (Access Token Lifespan). The script deliberately
does **not** touch lifetimes: on an existing realm that is the customer's
policy, not ours. The CLI gets no offline tokens unless the customer asks for
long CLI sessions (`DESIGN-keycloak.md:38`).

## Differences from the dev guide

Line-by-line against `installer/keycloak-dev-guide.md` and
`installer/keycloak-dev-guide-create-openshell-clients.sh` (cited as
`keycloak-dev-guide*.md/.sh:N`):

1. **No Keycloak/PostgreSQL deployment.** The dev guide deploys both and uses
   the operator's temporary `temp-admin` bootstrap user
   (`keycloak-dev-guide.md:42-113`, `:223-238`). Our files configure an
   existing RHBK instance and never create workloads or bootstrap users.
   Reason: production use of the customer's Keycloak (`DESIGN-keycloak.md:24-26`).
2. **Admin authentication.** The helper prompts, or takes
   `KEYCLOAK_ADMIN_PASSWORD` in the script's environment
   (`keycloak-dev-guide-create-openshell-clients.sh:126-141`). We read a file
   and hand the value to kcadm.sh as `KC_CLI_PASSWORD`
   (`docs-rhbk-server-admin-guide-26-6.txt:14085`), so the password is never a
   command-line argument and never sits in the whole script's environment.
3. **HTTP client.** The helper calls the Admin REST API with `curl` and a
   hand-built Bearer header
   (`keycloak-dev-guide-create-openshell-clients.sh:146-176`). We use
   `kcadm.sh`, the supported Admin CLI, which manages the token and refresh in
   a private per-run config file (`--config`,
   `docs-rhbk-server-admin-guide-26-6.txt:14073-14088`) instead of the default
   `~/.keycloak/kcadm.config`.
4. **CLI client ID.** The dev guide uses `openshell-cli-${NS}`
   (`keycloak-dev-guide.md:22`, `:324`) so each gateway gets its own
   audience, and the installer resolves the CLI client id the same way
   (`install.py` `cli_client_id()`: `oidc.cli_client_id` or
   `openshell-cli-<namespace>`). The script's default was a shared
   `openshell-cli` (`DESIGN-keycloak.md:33`) and now matches the installer:
   `openshell-cli-${OPENSHELL_NAMESPACE}`, overridable with the optional
   `CLI_CLIENT_ID` environment variable for a realm that already carries a
   differently named CLI client. The helper's shared-CLI guard still fires
   when a client already carries another gateway's audience and refuses to
   add a second one
   (`keycloak-dev-guide-create-openshell-clients.sh:313-322`), which our
   script reproduces: it warns and points at one-realm-per-boundary
   (`keycloak-dev-guide.md:37-40`). Consequence to document for the
   customer: one realm per trust boundary is mandatory.
5. **Audience mapper name.** Helper: `openshell-api-audience-$API_ID`
   (`keycloak-dev-guide-create-openshell-clients.sh:230`); console steps:
   `openshell-api-audience` (`keycloak-dev-guide.md:313`). We use the
   unsuffixed console name; detection is by mapper *config*
   (`keycloak-dev-guide-create-openshell-clients.sh:217-222`), so either
   spelling reconciles.
6. **`rootUrl`/`baseUrl` on the dashboard client.** The console steps set Root
   URL and Home URL (`keycloak-dev-guide.md:305`) but the helper's JSON omits
   them (`keycloak-dev-guide-create-openshell-clients.sh:251-256`). We set
   both so a freshly created client matches the console steps.
7. **realm-roles claim is checked, not assumed.** The dev guide relies on the
   realm default client scopes being intact; we verify the `roles` scope on
   both login clients and fail loudly when the realm lost it, because
   `realm_access.roles` is what the installer reads via `roles_claim`.
8. **API client reconciliation.** The helper only creates the API client when
   missing (`keycloak-dev-guide-create-openshell-clients.sh:238-246`). We also
   push `publicClient=true`, `standardFlowEnabled=false`,
   `directAccessGrantsEnabled=false` on every run, so an API client someone
   enabled by hand cannot start accepting logins.
9. **Secret location.** Helper: `${CONFIG_DIR}/dashboard-client-secret.txt`
   (`keycloak-dev-guide-create-openshell-clients.sh:324-335`). Ours:
   `secrets/dashboard-client-secret.txt` relative to the working directory,
   dir 0700/file 0600 (`DESIGN.md:76-77`).
10. **TLS handling.** The helper builds a curl bundle from the system roots
    plus the ingress CA
    (`keycloak-dev-guide-create-openshell-clients.sh:105-124`). We wrap the
    system CA bundle plus `KC_CACERT` into a temporary PKCS12 truststore
    (public certs only) and pass it to the JVM with `KC_OPTS`
    (`-Djavax.net.ssl.trustStore=...`); the RHBK 26.6.9 Admin CLI PEM
    truststore path breaks the following `config credentials`
    (FINDINGS.md section 22, L-T11).
11. **Out of scope here.** The dev guide's image mirroring and
    `ImageDigestMirrorSet` section (`keycloak-dev-guide.md:382-504`) belongs
    to the air-gap mirror work (`mirror/`), not to Keycloak configuration; the
    users-and-email-verification steps
    (`keycloak-dev-guide.md:271-280`, `:516-518`) are replaced by the groups
    workflow above.

## Not checked in this task

O9 forbids running anything against a cluster or Keycloak server from this
repository. Since then the script's Keycloak path was exercised live once
against a disposable realm (`openshell-lt11`, run and deleted by
rhoai-mass-aws-42 with Dan's approval on 2026-12-10, FINDINGS.md section 22
L-T11): it passed and was idempotent, with the `--config` ordering and the
KC_OPTS truststore worked around by hand — both are now built into the
script. Still unverified against a live server: the in-script PKCS12
truststore build (verified locally: store build + `keytool`/JDK
trust-manager load test on 2026-12-10). The CR import remains unexercised.
The `--dry-run` output (saved as `dry-run.txt`) is the checked behavior; run
the dry-run first in every environment.
