# Runbook — connected install of OpenShell on OpenShift

Numbered install procedure for a network-connected OpenShift 4.22 cluster. Every command
comes from a file in this repo or a doc it cites; sources are given as `file:line`.
Written offline — no cluster access at authoring time; live results so far are recorded in
`../FINDINGS.md` sections 12-21.

Conventions:

- Example namespace: `openshell-team`. The checked-in configs use a different placeholder
  (`config/README.md:40`); the installer always runs against a **private copy** of the
  config (installer/UPSTREAM-README.md:51-61), so set the real namespace there and
  substitute it in every command below.
- Example hosts: `apps.example.com` (cluster ingress), `keycloak.apps.example.com`
  (OIDC issuer), `maas.apps.example.com` (MaaS route). Replace with the cluster's real
  hosts before applying anything (network/README.md:176-180).
- `oc` is assumed logged in to the target cluster with the permissions listed in
  installer/UPSTREAM-README.md:34-39.

---

## 0. Prerequisites

1. **Cluster:** OpenShift 4.22 on amd64 (the installer requires 4.20+ on amd64 nodes,
   installer/UPSTREAM-README.md:20-21; this design pins 4.22, DESIGN.md:30-31). The
   default OVN-Kubernetes network plugin is required for the EgressFirewall in step 4
   (installer/UPSTREAM-README.md:20-21; network/README.md:11).
2. **Hardware per runtime:** bare metal workers for `kata`; AWS (peer pods) for
   `kata-remote` — one runtime per cluster (DESIGN.md:14, DESIGN.md:74-75).
3. **FIPS is an install-time decision.** If the customer requires FIPS mode, the cluster
   must be installed with `fips: true` — it cannot be enabled after deployment
   (docs/fips.md:18). See the README FIPS section and docs/fips.md:128-158 for what that
   does and does not cover.
4. **Installer host tooling:** `uv` (or Python 3.12 + PyYAML from the test image),
   `oc`, `kubectl`, `openssl`, Helm 3.17.3+ (installer/UPSTREAM-README.md:23-25). The
   installer is a uv script pinned to Python 3.12 and `PyYAML==6.0.3`
   (installer/install.py:1-7); the test image is built from `installer/Containerfile.test:1-2`
   and used as in validate/README.md:240-246.
5. **PostgreSQL 15+** reachable from the target namespace, and an **OIDC provider**
   (Keycloak) with a confidential browser client using PKCE S256
   (installer/UPSTREAM-README.md:29-33). The installer installs neither
   (installer/UPSTREAM-README.md:41-42).
6. **Red Hat catalog access** for the two operators (connected case).

**Check:** `oc version`, `helm version`, `uv --version` all succeed, and
`oc get clusterversion` reports 4.22.x (cluster-version read is a preflight check,
installer/WHAT-IT-DOES.md:62).

---

## 1. Operators and KataConfig

### 1.1 Apply the operator manifests

Apply OSC first, then Agent Sandbox (independent of OSC), from `operators/`:

```shell
cd operators
oc apply -f sandboxed-containers/00-namespace.yaml
oc apply -f sandboxed-containers/01-operatorgroup.yaml
oc apply -f sandboxed-containers/02-subscription.yaml
oc apply -f agent-sandbox/00-namespace.yaml
oc apply -f agent-sandbox/01-operatorgroup.yaml
oc apply -f agent-sandbox/02-subscription.yaml
```

Source: operators/README.md:30-50 (apply order; both Subscriptions pin
`installPlanApproval: Manual`, operators/README.md:17-22).

### 1.2 Approve the InstallPlans and wait for the CSVs

With Manual approval, approve the first InstallPlan per operator and wait for
`Succeeded` on `sandboxed-containers-operator.v1.13.1` and
`agent-sandbox-operator.v0.9.0` (operators/README.md:52-77).

### 1.3 KataConfig — choose exactly one file

- Bare metal: `oc apply -f sandboxed-containers/10-kataconfig-baremetal.yaml`
- Cloud/AWS peer pods: create the `peer-pods-cm` ConfigMap and credentials **first**
  (ports 15150/9000 between worker security groups, IRSA or CCO credentials),
  then `oc apply -f sandboxed-containers/11-kataconfig-peerpods.yaml`
  (operators/README.md:26-28, operators/README.md:126-176).
- AWS workers with nested virtualization (OSC "Amazon Web Services nested", Technology
  Preview): dedicated MachineSet plus a per-instance EC2 CPU-option change — see
  [runbook-kata-aws.md](runbook-kata-aws.md).

**Warning:** creating the KataConfig CR reboots **all** selected worker nodes via
MachineConfig — 10 to 60+ minutes — and deleting it reboots them again. Do not create it
while workers carry critical workloads (operators/README.md:79-98).

**Check:**

```shell
oc get csv -n openshift-sandboxed-containers-operator
oc get csv -n agent-sandbox-system
oc get crd sandboxes.agents.x-k8s.io -o jsonpath='{.spec.versions[*].name}'
oc get runtimeclass
```

Expect CSVs `Succeeded` (operators/README.md:71-77), the CRD serving `v1beta1`
(operators/README.md:112-116), and after the KataConfig completes, `kata` (bare metal) or
`kata-remote` (cloud) in the RuntimeClass list (operators/README.md:102-106). Wait until
`oc get kataconfig` shows the KataNodes installed and `InProgress` False without a reason
(kata/README.md:257-265).

---

## 2. RuntimeClass with the sandbox-attachable label

Create **our own** RuntimeClass (not a label on the operator-owned object — the label is
lost if the operator recreates the class; kata/README.md:107-145), then apply the
matching values overlay in step 6.2:

```shell
# bare metal:
oc apply -f kata/openshell-kata.yaml
# cloud:
oc apply -f kata/openshell-kata-remote.yaml
```

The class carries `openshell.ai/sandbox-attachable: "true"` at creation
(kata/openshell-kata.yaml:14-18) — **required**: the OpenShell driver's resource admission
denies any RuntimeClass in the sandbox pod template without that fixed label
(kata/README.md:32-91, quote at kata/README.md:73-74).

Keep `handler`/`overhead`/`scheduling` in sync with the operator's class after OSC
upgrades (kata/README.md:138-141).

**Check:**

```shell
oc get runtimeclass openshell-kata \
  -o jsonpath='{.metadata.labels.openshell\.ai/sandbox-attachable}'
```

Expect `true` (kata/README.md:274-275). After step 8's sandbox test, also verify a
workload pod got the class: `oc get pod <sandbox-pod> -o
jsonpath='{.spec.runtimeClassName}'` (kata/README.md:288-295).

---

## 3. OIDC first: Keycloak realm and clients

**Do this before the installer.** The gateway cannot start without a reachable OIDC
issuer: `JwksCache::new` runs at startup and its failure is fatal ("OIDC initialization
failed"), and the installer itself requires the `oidc` config block — a placeholder issuer
cannot be used, even for an mTLS-only test (FINDINGS.md:428-436;
`src/odh-openshell/crates/openshell-server/src/lib.rs:931-933` as cited there;
`repo/installer/install.py:286`). The realm must therefore exist and be reachable **from the
gateway pod** before install, and the gateway must trust the issuer's CA via `oidc.ca_file`
— Keycloak's edge-terminated Route is signed by the ingress CA, which step 2 exports
(discovery over TLS with the ingress CA verified live, FINDINGS.md:436, 491-492).

1. **Realm and clients.** Existing realm → run
   `keycloak/configure-openshell-clients.sh` (dry-run first); brand-new realm on an
   operator-managed Keycloak → apply `keycloak/realm-import.yaml`, then delete the import
   CR when `Done=true, HasErrors=false` (keycloak/README.md:19-38). The script/CR create
   the roles, groups, the API/dashboard/CLI clients and the audience mappers the
   installer's `oidc` block needs (keycloak/README.md:42-66). Method 1 invocation
   (keycloak/README.md:74-88):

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

   Output: `secrets/dashboard-client-secret.txt`, mode 0600, value never echoed
   (keycloak/README.md:90-91). The password is passed via `KC_CLI_PASSWORD`, never as an
   argv argument (keycloak/README.md:93-102).

2. **OIDC CA file.** Keycloak's Route is edge-terminated by the OpenShift router, so its
   certificate is signed by the ingress CA; export it for `oidc.ca_file`
   (keycloak/README.md:154-165):

   ```shell
   oc -n openshift-config-managed get configmap default-ingress-cert \
     -o jsonpath='{.data.ca-bundle\.crt}' > ingress-ca.crt
   ```

3. **Verify the issuer** before wiring it into the installer config
   (keycloak/README.md:167-177):

   ```shell
   curl --cacert ingress-ca.crt \
     'https://keycloak.apps.example.com/realms/openshell/.well-known/openid-configuration' \
     | jq -r .issuer
   ```

4. **Test user and first login.** With the installer's config the gateway API is OIDC-only:
   `mtls_auth.enabled` defaults to false and the installer render does not set it, so CLI
   calls need an OIDC user token holding `openshell-admin` or `openshell-user` — the
   chart's client certificate alone does not authorize them (FINDINGS.md:463-466). Direct
   access grants are off on the CLI client, so plan for at least one user with one of
   those roles and one interactive browser login: the installer's next steps run
   `openshell gateway add --oidc-issuer ...`, which opens a browser (FINDINGS.md:466-469).
   CLI sign-in gotcha (live): a browser already signed in to the IdP silently reuses that
   session for the callback — to actually exercise the sign-in, use a clean private window
   or add `prompt=login` to the auth URL (FINDINGS.md:714-720).

**Check:** the `curl` above prints exactly `https://keycloak.apps.example.com/realms/openshell`
— `oidc.issuer` must match this string exactly (keycloak/README.md:176-177). Map every
`oidc` field from the table keycloak/README.md:181-193 into the private config copy.

---

## 4. Namespace, EgressFirewall, NetworkPolicies

Apply the network manifests **before the chart install** — the EgressFirewall's final
`0.0.0.0/0` deny also blocks the kube API (it is NATed to control-plane node IPs), so the
6443 allow rule (EF-05) must exist before the certgen hook Job runs; an EF added later
without that rule hangs the first `helm upgrade` (network/README.md:78-84,
network/README.md:190-194, FINDINGS.md:263-264).

```shell
oc apply -f network/egressfirewall.yaml
oc apply -f network/networkpolicy-gateway-ingress.yaml
```

Rules: allow control-plane nodes on TCP 6443, MaaS and Keycloak on 443 (dnsName), then
deny all — first match wins (network/README.md:74-105). The gateway-ingress NetworkPolicy
lets in only the router, sandbox supervisors, dashboard and Prometheus
(network/README.md:107-129). Sandbox L7 egress is the OpenShell policy example
`network/openshell-policy-example.yaml`, applied per sandbox at create time
(network/README.md:147-164); namespace NetworkPolicies cannot restrict the supervisor
(egress control rests on OpenShell policy + the EgressFirewall, network/README.md:38-59).

**Check:** `oc get egressfirewall default -n openshell-team -o yaml` shows the 6443/443
allows before the deny (network/README.md:76-105), and the namespace exists with no
workloads yet (apply order step 1, network/README.md:187-195).

---

## 5. Private ingress CA ConfigMap — before install

On clusters whose ingress operator uses a private/self-signed CA (the assumed case,
FINDINGS.md:227-231), sandbox supervisors need that CA to call MaaS over HTTPS — option
a. **Create the ConfigMap before installing with the overlay**: the gateway mounts it as
a non-optional volume, so a missing ConfigMap stops the gateway from starting, and
creating it first prevents anyone else planting a ConfigMap under that name with their
own CA (security review AR-01/AR-02, docs/security-review.md:233-235; config/README.md:123-127):

```shell
bash config/ingress-ca-configmap.sh --namespace openshell-team
# add --dry-run to print the oc commands first
```

The script reads `default-ingress-cert` (key `ca-bundle.crt`) in
`openshift-config-managed` and applies ConfigMap `openshell-ingress-ca` (key `ca.crt`) in
the gateway namespace; certificates only, no secrets (config/ingress-ca-configmap.sh:14-22,
config/README.md:130-137). Requires gateway chart **0.1.7+** — the installer rejects the
value on older charts instead of silently ignoring it (config/README.md:143-146;
installer/install.py `MIN_ADDITIONAL_CA_CHART`, listed as a local change in
installer/PROVENANCE.md:3-5 and FINDINGS.md:354-363).

**Check:** `oc -n openshell-team get configmap openshell-ingress-ca` exists
(checked post-install by `validate.py status --expect-additional-ca`,
validate/README.md:42-44).

**Inside the sandbox (live-verified):** the supervisor terminates TLS and re-originates it
upstream, so in-sandbox clients see the issuer `CN=OpenShell Sandbox CA` — not the ingress
CA (FINDINGS.md:559-561). Every in-sandbox TLS client is pointed at the provisioned bundle
`/run/openshell-supervisor-ca/material/ca-bundle.crt` via `SSL_CERT_FILE` (and
`CURL_CA_BUNDLE`, `REQUESTS_CA_BUNDLE`, `GIT_SSL_CAINFO`; FINDINGS.md:520-522). A client
that brings its own CA bundle — Python certifi, Java truststores — fails with
"self-signed certificate in certificate chain"; point it at the `SSL_CERT_FILE` bundle
instead (FINDINGS.md:573-575).

---

## 6. Installer config, secrets, overlays, install

### 6.1 Copy the config and create the secret files

Copy a checked-in config (`config/interim-odh.json` or `config/rhoai-3.6.json`) out of
the checkout with mode 600 (installer/UPSTREAM-README.md:51-61). Create under `secrets/`
beside the config, mode 600, never committed (config/README.md:58-64):

- `secrets/gateway-db-uri.txt` — PostgreSQL URI with `sslmode=verify-full`
  (config/README.md:66-74; creation pattern installer/UPSTREAM-README.md:92-99).
- `secrets/dashboard-client-secret.txt` — from step 3 (config/README.md:75-79).
- `secrets/ingress-ca.crt` — from step 3 (config/README.md:80-85).

Set `namespace`, `oidc.*` (issuer/audience/client ids from keycloak/README.md:181-193)
and hosts in the copy.

### 6.2 Values overlays

Add the overlays to `gateway.values_files` in the private config copy — paths resolve
relative to the config file; the overlay merge order is listed order, and any key outside
the installer allowlist fails the run (kata/README.md:276-283):

```json
"gateway": { "...": "...", "values_files": ["config/values/kata.yaml",
             "config/values/ingress-ca.yaml"] }
```

- `config/values/kata.yaml:23-24` — `server.defaultRuntimeClassName: openshell-kata`
  (bare metal; use `config/values/kata-remote.yaml:84-85` in the cloud; never both
  overlays in one config, one runtime class per gateway, DESIGN.md:74-75).
- `config/values/ingress-ca.yaml:53-55` —
  `supervisor.network.additionalCaConfigMapName: openshell-ingress-ca` (option a, step 5).

Overlay paths resolve **relative to the config file**, so the private config copy needs
the overlay files next to it (copy them from `repo/config/values/`) or the paths adjusted
to match — the same rule as the `secrets/` directory (kata/README.md:278-279;
config/README.md:60-64).

### 6.3 `--check`, then `--preflight`, then install

```shell
installer/install.py --config "$CONFIG_DIR/config.json" --check
installer/install.py --config "$CONFIG_DIR/config.json" --preflight
installer/install.py --config "$CONFIG_DIR/config.json"
```

`--check` renders charts offline with no cluster access; `--preflight` adds read-only
cluster checks; the bare command installs both releases (`openshell`,
`openshell-dashboard`) (installer/UPSTREAM-README.md:207-225;
installer/WHAT-IT-DOES.md:9-11, installer/WHAT-IT-DOES.md:33-35). Pass `--context` to
target a non-current kubeconfig context (installer/UPSTREAM-README.md:222-223).

**Check:** `--check` exits 0 ("Both charts rendered successfully") with **no
unpinned-image warning** — digest pins are mandatory for the air-gap case and checked
here (docs/security-review.md:147, docs/security-review.md:250-251;
config/README.md:18-31). Preflight reports "Cluster preflight passed; no installation
resources were changed" (same wording observed live, FINDINGS.md:293). After install, the
command prints the gateway and dashboard URLs (installer/UPSTREAM-README.md:222-225).

**Namespace ownership.** Let the installer create the namespace — it labels it
`openshell.ai/installer: odh-dashboard` (installer/install.py:28-29, installer/install.py:1196).
If the namespace exists without that label, a rerun over existing installer state or
gateway key material requires `--adopt-existing`, because the installer cannot tell its
earlier objects from objects someone else created (installer/install.py:1288-1298). The
live run created the namespace by hand first, so reruns may need the flag
(FINDINGS.md:502-503): either let the installer create the namespace, or add the
ownership label before installing.

---

## 7. MaaS provider

1. **Token:** MaaS accepts only API keys with the `sk-oai-` prefix; create one in the RHOAI
   dashboard (Gen AI studio → API keys; plaintext shown once) and save it into a 0600 file
   under `secrets/` (providers/README.md:234-252). Key lifetime is chosen at creation and
   capped by the tenant (providers/README.md:253-256).
2. **Register the provider** against the gateway with the OpenShell CLI:

   ```shell
   MAAS_TOKEN_FILE=secrets/maas-token.txt \
     providers/configure-maas-provider.sh --dry-run   # inspect first
   MAAS_TOKEN_FILE=secrets/maas-token.txt providers/configure-maas-provider.sh
   ```

   The token is passed via env only, never argv (providers/README.md:248-249;
   docs/security-review.md:136). The profile pins the MaaS host
   (`maas.apps.example.com` placeholder) and the `/v1/models`, `/v1/chat/completions`
   L7 allowlist (providers/README.md:60-65, network/README.md:149-152).
3. **`allowed_ips` for private-IP MaaS:** if the MaaS host resolves to a private address
   (internal LB, private cluster — the normal disconnected-government case), the policy
   endpoint needs `allowed_ips`, or the supervisor's SSRF guard drops the connection and
   the only symptom is a bare `NET:FAIL [LOW]` in the supervisor log
   (config/README.md:154-158, docs/security-review.md:152, network/README.md:166-172).
4. **Attach at sandbox create** (providers/README.md:298-304):

   ```shell
   openshell sandbox create --name <sandbox> --from <workload-image> --provider maas \
     --env "OPENAI_BASE_URL=https://maas.apps.example.com/v1" -- sleep infinity
   ```

   The sandbox's `OPENAI_API_KEY` holds a *revisioned* placeholder
   (`openshell:resolve:env:v<N>_...`); the unversioned
   `openshell:resolve:env:OPENAI_API_KEY` is rejected by the supervisor with HTTP 500
   `credential_unavailable` for endpoint-bound credentials, so clients send the value of
   `$OPENAI_API_KEY` verbatim and never hard-code a placeholder
   (providers/README.md:116-125, FINDINGS.md:799-802).

5. **Policy mechanics (live findings).** Attach the policy at `sandbox create --policy`:
   `policy set` cannot replace the default filesystem policy on a live sandbox
   (FINDINGS.md:529-530). The policy file must be exactly one YAML document — no leading
   `---` — and include `version: 1` (FINDINGS.md:531). Binary paths are canonical:
   `/usr/bin/bash`, not `/bin/bash` (FINDINGS.md:532). A denial logs
   `NET:REFUSE`/`DENIED`, not `NET:FAIL` (FINDINGS.md:533), and L7 `rest` endpoints
   accept only TLS (FINDINGS.md:534).

**Check:** `validate.py maas` sends a minimal chat completion from inside a sandbox and
verifies the real key never enters it (placeholder-rewrite; key prefix scan). The probe
reads the bearer from the sandbox's own `$OPENAI_API_KEY` inside the sandbox shell — pass
`--placeholder` only to override, never a hard-coded placeholder — see
validate/README.md:236-272 and the command at validate/README.md:264-268.

**Before MaaS tests after a cluster resume:** check every MaaS gateway pod individually
(port-forward to each pod) before running MaaS tests. After a power cycle, a MaaS gateway
pod's Envoy can fail to load the Kuadrant wasm plugin and never retry; the plugin fails
closed, so every request on that pod — about half the traffic through the route, inference
included — gets an empty-body HTTP 503 (`wasm_fail_stream`), unrelated to OpenShell.
Deleting the pod reloads the plugin (FINDINGS.md:776-789).

---

## 8. Validate

Run the repo's validation script after install, then the installer's authorization checks:

```shell
python validate/validate.py status --namespace openshell-team \
  --expect-additional-ca --expect-runtime-class openshell-kata --log-lines 1000
python validate/validate.py lifecycle --namespace openshell-team --yes \
  --sandbox-name validate-o13 --timeout 300
python validate/validate.py ca-trust --namespace openshell-team --yes \
  --sandbox <sandbox> --url https://maas.apps.example.com --log-lines 1000
python validate/validate.py egress --namespace openshell-team --yes --sandbox <sandbox> \
  --deny-url https://example.com --allow-url https://maas.apps.example.com
```

Sources: `status` (validate/README.md:31-72), `lifecycle` (validate/README.md:74-105),
`ca-trust` (validate/README.md:130-147), `egress` (validate/README.md:107-128),
`maas` (validate/README.md:236-272). The script never reads Secret contents; exit codes:
0 pass, 1 any FAIL, 2 write subcommand without `--yes` (validate/README.md:12-14,
validate/README.md:25-27).

**Sandbox image needs a TLS client.** The default ODH sandbox image has no curl, openssl
or python (FINDINGS.md:523), so `ca-trust`, `egress` and `maas` probes exit 127 and the
validator reports SKIP with a `--from` hint (validate/README.md:315-337). For HTTPS
checks create the probe sandbox from an image with curl — UBI 9 worked live, pulled by
the cluster itself (FINDINGS.md:556-557, 572):

```shell
openshell sandbox create --name <probe> \
  --from registry.access.redhat.com/ubi9/ubi@sha256:0101e9eef89921460f0a0d35d32eac85f4197b184b7bf110ef49692d48ca5b90 \
  --policy <policy.yaml> --detach -- sleep 600
```

(The verified UBI 9.9 digest has no `/usr/bin/curl.minimal`; listing it in the policy is
harmless, FINDINGS.md:576. Remember to allow the image's curl path in the policy,
validate/README.md:343-344.)

Then the installer's own read-only gateway authorization check
(`--namespace`, `--dashboard-url`, `--allowed-workspace`, `--denied-workspace`,
`--admin-role`, `--admin-token-file`, `--user-token-file` are required args,
installer/verify.py:225-243; it checks the dashboard BFF and public Route,
validate/README.md:4-8).

**Check:** every command exits 0. A `NET:FAIL` hit in `status` is a FAIL and means a CA or
SSRF problem — go to step 9.4 (validate/README.md:45-55).

**CLI sessions expire.** In the live run a CLI token stopped working after a few hours
(`invalid_grant: Token is not active`); re-run `openshell gateway login` before
continuing a long test run (FINDINGS.md:550-551). `gateway login` waits only 120 s for
the callback, and a browser already signed in to the IdP silently reuses that session —
use a clean private window or add `prompt=login` to the auth URL to force the login form
(FINDINGS.md:714-720).

---

## 9. Day-2 operations

### 9.1 CA rotation

After the ingress CA changes: re-run `config/ingress-ca-configmap.sh`, then
`oc rollout restart deployment/openshell -n openshell-team` (the mount is not
checksummed, so the gateway otherwise keeps staging the old bundle), then **recreate
existing sandboxes** — sandboxes pick up the CA only when they are created
(config/README.md:148-152; FINDINGS.md:322).

### 9.2 MaaS key rotation

Create a new key in MaaS, then re-register it on the existing provider:
`MAAS_TOKEN_FILE=... providers/configure-maas-provider.sh --rotate` (runs
`openshell provider update maas --credential OPENAI_API_KEY --wait`), then restart
long-running agent processes in affected sandboxes so they pick up the new placeholder
revision (providers/README.md:257-263). Revocation is permanent and per key
(providers/README.md:264-267).

### 9.3 Upgrades

Rerun the installer with a config copy that changes only chart versions and image pins —
it runs `helm upgrade` on both releases and keeps the gateway's TLS/JWT/credential keys;
back up the database and the KEK secret first (an older gateway cannot start against a
migrated schema) (installer/UPSTREAM-README.md:450-506). A chart bump restarts the gateway
deployment via the upgrade (installer/UPSTREAM-README.md:452-457; restart semantics also
noted for CA changes at config/README.md:148-151). Existing sandboxes keep their
supervisor/sandbox images — and, per 9.1, their CA — until they are recreated
(installer/UPSTREAM-README.md:518-520, FINDINGS.md:322). The interim→RHOAI 3.6 switch is
**not** an upgrade: uninstall, then install fresh into a new namespace
(config/README.md:87-96).

### 9.4 Troubleshooting

| Symptom | Meaning and fix | Source |
|---|---|---|
| Bare `NET:FAIL [LOW]` in supervisor logs | A CA failure or a private-IP destination without `allowed_ips`; check the `openshell-ingress-ca` ConfigMap (step 5) and the policy endpoint's `allowed_ips` (step 7.3) | FINDINGS.md:322-324, config/README.md:154-158, validate/README.md:53-55 |
| Gateway dies with "OIDC initialization failed" | The issuer was unreachable at gateway start; the OIDC realm must exist and be reachable **before** install, including CA trust via `oidc.ca_file` | FINDINGS.md:428-436, installer/UPSTREAM-README.md:697-698 |
| Sandbox egress returns EIO / broker panic | Egress broker panic on RHCOS 5.14 kernels affected chart/images 0.1.10 only; fixed upstream in 0.1.11. Our pins (0.1.7 interim, 0.1.3 target) are unaffected — never pin 0.1.10/0.1.10-rhaiv.* | FINDINGS.md:248-252, network/README.md:242-243 |
| Sandbox CRs exist but pods are gone | Happens after a cluster restart or park/resume: Sandbox CRs and workspace PVCs survive but the workload and supervisor pods do not come back; recreate the sandboxes — see 9.5 | FINDINGS.md:409, 596-602, validate/README.md:61-64 |
| In-sandbox TLS client fails with "self-signed certificate in certificate chain" | The tool is using its own CA bundle (Python certifi, Java truststore) while the supervisor re-terminates TLS; point it at `SSL_CERT_FILE` (`/run/openshell-supervisor-ca/material/ca-bundle.crt`) instead | FINDINGS.md:561, 573-575 |
| `ca-trust`/`egress`/`maas` report SKIP (rc 127) | The sandbox image has no curl; recreate the probe sandbox from an image with curl via `sandbox create --from` (e.g. UBI 9 by digest, step 8) | FINDINGS.md:523, 538, 542, 572; validate/README.md:315-337 |
| Gateway logs 429 "storage is (re)initializing" / watch "resourceVersion too old" during API-server rollouts | Transient driver warnings on clusters where DWO 1.1.1 / Dev Spaces front every exec (including sandbox exec) with a validate-exec webhook (`failurePolicy: Fail`, no selector); they clear by themselves — no action, and no OIDC/JWKS errors | FINDINGS.md:547-550 |
| First sandbox create fails with `Error 127` | Supervisor/sandbox images still pulling on the node; retry | installer/UPSTREAM-README.md:700 |
| `ImagePullBackOff` | Mirror/IDMS/digest/pull-secret checks (air-gap: docs/runbook-airgapped.md) | installer/UPSTREAM-README.md:699 |

### 9.5 After a cluster restart or park/resume

Sandboxes do not come back by themselves. Observed live after an overnight power-down:
the gateway (`openshell-0`) and dashboard pods returned on their own, but the sandbox's
workload and `os-supervisor-<uid>` pods were not recreated — the `Sandbox` CR and the
workspace PVC survive (FINDINGS.md:596-598, 601-602). Whether OpenShell or Agent Sandbox
can reconcile this automatically is open (FINDINGS.md:602-603).

1. Compare Sandbox CRs against their pods (workload/supervisor pods are named
   `<workspace>--<name>` and `os-supervisor-<uid>`, FINDINGS.md:514-515):

   ```shell
   oc -n openshell-team get sandboxes.agents.x-k8s.io
   oc -n openshell-team get pods
   ```

2. For each sandbox whose pods are missing, recreate it through the CLI with the same
   policy (FINDINGS.md:599-600):

   ```shell
   openshell sandbox delete <name>
   openshell sandbox create --name <name> --policy <policy.yaml> --detach -- sleep infinity
   ```

   Workspace PVCs survive the restart (FINDINGS.md:601-602).

### 9.6 See sandboxes in the OpenShift AI dashboard (Developer Preview)

OpenShift AI 3.5 can list OpenShell-managed Sandbox CRs per project under
**AI hub → Agents** (Developer Preview, "View running agent deployments in the
dashboard"), but the view is hidden by default (FINDINGS.md:686-689). To enable it for
everyone, a cluster administrator sets `agentOps: true` under `spec.dashboardConfig` of
the `OdhDashboardConfig` named `odh-dashboard-config` in `redhat-ods-applications`
(FINDINGS.md:698-699). This affects every dashboard user — back up the CR first, and set
the flag back to `false` to undo (FINDINGS.md:701-703):

```yaml
kind: OdhDashboardConfig
metadata:
  name: odh-dashboard-config
  namespace: redhat-ods-applications
spec:
  dashboardConfig:
    agentOps: true   # merge patch keeps every other dashboardConfig key
```

```shell
oc get odhdashboardconfig odh-dashboard-config -n redhat-ods-applications -o yaml > odh-dashboard-config-backup.yaml
oc patch odhdashboardconfig odh-dashboard-config -n redhat-ods-applications --type merge -p '{"spec":{"dashboardConfig":{"agentOps":true}}}'
```

To try it in one browser only, with no cluster change, open the dashboard URL with
`?devFeatureFlags=agentOps=true,agentOpsDeploy=true` appended (`agentOpsDeploy` has no CRD
field; it is browser-only) (FINDINGS.md:694-695, 703-704). What you see: **AI hub →
Agents** — select the project that holds the sandboxes (e.g. `openshell-team`), and each
sandbox is listed as `<workspace>--<name>` with resource type agent, its workload status,
and Sandbox "Sandboxed"; the framework is blank for OpenShell sandboxes. There is no
Agents tab on the project page (FINDINGS.md:696-697). Caveats: Developer Preview; the 3.5
release notes do not name the flag; and a planned change may replace this view in a later
release (FINDINGS.md:707-710).
