# Installer configs (interim ODH images and RHOAI 3.6)

Two `--config` files for the vendored installer (`../installer/install.py`).
Both are validated offline with the installer's own `load_config()`
(`../installer/install.py:274`); see `../tests/results/o5-config-validate.txt`.

| Config | Gateway chart | Console (dashboard) chart | Image source | Red Hat images? |
|---|---|---|---|---|
| `interim-odh.json` | `0.1.7` | `0.1.5` | `quay.io/opendatahub/odh-openshell-*` pinned by digest (digests resolved in `../mirror/images.md`) | No — ODH community builds; only `dashboard.images.authProxy` (`registry.access.redhat.com/hi/oauth2-proxy`) is a Red Hat image |
| `rhoai-3.6.json` | `0.1.3` | `0.1.5` | `registry.redhat.io/rhoai/odh-openshell-*-rhel9` pinned by digest (the `rhods-operator.3.6.0` CSV relatedImages, `../mirror/images.md`) | Yes |

Common to both: namespace `openshell`, PostgreSQL database, Keycloak OIDC
(`keycloak-oidc`, issuer `https://keycloak.example.com/realms/openshell`,
client `openshell-dashboard-openshell`, audience `openshell-api-openshell`,
roles `openshell-admin`/`openshell-user` via `realm_access.roles`), and
`values_files: []` (the Kata task adds a values overlay later).

## Why digest, not tag

Every image entry uses `digest` instead of `tag`. The installer accepts
`digest` for every image component: `load_config()` builds the allowed key set
per component and includes `digest` in each — `("repository", "tag", "digest")`
for `gateway.images.sandbox` (no separate registry key) and
`("registry", "repository", "tag", "digest")` for `gateway`, `supervisor`,
`sandboxRuntime`, `dashboard` and `authProxy`
(`../installer/install.py:349-355`, key tuples at `:350-354`). The digest format
is enforced against `DIGEST = re.compile(r"sha256:[0-9a-f]{64}")`
(`../installer/install.py:66`) at `../installer/install.py:360-365`. When both
are set, `digest` wins (`../installer/config-examples/README.md:195`). Digest
pins are required because image mirror rules only rewrite digest pulls
(`DESIGN.md` decision 3).

## Fields changed from the upstream examples

Differences from `../installer/config-examples/config.example-odh-postgresql-keycloak.json`
(interim) and `config.example-rhoai-3.6-postgresql-keycloak.json` (target):

| Field | Upstream example | Here | Why |
|---|---|---|---|
| `namespace` | `openshell-team` | `openshell` | Project namespace for this install (both configs). |
| `gateway.images.gateway.tag` | `v0.1.7-rhaiv.0` | `digest: sha256:8f7f…403f` | Interim only: pin by digest; tag pulls are not rewritten by an ImageDigestMirrorSet. Digest from `../mirror/images.md`. |
| `gateway.images.supervisor.tag` | `v0.1.7-rhaiv.0` | `digest: sha256:ad50…1326` | Same (interim only). |
| `gateway.images.sandboxRuntime.tag` | `v0.1.7-rhaiv.0` | `digest: sha256:8e63…1e7c` | Same (interim only). |
| `gateway.images.sandbox.tag` | `v0.1.7-rhaiv.0` | `digest: sha256:8e63…1e7c` | Same image as `sandboxRuntime` (`../mirror/images.md`); interim only. |
| `dashboard.images.authProxy` | absent in the ODH example | `registry.access.redhat.com/hi/oauth2-proxy@sha256:fa45…8edf` | The console chart 0.1.5 default oauth2-proxy image is tag-only (`docker.io/oauth2-proxy/oauth2-proxy:v7.15.2`) and cannot be redirected by an ImageDigestMirrorSet (`../mirror/images.md`, "Chart default images"); the Red Hat `hi/oauth2-proxy` digest works connected and disconnected (`../installer/config-examples/README.md:180-185`). Added to the interim config; already present in the RHOAI 3.6 example. |
| `oidc.issuer` | `https://keycloak.apps.example.com/realms/openshell` | `https://keycloak.example.com/realms/openshell` | Placeholder host (no real hostnames in committed files). |
| `oidc.client_id` | `openshell-dashboard-openshell-team` | `openshell-dashboard-openshell` | Namespace-qualified client id follows the namespace change. |
| `oidc.audience` | `openshell-api-openshell-team` | `openshell-api-openshell` | Same. |
| `oidc.client_secret_file` | `dashboard-client-secret.txt` | `secrets/dashboard-client-secret.txt` | Local secrets live in a git-ignored `secrets/` directory beside the config (`DESIGN.md` decision 7). |
| `oidc.ca_file` | `ingress-ca.crt` | `secrets/ingress-ca.crt` | Same. |
| `gateway.database.uri_file` | `gateway-db-uri.txt` | `secrets/gateway-db-uri.txt` | Same. |

Unchanged on purpose: chart references and versions (interim keeps `0.1.7`/`0.1.5`
from the ODH example; the RHOAI config keeps `0.1.3`/`0.1.5`), all RHOAI image
digests (already digest-pinned), `oidc.roles_claim`/`admin_role`/`user_role`/
`allowed_roles`/`scope`, `database.mode: postgresql`, and `values_files: []`.

## Files the operator must create under `secrets/`

Paths in the config resolve relative to the configuration file
(`../installer/config-examples/README.md:22-24`), so create `secrets/` next to
the `config.json` copy that is actually used (copy both configs out of the
checkout first, as the installer README describes). Never commit them; keep
mode `600`.

1. `secrets/gateway-db-uri.txt` — PostgreSQL connection URI, one line:
   `postgresql://user:password@host:5432/database?sslmode=verify-full`
   (`../installer/UPSTREAM-README.md`, Configure section; `sslmode=verify-full`
   for a database outside the cluster). Create with `umask 077`, read the URI
   with `read -rs`, write, `chmod 600` (command in the Configure section).
   The installer validates ASCII, single line, `postgresql://`/`postgres://`
   scheme, a host, and no fragment; it does not test connectivity
   (`../installer/install.py:244-271`), and requires the file to exist and be
   non-empty (`../installer/install.py:387-392`).
2. `secrets/dashboard-client-secret.txt` — the Keycloak browser client
   (`openshell-dashboard-openshell`) secret. Generated by Keycloak at client
   creation; read once into a mode-600 file and passed as `client_secret_file`
   (Keycloak task: `../keycloak/DESIGN-keycloak.md`). The installer only
   requires the file to exist and be non-empty (`../installer/install.py:468-475`).
3. `secrets/ingress-ca.crt` — the CA that signs the Keycloak issuer
   (`https://keycloak.example.com/realms/openshell`) route certificate. When
   Keycloak uses the cluster default ingress certificate:
   `oc -n openshift-config-managed get configmap default-ingress-cert -o
   jsonpath='{.data.ca-bundle\.crt}' > secrets/ingress-ca.crt`
   (`../installer/UPSTREAM-README.md`, Configure section).

## Interim to RHOAI 3.6 is a reinstall, not an upgrade

The interim install uses ODH images and gateway chart `0.1.7`; the target uses
RHOAI 3.6 images and gateway chart `0.1.3`. The installer supports reruns only
for installations made with the RHOAI 3.6 GA version or later
(`../installer/UPSTREAM-README.md:11-12`); it refuses installs over earlier
development versions or asks for `--adopt-existing`, and reinstalling means a
new namespace (`../installer/UPSTREAM-README.md:13-14`). Switching from
`interim-odh.json` to `rhoai-3.6.json` is therefore: uninstall the interim
releases, then install fresh with `rhoai-3.6.json` (runbook task O17).

## Does the installer install the dashboard unconditionally?

Yes. The install step loops over both releases with no condition:
`for index, release in enumerate(("openshell", "openshell-dashboard")):`
(`../installer/install.py:1390`), running `helm upgrade --install` for each
(`../installer/install.py:1395-1408`). It cannot be skipped by config:

- `dashboard` is a required top-level key (`../installer/install.py:281`) with
  required `chart` and `version` (`../installer/install.py:302-307`); there is
  no enable/disable flag in the config schema.
- `main()` always renders both charts, for `--check`, `--preflight` and install
  alike (`../installer/install.py:1517-1526`).

The only ways to avoid the console release are to not run `install.py`'s
install path (render/install the gateway chart by hand) — out of scope here; we
accept the dashboard and pin its two images (`dashboard`, `authProxy`) by
digest.

## Private ingress CA (option a)

On clusters whose OpenShift ingress operator uses a private/self-signed CA
(FINDINGS.md 12, L-T2), sandbox supervisors need that CA before they can call
MaaS over HTTPS (decision: FINDINGS.md 12a, option a; live evidence on the
kube-API path: FINDINGS.md 11b).

1. **Before installing with the overlay**, copy the public CA bundle into the
   namespace ConfigMap the chart expects. The gateway mounts it as a
   non-optional volume, so if it is missing the gateway pod cannot start; and
   creating it yourself first means no one else can create a ConfigMap under
   that name with a CA of their own (security review AR-01/AR-02):

   ```
   bash config/ingress-ca-configmap.sh --namespace openshell
   ```

   The script reads `default-ingress-cert` in `openshift-config-managed`
   (key `ca-bundle.crt`) and applies ConfigMap `openshell-ingress-ca` (key
   `ca.crt`) in the gateway's namespace. Certificates only, no secrets. Use
   `--dry-run` to print the `oc` commands first.

2. Add the overlay to `gateway.values_files` in the private config copy
   (`config/values/ingress-ca.yaml`, same pattern as `config/values/kata.yaml`):
   it sets `supervisor.network.additionalCaConfigMapName:
   openshell-ingress-ca`.

3. Gateway chart **0.1.7+ only**: older charts (e.g. `rhoai-3.6.json`'s 0.1.3)
   do not have the value and would silently ignore it; the installer now
   rejects the value on charts below 0.1.7
   (`installer/install.py`, `MIN_ADDITIONAL_CA_CHART`).

4. **CA rotation:** after the ingress CA changes, re-run the script, then
   `oc rollout restart deployment/openshell -n <ns>` (the mount is not
   checksummed, so the gateway otherwise keeps staging the old bundle;
   security review AR-03), then **recreate existing sandboxes**, because
   sandboxes pick up the CA only when they are created (FINDINGS.md 11b).

5. A MaaS/policy endpoint whose host resolves to a private IP (internal load
   balancer, private cluster) also needs `allowed_ips` on that policy
   endpoint, or the SSRF guard drops the connection. The only symptom is a bare
   `NET:FAIL [LOW]` in the supervisor log (FINDINGS.md 11b, security review
   SR-11).

Teardown: `openshell-ingress-ca` and the driver-created immutable
`openshell-additional-ca-<hash>` ConfigMaps are **not Helm-owned**, so
`helm uninstall` leaves them; delete them explicitly with the release
(FINDINGS.md 11b; runbook O14/O15).

## Credential-storage key (KEK)

The gateway encrypts stored provider credentials (e.g. the MaaS key) with a
key-encryption key. Unless told otherwise, the chart **generates it at
install time** (`helm-chart/templates/credential-storage-key-encryption-key-secret.yaml`:
`randBytes 32 | b64enc`, Secret
`openshell-credential-storage-key-encryption-key`). Consequences (security
review SR-03, downgraded medium -> low):

- The Secret carries `helm.sh/resource-policy: keep`, so it **survives
  `helm uninstall`**; deleting it makes every stored provider credential
  permanently undecryptable. Confirm nothing needs recovery first.
- Helm 3 stores the full rendered manifest — KEK value included — in the
  release-record Secrets (`sh.helm.release.v1.openshell.*`, `history-max
  5`). Anyone who can read Secrets in the namespace can read the KEK there
  (and the DB credentials directly, which is why the finding is low).

For production, pre-create the Secret out of band and point the chart at it
so the generated-KEK Secret never exists:

1. `oc -n <ns> create secret generic <kek-secret-name> \
     --from-literal=key-encryption-key="$(openssl rand -base64 32)"`
   (chart requirement: key `key-encryption-key`, base64-encoded 32 bytes;
   chart 0.1.7 value `server.credentialStorage.existingSecret`,
   `helm-chart/values.yaml:556-562`).
2. Set `server.credentialStorage.existingSecret: <kek-secret-name>`.

**Installer gap:** the installer's values allowlist for the gateway chart
(`installer/install.py`, `EXTRA_VALUES["gateway"]["server"]`) allows only
`workspaceStorageClass`, `workspaceDefaultStorageSize`,
`defaultRuntimeClassName` and `sandboxImagePullSecrets` — it has **no
`credentialStorage` key**, so `existingSecret` cannot be set through the
installer today. Until the allowlist gains the key (installer owner; not
changed here), the choices are the generated KEK with the teardown rules
above, or hand-merging the value outside the installer.
