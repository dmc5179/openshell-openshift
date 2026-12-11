# Runbook — connected install of OpenShell on OpenShift

Numbered manual procedure for a network-connected OpenShift 4.22 cluster. Commands come from files in this repo or from the
docs linked below. The operators that must already be present are listed in [PREREQUISITES.md](../PREREQUISITES.md).

> **Most readers want [DEPLOY.md](../DEPLOY.md)**: the same steps run by numbered scripts from one `cluster.env`. Use this
> runbook when you need to see or adapt each command, and for day-2 operations (section 7).

Conventions:

- Example namespace `openshell-team`, hosts `apps.example.com`, `keycloak.apps.example.com`, `maas.apps.example.com`. The
  checked-in configs use different placeholders (`config/README.md`); the installer always runs against a **private copy** of
  the config, so set the real namespace/hosts there and substitute them in every command below.
- `oc` is assumed logged in to the target cluster with the permissions listed in `installer/UPSTREAM-README.md`.
- "Observed in our testing" = our testing on OpenShift 4.22, 2026-12; details in
  [live test results](reference/live-test-results.md).

## 0. Prerequisites

1. **Cluster:** OpenShift 4.20+ on amd64, pinned 4.22; OVN-Kubernetes CNI required for the step-2 EgressFirewall.
2. **Hardware per runtime:** bare metal workers (or, on AWS, a nested-virtualization node — [runbook-kata-aws.md](runbook-kata-aws.md)) for `kata`; AWS peer pods for `kata-remote` — one runtime per cluster (see
   [design.md](reference/design.md)).
3. **FIPS is an install-time decision:** the cluster must be installed with `fips: true`; it cannot be enabled later. See
   [fips.md](fips.md).
4. **Installer host:** `uv` (or Python 3.12 + PyYAML), `oc`, `kubectl`, `openssl`, Helm 3.17.3+. The installer is a uv script
   pinned to Python 3.12 and `PyYAML==6.0.3`.
5. **PostgreSQL 15+** reachable from the namespace and an **OIDC provider** (Keycloak) with a confidential browser client
   using PKCE S256 — the installer installs neither.
6. **Red Hat catalog access** for the two operators (connected case).

**Operators, KataConfig, RuntimeClass are prerequisites, not steps here.** Both operators (OpenShift sandboxed containers,
Agent Sandbox), the KataConfig and our labeled RuntimeClasses are installed once per cluster — see
[PREREQUISITES.md](../PREREQUISITES.md) and [kata/README.md](../kata/README.md). Creating or deleting a KataConfig reboots
**all** selected workers via MachineConfig (10–60+ min) — never while they carry critical workloads. Verify before
continuing:

```shell
oc get csv -n openshift-sandboxed-containers-operator
oc get csv -n agent-sandbox-system
oc get crd sandboxes.agents.x-k8s.io -o jsonpath='{.spec.versions[*].name}'
oc get runtimeclass openshell-kata -o jsonpath='{.metadata.labels.openshell\.ai/sandbox-attachable}'
```

Expect both CSVs `Succeeded`, the CRD serving `v1beta1`, and label `true` (`openshell-kata` bare metal /
`openshell-kata-remote` cloud; swap the name in the last command). The label is **required**: the driver denies any
RuntimeClass in a sandbox pod template without it. Keep `handler`/`overhead`/`scheduling` in sync with the operator's class
after OSC upgrades. After step 6's sandbox test, also check a pod got the class: `oc get pod <sandbox-pod> -o
jsonpath='{.spec.runtimeClassName}'`. **Check:** `oc version`, `helm version`, `uv --version` succeed and `oc get
clusterversion` reports 4.22.x.

## 1. OIDC first: Keycloak realm and clients

**Do this before the installer.** The gateway cannot start without a reachable OIDC issuer: `JwksCache::new` runs at startup
and its failure is fatal ("OIDC initialization failed" — upstream
[openshell-server/src/lib.rs](https://github.com/opendatahub-io/openshell/blob/main/crates/openshell-server/src/lib.rs)), and
the installer requires the `oidc` config block — a placeholder issuer cannot be used, even for an mTLS-only test
(`installer/install.py`). The realm must exist and be reachable **from the gateway pod** before install, and the gateway must
trust its CA via `oidc.ca_file` — Keycloak's edge-terminated Route is signed by the ingress CA, which step 2 below exports.

1. **Realm and clients.** Existing realm → run `keycloak/configure-openshell-clients.sh` (dry-run first); brand-new realm on
   an operator-managed Keycloak → apply `keycloak/realm-import.yaml`, delete the import CR when `Done=true, HasErrors=false`
   ([keycloak/README.md](../keycloak/README.md)). The script/CR create the roles, groups, API/dashboard/CLI clients and
   audience mappers the installer's `oidc` block needs.

   ```shell
   export KC_URL='https://keycloak.apps.example.com'
   export KC_REALM='openshell'
   export OPENSHELL_NAMESPACE='openshell-team'
   export CONSOLE_HOST='console.apps.example.com'
   export KC_ADMIN_USER='openshell-admin'
   umask 077
   printf '%s\n' '<admin password>' > /run/openshell-kc-admin-pw   # 0600 file
   export KC_ADMIN_PASSWORD_FILE=/run/openshell-kc-admin-pw
   ./configure-openshell-clients.sh --dry-run   # inspect first
   ./configure-openshell-clients.sh
   ```

Output: `secrets/dashboard-client-secret.txt` (0600, never echoed); the password goes via `KC_CLI_PASSWORD`, never argv.
2. **OIDC CA file.** Keycloak's Route is edge-terminated by the OpenShift router, so its certificate is signed by the ingress
   CA; export it for `oidc.ca_file`:

   ```shell
   oc -n openshift-config-managed get configmap default-ingress-cert \
     -o jsonpath='{.data.ca-bundle\.crt}' > ingress-ca.crt
   ```

3. **Verify the issuer** before wiring it into the installer config:

   ```shell
   curl --cacert ingress-ca.crt \
     'https://keycloak.apps.example.com/realms/openshell/.well-known/openid-configuration' \
     | jq -r .issuer
   ```

4. **Test user and first login.** With the installer's config the gateway API is OIDC-only: `mtls_auth.enabled` defaults to
   false and the render does not set it, so CLI calls need an OIDC token holding `openshell-admin` or `openshell-user` — the
      chart's client certificate alone does not authorize them. Direct access grants are off on the CLI client, so plan for
   at least one such user and one interactive browser login: later installer steps run
   `openshell gateway add --oidc-issuer ...`, which opens a browser. Gotcha (observed in our testing): a browser
   already signed in to the IdP silently reuses that session for the callback — see the CLI-session note in step 6.

**Check:** the `curl` prints exactly `https://keycloak.apps.example.com/realms/openshell` — `oidc.issuer` must match
exactly. Map every `oidc` field (table: [keycloak/README.md](../keycloak/README.md)) into the private copy.

## 2. Namespace, EgressFirewall, NetworkPolicies

Apply the network manifests **before the chart install** — the EgressFirewall's final `0.0.0.0/0` deny also blocks the kube
API (NATed to control-plane node IPs), so the 6443 allow rule (EF-05) must exist before the certgen hook Job runs; an EF
added later without that rule hangs the first `helm upgrade` ([network/README.md](../network/README.md); observed in our
testing).

```shell
oc apply -f network/egressfirewall.yaml
oc apply -f network/networkpolicy-gateway-ingress.yaml
```

Rules: allow control-plane nodes on TCP 6443, MaaS and Keycloak on 443 (dnsName), then deny all — first match wins. The
gateway-ingress NetworkPolicy admits only the router, sandbox supervisors, dashboard and Prometheus. Sandbox L7 egress is the
OpenShell policy example `network/openshell-policy-example.yaml`, applied per sandbox at create time; namespace
NetworkPolicies cannot restrict the supervisor (egress control rests on OpenShell policy + the EgressFirewall).
**Check:** `oc get egressfirewall default -n openshell-team -o yaml` shows the 6443/443 allows before the deny, and the
namespace has no workloads yet.

## 3. Private ingress CA ConfigMap — before install

On clusters whose ingress operator uses a private/self-signed CA (the assumed case), sandbox supervisors need that CA to call
MaaS over HTTPS. **Create the ConfigMap before installing**: the gateway mounts it as a non-optional volume, so a missing
ConfigMap stops the gateway from starting, and creating it first prevents anyone else planting a ConfigMap under that name
with their own CA (AR-01/AR-02 in [security review](reference/security-review.md)):

```shell
bash config/ingress-ca-configmap.sh --namespace openshell-team
# add --dry-run to print the oc commands first
```

The script reads `default-ingress-cert` (key `ca-bundle.crt`) in `openshift-config-managed` and applies ConfigMap
`openshell-ingress-ca` (key `ca.crt`) in the gateway namespace; certificates only, no secrets. Requires gateway chart
**0.1.7+** — the installer rejects the value on older charts. **Check:** `oc
-n openshell-team get configmap openshell-ingress-ca` exists (checked post-install by `validate.py status
--expect-additional-ca`).

**Inside the sandbox (observed in our testing):** the supervisor terminates TLS and re-originates it upstream, so in-sandbox
clients see issuer `CN=OpenShell Sandbox CA`, not the ingress CA. Every in-sandbox TLS client is pointed at
`/run/openshell-supervisor-ca/material/ca-bundle.crt` via `SSL_CERT_FILE` (and `CURL_CA_BUNDLE`, `REQUESTS_CA_BUNDLE`,
`GIT_SSL_CAINFO`). A client that brings its own CA bundle — Python certifi, Java truststores — fails with "self-signed
certificate in certificate chain"; point it at the `SSL_CERT_FILE` bundle instead.

## 4. Installer config, secrets, overlays, install

### 4.1 Copy the config and create the secret files

Copy a checked-in config (`config/interim-odh.json` or `config/rhoai-3.6.json`) with mode 600. Create under `secrets/` beside
the config, mode 600, never committed ([config/README.md](../config/README.md)):
`secrets/gateway-db-uri.txt` (PostgreSQL URI with `sslmode=verify-full`), `secrets/dashboard-client-secret.txt` and
`secrets/ingress-ca.crt` (both from step 1). Set `namespace`, `oidc.*` (issuer/audience/client ids — table in
[keycloak/README.md](../keycloak/README.md)) and hosts in the copy.

### 4.2 Values overlays

Add the overlays to `gateway.values_files` in the private config copy — paths resolve relative to the config file; merge
order is listed order; any key outside the installer allowlist fails the run:

```json
"gateway": { "...": "...", "values_files": ["config/values/kata.yaml",
             "config/values/ingress-ca.yaml"] }
```

- `config/values/kata.yaml` — `server.defaultRuntimeClassName: openshell-kata` (bare metal; use
  `config/values/kata-remote.yaml` in the cloud; never both overlays in one config — one runtime class per gateway).
- `config/values/ingress-ca.yaml` — `supervisor.network.additionalCaConfigMapName: openshell-ingress-ca` (option a, step 3).

The private config copy needs the overlay files next to it (copy them from `repo/config/values/`) or the paths adjusted —
same rule as the `secrets/` directory.

### 4.3 `--check`, then `--preflight`, then install

```shell
installer/install.py --config "$CONFIG_DIR/config.json" --check
installer/install.py --config "$CONFIG_DIR/config.json" --preflight
installer/install.py --config "$CONFIG_DIR/config.json"
```

`--check` renders charts offline with no cluster access; `--preflight` adds read-only cluster checks; the bare command
installs both releases (`openshell`, `openshell-dashboard`). Pass `--context` to target a non-current kubeconfig context.
**Check:** `--check` exits 0 ("Both charts rendered successfully") with **no unpinned-image warning** — digest pins are
mandatory for the air-gap case and checked here ([security review](reference/security-review.md)). Preflight reports "Cluster
preflight passed; no installation resources were changed" (same wording observed in our testing). After install the command
prints the gateway and dashboard URLs.

**Namespace ownership.** Let the installer create the namespace — it labels it `openshell.ai/installer: odh-dashboard`
(`installer/install.py`). If the namespace exists without that label, a rerun over existing installer state or gateway key
material requires `--adopt-existing`, because the installer cannot tell its earlier objects from objects someone else created
(our live run created the namespace by hand first — observed in our testing).

## 5. MaaS provider

1. **Token:** MaaS accepts only API keys with the `sk-oai-` prefix; create one in the RHOAI dashboard (Gen AI studio → API
   keys; plaintext shown once) and save it to a 0600 file under `secrets/` ([providers/README.md](../providers/README.md)).
2. **Register the provider** against the gateway with the OpenShell CLI (token via env only, never argv —
   [security review](reference/security-review.md)):

   ```shell
   MAAS_TOKEN_FILE=secrets/maas-token.txt \
     providers/configure-maas-provider.sh --dry-run   # inspect first
   MAAS_TOKEN_FILE=secrets/maas-token.txt providers/configure-maas-provider.sh
   ```

The profile pins the MaaS host (`maas.apps.example.com` placeholder) and the `/v1/models`,
`/v1/chat/completions` L7 allowlist.
3. **`allowed_ips` for private-IP MaaS:** if the MaaS host resolves to a private address (internal LB, private cluster — the
   normal disconnected-government case), the policy endpoint needs `allowed_ips`, or the supervisor's SSRF guard drops the
   connection and the only symptom is a bare `NET:FAIL [LOW]` in the supervisor log.
4. **Attach at sandbox create:**

   ```shell
   openshell sandbox create --name <sandbox> --from <workload-image> --provider maas \
     --env "OPENAI_BASE_URL=https://maas.apps.example.com/v1" -- sleep infinity
   ```

The sandbox's `OPENAI_API_KEY` holds a *revisioned* placeholder (`openshell:resolve:env:v<N>_...`); the
unversioned `openshell:resolve:env:OPENAI_API_KEY` is rejected by the supervisor with HTTP 500
`credential_unavailable` for endpoint-bound credentials, so clients send the value of `$OPENAI_API_KEY`
verbatim and never hard-code a placeholder (observed in our testing).
5. **Policy mechanics (observed in our testing).** Attach the policy at `sandbox create --policy`: `policy set` cannot
   replace the default filesystem policy on a live sandbox. The policy file must be exactly one YAML document — no leading
   `---` — and include `version: 1`. Binary paths are canonical: `/usr/bin/bash`, not `/bin/bash`. A denial logs
   `NET:REFUSE`/`DENIED`, not `NET:FAIL`; L7 `rest` endpoints accept only TLS.

**Check:** `validate.py maas` sends a minimal chat completion from inside a sandbox and verifies the real key never enters it
(placeholder-rewrite; key prefix scan). The probe reads the bearer from the sandbox's own `$OPENAI_API_KEY` inside the
sandbox shell — pass `--placeholder` only to override, never a hard-coded placeholder
([validate/README.md](../validate/README.md)).

**Before MaaS tests after a cluster resume:** check every MaaS gateway pod individually (port-forward to each pod). After a
power cycle, a MaaS gateway pod's Envoy can fail to load the Kuadrant wasm plugin and never retry; the plugin fails closed,
so every request on that pod gets an empty-body HTTP 503
(`wasm_fail_stream`), unrelated to OpenShell. Deleting the pod reloads the plugin (observed in our testing).

## 6. Validate

```shell
python validate/validate.py status --namespace openshell-team \
  --expect-additional-ca --expect-runtime-class openshell-kata --log-lines 1000
python validate/validate.py lifecycle --namespace openshell-team --yes \
  --sandbox-name validate-smoke --timeout 300
python validate/validate.py ca-trust --namespace openshell-team --yes \
  --sandbox <sandbox> --url https://maas.apps.example.com --log-lines 1000
python validate/validate.py egress --namespace openshell-team --yes --sandbox <sandbox> \
  --deny-url https://example.com --allow-url https://maas.apps.example.com
```

Subcommands `status`, `lifecycle`, `ca-trust`, `egress`, `maas` are described in [validate/README.md](../validate/README.md);
the script never reads Secret contents; exit codes: 0 pass, 1 any FAIL, 2 write subcommand without `--yes`. Then run the
installer's own read-only gateway authorization check (`installer/verify.py`; checks the dashboard BFF and public Route;
`--namespace`, `--dashboard-url`, `--allowed-workspace`, `--denied-workspace`, `--admin-role`, `--admin-token-file`,
`--user-token-file` are required args).

**Sandbox image needs a TLS client.** The default ODH sandbox image has no curl, openssl or python, so `ca-trust`, `egress`
and `maas` probes exit 127 and the validator reports SKIP with a `--from` hint (observed in our testing). For HTTPS checks
create the probe sandbox from an image with curl — UBI 9 worked, pulled by the cluster itself:

```shell
openshell sandbox create --name <probe> \
  --from registry.access.redhat.com/ubi9/ubi@sha256:0101e9eef89921460f0a0d35d32eac85f4197b184b7bf110ef49692d48ca5b90 \
  --policy <policy.yaml> --detach -- sleep 600
```

(The verified UBI 9.9 digest has no `/usr/bin/curl.minimal`; listing it in the policy is harmless. Remember to allow the
image's curl path in the policy.) **Check:** every command exits 0. A `NET:FAIL` hit in `status` is a FAIL and means a CA or
SSRF problem — go to step 7.4.

**CLI sessions expire.** In our testing a CLI token stopped working after a few hours (`invalid_grant: Token is not active`);
re-run `openshell gateway login` before continuing a long test run. `gateway login` waits only 120 s for the callback, and a
browser already signed in to the IdP silently reuses that session — use a clean private window or add `prompt=login` to force
the login form (observed in our testing).

## 7. Day-2 operations

### 7.1 CA rotation

After the ingress CA changes: re-run `config/ingress-ca-configmap.sh`, then `oc rollout restart deployment/openshell -n
openshell-team` (the mount is not checksummed, so the gateway otherwise keeps staging the old bundle), then **recreate
existing sandboxes** — sandboxes pick up the CA only when they are created (observed in our testing).

### 7.2 MaaS key rotation

Create a new key in MaaS, then re-register it on the existing provider: `MAAS_TOKEN_FILE=...
providers/configure-maas-provider.sh --rotate` (runs `openshell provider update maas --credential OPENAI_API_KEY
--wait`), then restart long-running agent processes in affected sandboxes so they pick up the new placeholder
revision. Revocation is permanent and per key ([providers/README.md](../providers/README.md)).

### 7.3 Upgrades

Rerun the installer with a config copy that changes only chart versions and image pins — it runs `helm upgrade` on both
releases and keeps the gateway's TLS/JWT/credential keys; back up the database and the KEK secret first (an older gateway
cannot start against a migrated schema) (`installer/UPSTREAM-README.md`). A chart bump restarts the gateway deployment.
Existing sandboxes keep their supervisor/sandbox images — and, per 7.1, their CA — until recreated. The interim→RHOAI 3.6
switch is **not** an upgrade: uninstall, then install fresh into a new namespace ([config/README.md](../config/README.md)).

### 7.4 Troubleshooting

| Symptom | Meaning and fix | Source |
|---|---|---|
| Bare `NET:FAIL [LOW]` in supervisor logs | A CA failure or a private-IP destination without `allowed_ips`; check the `openshell-ingress-ca` ConfigMap (step 3) and the policy endpoint's `allowed_ips` (step 5.3) | config/README.md, security-review.md |
| Gateway dies with "OIDC initialization failed" | The issuer was unreachable at gateway start; the realm must exist and be reachable **before** install, including CA trust via `oidc.ca_file` | installer/UPSTREAM-README.md |
| Sandbox egress returns EIO / broker panic | Egress broker panic on RHCOS 5.14 kernels affected chart/images 0.1.10 only; fixed upstream in 0.1.11. Our pins (0.1.7 interim, 0.1.3 target) are unaffected — never pin 0.1.10/0.1.10-rhaiv.* | network/README.md |
| Sandbox CRs exist but pods are gone | Happens after a cluster restart or park/resume: CRs and workspace PVCs survive, workload and supervisor pods do not; recreate the sandboxes — see 7.5 | observed in our testing |
| In-sandbox TLS client fails with "self-signed certificate in certificate chain" | The tool uses its own CA bundle while the supervisor re-terminates TLS; point it at `SSL_CERT_FILE` (`/run/openshell-supervisor-ca/material/ca-bundle.crt`) | observed in our testing |
| `ca-trust`/`egress`/`maas` report SKIP (rc 127) | The sandbox image has no curl; recreate the probe sandbox from an image with curl via `sandbox create --from` (e.g. UBI 9 by digest, step 6) | validate/README.md |
| Gateway logs 429 "storage is (re)initializing" / watch "resourceVersion too old" during API-server rollouts | Transient driver warnings on clusters where DWO 1.1.1 / Dev Spaces front every exec (including sandbox exec) with a validate-exec webhook (`failurePolicy: Fail`, no selector); they clear by themselves — no action, and no OIDC/JWKS errors | observed in our testing |
| First sandbox create fails with `Error 127` | Supervisor/sandbox images still pulling on the node; retry | installer/UPSTREAM-README.md |
| `ImagePullBackOff` | Mirror/IDMS/digest/pull-secret checks (air-gap: [runbook-airgapped.md](runbook-airgapped.md)) | installer/UPSTREAM-README.md |

### 7.5 After a cluster restart or park/resume

Sandboxes do not come back by themselves. After an overnight power-down (observed in our testing): the gateway
(`openshell-0`)
and dashboard pods returned on their own, but the sandbox's workload and `os-supervisor-<uid>` pods were not recreated — the
`Sandbox` CR and workspace PVC survive. Whether OpenShell or Agent Sandbox can reconcile this automatically is open. Compare
Sandbox CRs against their pods (pods are named `<workspace>--<name>` and `os-supervisor-<uid>`):

```shell
oc -n openshell-team get sandboxes.agents.x-k8s.io
oc -n openshell-team get pods
```

For each sandbox whose pods are missing, recreate it through the CLI with the same policy:

```shell
openshell sandbox delete <name>
openshell sandbox create --name <name> --policy <policy.yaml> --detach -- sleep infinity
```

Workspace PVCs survive the restart (observed in our testing).

### 7.6 See sandboxes in the OpenShift AI dashboard (Developer Preview)

OpenShift AI 3.5 can list OpenShell-managed Sandbox CRs per project under **AI hub → Agents** (Developer Preview), but the
view is hidden by default. To enable it for everyone, a cluster administrator sets `agentOps: true` under
`spec.dashboardConfig` of the `OdhDashboardConfig` named `odh-dashboard-config` in `redhat-ods-applications`. This affects
every dashboard user — back up the CR first, and set the flag back to `false` to undo:

```shell
oc get odhdashboardconfig odh-dashboard-config -n redhat-ods-applications -o yaml > odh-dashboard-config-backup.yaml
oc patch odhdashboardconfig odh-dashboard-config -n redhat-ods-applications --type merge -p '{"spec":{"dashboardConfig":{"agentOps":true}}}'
```

To try it in one browser only, with no cluster change, append `?devFeatureFlags=agentOps=true,agentOpsDeploy=true` to the
dashboard URL (`agentOpsDeploy` is browser-only, no CRD field). What you see
(observed in our testing): **AI hub → Agents** — each sandbox listed as `<workspace>--<name>` with resource type agent, its
workload status, and Sandbox "Sandboxed"; the framework is blank for OpenShell sandboxes; no Agents tab on the project page.
Caveats: Developer Preview; the 3.5 release notes do not name the flag; a planned change may replace this view in a later
release.
