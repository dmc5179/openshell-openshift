# Security review — OpenShell on OpenShift deployment repo (first pass, O14a)

Reviewer: automated first pass (Claude), 2026-12-08. Static/offline review only — no cluster
access, nothing downloaded, no images or binaries run. This file is the only file added or
changed by this review.

## 1. Scope and method

Files read at 2026-12-08 12:16–12:26 UTC (line numbers refer to the repo state at those times;
`installer/install.py` and `config/` are being edited concurrently by another worker — their
observed mtimes were 2026-12-07 19:57 and 2026-12-07 20:09–20:15 UTC respectively).

Rendered offline (all in a scratch dir outside `repo/`, deleted afterwards; no network):

- Charts unpacked from local `repo/out/charts/helm-chart-0.1.7.tgz` and
  `repo/out/charts/console-0.1.5.tgz` (Chart.yaml confirms appVersion 0.1.7 / 0.1.5).
- Values produced by the installer's own code (`chart_values()`, `resolve_main_hosts()`,
  `load_config()`) against a copy of `repo/config/interim-odh.json` with dummy secret files
  (`secrets/gateway-db-uri.txt`, `secrets/dashboard-client-secret.txt`, `secrets/ingress-ca.crt`,
  mode 0600, placeholder contents). Placeholder apps domain `apps.example.com` → hosts
  `gateway-openshell.apps.example.com` / `dashboard-openshell.apps.example.com`.
- Installer offline check run for method fidelity:
  `install.py --config <copy> --check --gateway-chart-directory <helm-chart-0.1.7> --dashboard-chart-directory <console-0.1.5>`
  → "Both charts rendered successfully" (exit 0), no unpinned-image warning, at 12:17:30 UTC.
- `helm template` (helm v3.19.5) with the installer's values and the installer's API-version
  flags (`--api-versions route.openshift.io/v1 --api-versions agents.x-k8s.io/v1beta1`),
  namespace `openshell` (the config namespace, matching what the installer passes):
  1. gateway default values → `gateway-default.yaml` (804 lines, 19 objects),
  2. gateway values + `supervisor.network.additionalCaConfigMapName=openshell-ingress-ca`
     (set directly in values because the installer's allowlist cannot pass it — SR-04) →
     `gateway-addca.yaml`,
  3. console with installer dashboard values → `console.yaml` (267 lines, 5 objects).

Note: rendering from the unpacked tgz (as the installer does after `helm pull`) does not set
`global.image.tag`; the `--check` local-directory path does. RBAC objects are identical in both.

Scope also covered: `repo/installer/verify.py`, `repo/keycloak/configure-openshell-clients.sh`,
`repo/providers/configure-maas-provider.sh` + `maas-profile.yaml`, `repo/mirror/mirror-charts.sh`,
`repo/mirror/make-installer-host-bundle.sh`, `repo/mirror/idms.yaml`, `repo/operators/**`,
`repo/kata/*.yaml`, `repo/keycloak/realm-import.yaml`, `repo/config/` and
`repo/config/values/kata*.yaml`, `.gitignore`, `repo/docs/fips.md`, and the vendored upstream
driver source under `src/odh-openshell/crates/openshell-driver-kubernetes/` for the two known
runtime behaviors. **`repo/config/ingress-ca-configmap.sh` does not exist** (searched the whole
repo; nothing matches — unverified whether another task is about to add it).

Known design facts checked against (`FINDINGS.md` §11/11b/12): all four confirmed below
(SR-15, SR-04/SR-02, SR-11, SR-16).

## 2. Inventory — rendered RBAC and cluster-scoped objects

### 2a. Gateway chart 0.1.7, release `openshell`, namespace `openshell`

| Object (rendered) | Kind | Scope | Rules / notes | Created by | Survives `helm uninstall`? |
|---|---|---|---|---|---|
| `openshell-node-reader-openshell` | ClusterRole | Cluster | `nodes` get/list/watch; `tokenreviews` create; `runtimeclasses` get; `priorityclasses` get; `namespaces` get. No wildcards, no escalate/bind/impersonate | Helm (`templates/clusterrole.yaml`) | No |
| `openshell-node-reader-openshell` | ClusterRoleBinding | Cluster | Binds the ClusterRole to SA `openshell/openshell` | Helm | No |
| `openshell` (gateway) | ServiceAccount | ns | No imagePullSecrets; no special annotations | Helm | No |
| `openshell-sandbox` | ServiceAccount | ns | Used by sandbox workload pods; has **no** RBAC bindings (workload pods do not call the API) | Helm | No |
| `openshell-peer` | Role | ns | `pods` get only | Helm | No |
| `openshell-sandbox` | Role | ns | `sandboxes(+status)` create/delete/get/list/patch/update/watch; `events` get/list/watch; `pods` create/delete/get/list/patch/watch; `services` create/get; `secrets` create/delete; `networkpolicies` create/get. **No** secrets get/list — the driver cannot read existing Secrets. With the additional-CA variant only: `configmaps` get/create (rendered `gateway-addca.yaml`; template `templates/role.yaml:78`) | Helm | No |
| `openshell-peer`, `openshell-sandbox` | RoleBinding ×2 | ns | Both bind to SA `openshell` (the gateway), not to the workload SA | Helm | No |
| `openshell-certgen` | ServiceAccount | ns | Helm hook `pre-install,pre-upgrade`, weight −30, **delete-policy `before-hook-creation` only** | Helm hook (`templates/certgen.yaml:16`) | **Yes — SR-01** |
| `openshell-certgen` | Role | ns | `secrets` get/create (+ `configmaps` get/create/update only if Gateway API backendTLSPolicy enabled — not rendered here) | Helm hook (`templates/certgen.yaml:28`) | **Yes — SR-01** |
| `openshell-certgen` | RoleBinding | ns | SA `openshell-certgen` → Role `openshell-certgen` | Helm hook (`templates/certgen.yaml:49`) | **Yes — SR-01** |
| `openshell-certgen` | Job | ns | Hook −20, delete-policy `before-hook-creation,hook-succeeded`, ttl 300; runs `openshell-gateway generate-certs` with the gateway image (digest-pinned), hard container SecurityContext, writes `openshell-server-tls`, `openshell-client-tls`, `openshell-jwt-keys` | Helm hook (`templates/certgen.yaml:69`) | Job deleted on success; **the Secrets it creates are not Helm-owned → yes (SR-02)** |
| `openshell-credential-storage-key-encryption-key` | Secret | ns | Opaque, key `key-encryption-key`; value generated client-side at render time (`randBytes 32`); `helm.sh/resource-policy: keep` | Helm (`templates/credential-storage-key-encryption-key-secret.yaml:7`) | **Yes — SR-03** |
| `openshell-config` | ConfigMap | ns | `gateway.toml` (issuer, audience, image digests, `workspace_mode=shared`; no secret values) | Helm | No |
| `openshell` | Deployment | ns | 1 replica; SA `openshell`; container `openshell-gateway` image `quay.io/opendatahub/odh-openshell-gateway@sha256:8f7f…403f` (digest-pinned); SecurityContext `runAsNonRoot: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, `seccompProfile RuntimeDefault`; podSecurityContext null and `runAsUser` null (installer sets both null so restricted-v2 SCC assigns the UID); no hostNetwork/hostPID/hostIPC; no privileged containers; mounts `openshell-jwt-keys` (defaultMode 0400), `openshell-server-tls`, `openshell-oidc-ca`, projected SA token (audience `openshell-gateway-peer`, 3600 s) | Helm | No |
| `openshell`, `openshell-peer` | Service ×2 | ns | clusterIP; gateway gRPC 8080/peer port | Helm | No |
| `openshell` | Route | ns | TLS **passthrough** (gateway terminates TLS with `openshell-server-tls`) | Helm | No |
| `openshell-sandbox-ssh` | NetworkPolicy | ns | Ingress-only: TCP 2222 to pods `openshell.ai/managed-by: openshell` from gateway pods in the release namespace. It is the **only** NP the chart renders; the gateway pod itself has no NP (SR-07) | Helm | No |

Not rendered with the installer's values (all conditional, confirmed off): shared-supervisor
Deployment/NetworkPolicy/HPA/PDB (`supervisor_topology` not `gateway`), kubernetes-secrets
credential-driver namespace+RBAC (driver disabled — default is encrypted-DB storage, SR-03),
`workspace-secret-source` Role/RoleBinding, Gateway API `grpcroute`/`backend-tls-policy`,
cert-manager PKI, PVC-rule in Role `openshell-sandbox` (needs `allowDriverConfig`).

**Additional-CA variant deltas** (`gateway-addca.yaml`): Role `openshell-sandbox` gains
`configmaps` get/create; `gateway.toml` gains `additional_ca_bundle`; the Deployment mounts
ConfigMap `openshell-ingress-ca` (key `ca.crt`) read-only at `/etc/openshell-tls/additional-ca-source/ca.crt`.
The chart does **not** create `openshell-ingress-ca` — it must pre-exist in the namespace and is
not Helm-owned. At runtime the driver copies it into immutable, content-addressed
`openshell-additional-ca-<hash>` ConfigMaps (`driver.rs:139`, `driver.rs:151`, `driver.rs:200`)
that Helm does not own → teardown list. This matches FINDINGS.md §11b.

### 2b. Console chart 0.1.5, release `openshell-dashboard`

| Object | Kind | Scope | Rules / notes | Created by | Survives uninstall? |
|---|---|---|---|---|---|
| `openshell-dashboard` | ServiceAccount | ns | plain | Helm | No |
| `openshell-dashboard` | Deployment | ns | 2 containers: dashboard (digest-pinned ODH image) and oauth2-proxy (`registry.access.redhat.com/hi/oauth2-proxy@sha256:fa45…8edf`); both with `runAsNonRoot`, `drop ALL`, no privilege escalation, RuntimeDefault seccomp; secrets via env from Secret `openshell-dashboard-oidc` (existingSecret; created by the installer) | Helm | No |
| `openshell-dashboard` | Service | ns | 4180 | Helm | No |
| `openshell-dashboard` | Route | ns | TLS **edge**, `insecureEdgeTerminationPolicy: Redirect` | Helm | No |
| `openshell-dashboard` | NetworkPolicy | ns | Ingress TCP 4180 **only** from namespace `openshift-ingress` | Helm | No |

No ClusterRole/ClusterRoleBinding/Role/RoleBinding, no hooks, no rendered Secrets in the console
chart. oauth2-proxy args (rendered): `--code-challenge-method=S256`, `--cookie-secure=true`,
`--cookie-httponly=true`, `--cookie-samesite=lax`, single exact callback URL, `--allowed-role`
twice, `--pass-authorization-header=false`, `--pass-basic-auth=false` — no weak client settings
on the dashboard side.

### 2c. Created outside Helm by `install.py` (all in the target namespace)

| Object | Kind | Notes | Survives uninstall? |
|---|---|---|---|
| `<namespace>` | Namespace | labeled `openshell.ai/installer=odh-dashboard` (`install.py:1364`) | Yes (deleting it removes 2a/2b/2d namespaced objects) |
| `openshell-installer` | ConfigMap | installer identity state (hosts, DB mode, OIDC issuer/audience/client-id — no secrets) (`install.py:1375`) | Yes |
| `openshell-gateway-db` | Secret | PostgreSQL URI incl. credentials; delivered to kubectl **via stdin**, never argv (`install.py:795`, `install.py:1256`) | Yes |
| `openshell-dashboard-oidc` | Secret | Keycloak client secret (read from file, passed via stdin) + generated `cookie-secret` (`install.py:1308`) | Yes |
| `openshell-oidc-ca` | ConfigMap | private OIDC issuer CA, when `oidc.ca_file` set (`install.py:1330`) | Yes |

### 2d. Created at runtime, not owned by Helm (chart 0.1.7 / installer)

| Object | Kind | Creator | Survives uninstall? |
|---|---|---|---|
| `openshell-server-tls`, `openshell-client-tls`, `openshell-jwt-keys` | Secrets | certgen hook Job | Yes (SR-02) |
| `openshell-additional-ca-<hash>` | ConfigMaps (immutable) | OpenShell driver, only when `additionalCaConfigMapName` is set | Yes (SR-04/§11b) |
| Driver NetworkPolicies: allow-all **egress** for supervisor pods; deny-all egress for workload pods; per-workspace equivalents | NetworkPolicies | OpenShell driver (upstream `isolation.rs:182–197`) | Yes |
| Sandbox pods, per-sandbox Services/Secrets, `Sandbox` CRs, gateway state + workspace PVCs | mixed | OpenShell driver | Yes |
| `sh.helm.release.v1.openshell(.dashboard).*` | Secrets | Helm release records (contain the rendered manifest **including the KEK value**, SR-03) | Only if uninstalled with `--keep-history`; present while installed (`history-max 5`) |

### 2e. Installer secret-handling summary

- Client secret and DB URI: read from files, validated, base64-encoded, delivered to
  `kubectl create -f -` **via stdin** (`install.py:767`, `install.py:795`); never in argv, env,
  logs, or error messages; `run()` never echoes stdin (`install.py:768`).
- Helm values written to a temp dir created after `os.umask(0o077)` (`install.py:1515`,
  `install.py:1518`), values contain no secret material (secret references by name only).
- `verify.py`: tokens/cookie read from files, sent as headers to a loopback `kubectl port-forward`
  (`verify.py:101`); redirect handler refuses to forward tokens to redirect targets
  (`verify.py:32`); nothing written to disk; kubectl diagnostics to a private temp file.
- Keycloak script: umask 077 (`configure-openshell-clients.sh:61`), private kcadm config in a
  `mktemp -d` work dir with trap-cleanup (`configure-openshell-clients.sh:153`), admin password
  via `KC_CLI_PASSWORD` assignment-prefix so it stays out of `ps` (`configure-openshell-clients.sh:232`).
- MaaS script: token file → `OPENAI_API_KEY` env only, never argv (`configure-maas-provider.sh:197`).

## 3. Findings

| ID | Severity | Where | Issue | Failure scenario | Recommendation |
|---|---|---|---|---|---|
| SR-01 | medium | rendered `Role openshell-certgen` (+SA, RoleBinding); chart `templates/certgen.yaml:16` | Hook objects use delete-policy `before-hook-creation` only, so SA/Role/RoleBinding `openshell-certgen` (secrets get/create in the namespace) survive `helm uninstall` | After decommission the stale SA remains bindable: anyone who can create pods in the (still existing) namespace can run a pod with `serviceAccountName: openshell-certgen` and read/create Secrets there | Add to teardown (§4); ask upstream for `hook-succeeded` on the RB objects or a documented `helm uninstall` post-step |
| SR-02 | medium | rendered `Job openshell-certgen` (`--server-secret-name`, `--jwt-secret-name`); `templates/certgen.yaml:80` | Gateway TLS private keys and JWT signing keys land in Secrets (`openshell-server-tls`, `openshell-client-tls`, `openshell-jwt-keys`) that the hook Job creates at runtime and Helm does not own — they survive uninstall and are readable by anyone with Secret-get in the namespace | A namespace reader (or leftover SR-01 SA) obtains the gateway TLS key (impersonates the gateway on the passthrough Route) or the JWT keys (mints supervisor-trusted tokens); on decommission, key material is silently left behind | Teardown list (§4); restrict namespace Secret-read to the platform team; consider rotation on any suspected read |
| SR-03 | medium | rendered `Secret openshell-credential-storage-key-encryption-key`; `templates/credential-storage-key-encryption-key-secret.yaml:7` | The credential-storage KEK is generated client-side at render time and stored both in the Opaque Secret (with `helm.sh/resource-policy: keep`, so it survives uninstall) and inside Helm release-record Secrets (`sh.helm.release.v1.openshell.*`, `history-max 5`) | Anyone who can read Secrets in the namespace (including Helm release records) holds the KEK; together with a copy of the gateway database they can decrypt all stored provider credentials (e.g. MaaS keys) offline | Prefer `server.credentialStorage.existingSecret` provisioned out-of-band (chart-documented option); keep release-record access admin-only; add to teardown (§4) |
| SR-04 | medium | `repo/installer/install.py:73` (gateway `EXTRA_VALUES`); rendered `gateway-addca.yaml` | The installer's values allowlist has no `supervisor.network.additionalCaConfigMapName`, so the evidenced private-CA path (FINDINGS.md §11b) cannot be enabled through the installer; chart 0.1.7 supports it (rendered variant 2 works) | Operators needing MaaS over the ingress CA (FINDINGS.md §12, L-T2: operator self-signed CA) must hand-patch values or fall back to weaker options (e.g. an http listener), increasing TLS-bypass pressure | Allowlist the key (read-only key with a ConfigMap-name value) plus a preflight that the named ConfigMap exists, and document creating it + teardown of `openshell-additional-ca-*` |
| SR-05 | medium | rendered `Role openshell-sandbox`; `templates/role.yaml:24` | The gateway SA holds pods create/delete + secrets create/delete + networkpolicies create + Sandbox CRUD in the namespace — effectively namespace-admin for workloads (by design: it is the sandbox driver) | Gateway compromise (RCE in `openshell-gateway`) lets an attacker run arbitrary images in the namespace, stage/delete Secrets, and shape NetworkPolicies; restricted-v2 caps what pods can do, but the namespace is lost | Accept as design; compensate: dedicated namespace, audit alerts on driver-SA pod creates with unexpected images/images outside the mirror, keep the gateway image and NodePatches patched |
| SR-06 | medium | `repo/installer/install.py:527`, `repo/installer/install.py:1584` | Unpinned rendered images produce a warning only; installation proceeds | On a disconnected cluster a tag-only image (chart defaults `docker.io/oauth2-proxy/oauth2-proxy:v7.15.2` and `nvcr.io/…/ubuntu:24.04` if ever un-overridden) is not rewritten by the IDMS (digest-only) and either fails (ImagePullBackOff) or, on a connected install, pulls a mutable tag that upstream could replace | Make digest-pinning a hard failure (or an explicit `--allow-unpinned-images` escape hatch); today only discipline in `repo/config/` prevents it |
| SR-07 | low | rendered `NetworkPolicy openshell-sandbox-ssh` vs absent gateway NP; `templates/networkpolicy.yaml:7` | The chart's only NP scopes sandbox SSH (2222); the gateway pod itself has no ingress NP, so its gRPC service (TLS, JWT-auth) is reachable from every pod in the cluster | Any in-cluster workload can reach the gateway API and attempt token replay/bruteforce against it; only JWT validation (audience/roles) guards it | Add an ingress NP for the gateway (from `openshift-ingress` and the namespace), mirroring the console chart's NP |
| SR-08 | low | `repo/installer/install.py:336`, `repo/installer/install.py:470` | `values_files`, `client_secret_file`, `ca_file`, `database.uri_file` are joined as `path.parent / p`; pathlib replaces the base when `p` is absolute, so a config file can point anywhere on the installer host; unknown-key errors echo key names (`install.py:103`) | A config file obtained from another party makes the installer read arbitrary local YAML/secret files: contents of allowed keys are merged into chart values and pushed to the cluster; key *names* of arbitrary files leak into terminal output | Reject absolute paths or paths resolving outside the config directory (the repo convention is `secrets/` beside the config; `.gitignore` covers it) |
| SR-09 | low | `repo/keycloak/configure-openshell-clients.sh:214` | `--trustpass "$KC_TRUSTSTORE_PASS"` passes the truststore password as argv for JKS/PKCS12 CA bundles (the script's own cited RHBK docs call password options not-recommended); PEM path avoids it | Another local user snapshots `ps` while the script runs and reads the truststore password (truststore only — low value) | Require the PEM bundle path (already the default) and drop the `--trustpass` branch, or document the exposure |
| SR-10 | low | `repo/providers/configure-maas-provider.sh:182`, `repo/providers/configure-maas-provider.sh:161` | (a) The O13 validation hint puts the bearer token on a shell command line (`-H 'Authorization: Bearer ${OPENAI_API_KEY}'`) → `ps`/history exposure when followed; (b) `sed "s/${PLACEHOLDER}/${MAAS_HOST}/g"` interpolates the host unescaped — a host containing sed metacharacters silently corrupts the rendered profile | Operator pastes the hint with the env var expanded: MaaS key lands in shell history; a mistyped MAAS_URL yields a silently wrong endpoint (caught only if profile lint rejects the host) | Print a hint that reads the token from a 0600 file (`curl -H @file`) or stdin; validate `MAAS_HOST` against a DNS regex before substitution |
| SR-11 | low | `repo/providers/maas-profile.yaml:62` | The MaaS endpoint pins host+443 but sets no `allowed_ips`; per FINDINGS.md §11b the supervisor SSRF guard drops private-IP destinations with a bare `NET:FAIL` | On a private cluster / internal LB (likely for disconnected gov customers) the provider silently fails and the only symptom is `NET:FAIL [LOW]` in supervisor logs | Document/verify `allowed_ips` for private-IP MaaS hosts in the L-T15 runbook and in `repo/providers/README.md` |
| SR-12 | low | `repo/mirror/make-installer-host-bundle.sh:47` | PyYAML wheels are fetched with plain `pip download` (no `--require-hashes`); `SHA256SUMS` is recorded after download (TOFU) | A compromised PyPI mirror/CDN on the curation host ships a backdoored wheel that is then checksum-anchored and mirrored into the air-gapped installer host | Pin the two wheel digests recorded at curation time and pass `--require-hashes` |
| SR-13 | low | `repo/installer/install.py:664` | Post-install "next steps" print `curl … https://raw.githubusercontent.com/…/install.sh | OPENSHELL_VERSION=… sh` | An administrator pastes the pipe-to-shell command on the installer host; executes whatever GitHub serves at that moment (supply-chain, works against disconnected habits) | Prefer the pinned CLI binary via the offline bundle (`repo/mirror/installer-host-bundle.md`, `OPENSHELL_CLI_BIN`); keep the pipe only as connected-host fallback with a checksum |
| SR-14 | low | rendered `ClusterRole openshell-node-reader-openshell`; `templates/clusterrole.yaml:22` | Cluster-wide `nodes` get/list/watch (node names, internal IPs, kernels) and `tokenreviews` create granted to the gateway SA | Gateway compromise discloses node inventory cluster-wide; `tokenreviews` can be used to probe arbitrary bearer tokens (no privilege gain, but an oracle) | Accept (needed for RuntimeClass/scheduling and JWT validation); note in the O15 runbook; no wildcard/escalate verbs exist — verified |
| SR-15 | info | `src/odh-openshell/crates/openshell-driver-kubernetes/src/isolation.rs:182` | Confirmed design fact: the driver renders an allow-all **egress** rule for supervisor pods ("Namespace-wide default-deny policies are additive with this rule", `isolation.rs:197` empty egress rule) | Namespace deny NPs do not restrict the supervisor; egress control rests on OpenShell policy + EgressFirewall/ANP backstop (FINDINGS.md §11) | Keep the EF plan (deny 0.0.0.0/0 with control-plane 6443 allowed, per EF-05/NP-08 in FINDINGS.md §11) |
| SR-16 | info | `repo/docs/fips.md:21`, `repo/docs/fips.md:22` | Confirmed design fact: OpenShell gateway/supervisor binaries statically link aws-lc-rs/rustls and publish no FIPS statement — their crypto is not FIPS-validated even on `fips: true` clusters | Customer FIPS compliance scopes must exclude gateway/supervisor crypto or get a documented risk acceptance | Keep the statement in customer-facing docs; kata (not kata-remote) is the FIPS-claimed runtime class |
| SR-17 | info | `repo/operators/agent-sandbox/01-operatorgroup.yaml:15` | Agent Sandbox OperatorGroup is all-namespaces (`spec: {}`) — required for shared-mode Sandbox CRs in workload namespaces; mitigations already present: `installPlanApproval: Manual` + pinned `startingCSV` (`repo/operators/agent-sandbox/02-subscription.yaml:29`) | A Technology Preview operator watching all namespaces widens the trust boundary for the whole cluster | Keep Manual approval and the channel pin; revisit at OSCP GA of the operator |
| SR-18 | info | `repo/keycloak/realm-import.yaml:95` | Dashboard client uses `post.logout.redirect.uris` with a wildcard path (`https://console.apps.example.com/*`); login redirect and webOrigin are exact | Open-redirect surface limited to the console's own paths; no wildcard in `redirectUris`/`webOrigins` (verified); PKCE S256 required on both login clients (verified in realm and rendered oauth2-proxy args) | Acceptable; keep the wildcard path only for post-logout |
| SR-19 | info | rendered `Route openshell-dashboard`; `repo/config/ingress-ca-configmap.sh` (absent) | Dashboard Route allows plain HTTP with `insecureEdgeTerminationPolicy: Redirect` (standard OCP pattern; cookie is Secure/HttpOnly). Separately: the scope-listed `repo/config/ingress-ca-configmap.sh` **does not exist** — creating the `openshell-ingress-ca` ConfigMap is currently a manual `oc` step documented nowhere in `repo/` | Someone relies on the missing helper; HTTP listeners stay enabled on clusters that have them | Either add the helper script (task follow-up) or document the two `oc create` commands (source `openshift-config-managed/default-ingress-cert`, key `ca.crt`) next to the additional-CA instructions |

Positive checks (no finding): chart renders no wildcard RBAC verbs, no `escalate`/`bind`/
`impersonate`, no hostPath/hostNetwork/hostPID/privileged containers, no privilege-escalation
allowances; installer rejects system namespaces (`install.py:292`), requires
`--adopt-existing` before reusing pre-existing key material it cannot prove ownership of
(`install.py:1206`), enforces exact SemVer chart versions, and `verify.py` never forwards tokens
on redirects. `mirror-charts.sh` verifies every chart copy against a recorded OCI digest
(`repo/mirror/mirror-charts.sh:62`), and `idms.yaml` sets `NeverContactSource` on every mirror.
`repo/keycloak/realm-import.yaml` and the kcadm script contain no secret material, and
`repo/.gitignore` excludes `secrets/`.

## 4. Teardown list (after `helm uninstall openshell -n <ns>` and `helm uninstall openshell-dashboard -n <ns>`)

Helm removes its own objects (all 2a/2b rows without the flags below). Remaining in the namespace:

1. Hook RBAC (SR-01): `serviceaccount/openshell-certgen`, `role.openshell.ai`→`Role openshell-certgen`,
   `rolebinding openshell-certgen` (delete-policy `before-hook-creation`).
2. Hook-created key material (SR-02): secrets `openshell-server-tls`, `openshell-client-tls`,
   `openshell-jwt-keys`.
3. KEK (SR-03): secret `openshell-credential-storage-key-encryption-key` (`helm.sh/resource-policy: keep`)
   — deleting it makes stored provider credentials permanently undecryptable; confirm no data needs
   recovery first.
4. Helm release records with the KEK inside (SR-03): secrets `sh.helm.release.v1.openshell.*`,
   `sh.helm.release.v1.openshell-dashboard.*` (auto-removed by uninstall unless `--keep-history`;
   verify before assuming).
5. Installer objects (§2c): `configmap/openshell-installer`, `secret/openshell-gateway-db`,
   `secret/openshell-dashboard-oidc`, `configmap/openshell-oidc-ca`.
6. Additional-CA material (SR-04, only if option a was used): the operator-created
   `configmap/openshell-ingress-ca` and all driver-created `configmap/openshell-additional-ca-*`.
7. Driver-created runtime objects: sandbox pods, their Services/Secrets, `Sandbox` CRs, driver
   NetworkPolicies (supervisor allow-all egress, workload deny-all egress), gateway state PVC and
   workspace PVCs (PVCs hold workspace data — delete deliberately).
8. Externally: PostgreSQL database/credentials behind `openshell-gateway-db`; Keycloak realm
   objects (clients `openshell-api-<ns>`, `openshell-dashboard-<ns>`, `openshell-cli`, roles,
   groups) per decommission policy.
9. Deleting the namespace itself removes items 1–7 in one step; items 8–9's Keycloak/DB side and
   any cluster-scoped leftovers need separate handling. The chart's ClusterRole/ClusterRoleBinding
   are release-owned and removed by uninstall (verified: no other cluster-scoped objects rendered).

## 5. Open questions

1. Should SR-06 (digest enforcement) become a hard installer failure, or an opt-in flag? Affects
   the concurrent `install.py` editor.
2. SR-04: is the installer the right place to create the `openshell-ingress-ca` ConfigMap (from
   `openshift-config-managed/default-ingress-cert`), or should the (missing) helper script SR-19
   own it? Needs a decision before L-T15.
3. SR-03: for customer installs, should the design mandate an externally provisioned
   `existingSecret` KEK so it never appears in Helm release records?
4. SR-05: do the customers' audit requirements need specific alerts on driver-SA activity
   (pod-create with non-mirror images), and where do those alerts live (O15 runbook)?
5. Unverified items, flagged rather than guessed: FIPS posture of the Agent Sandbox operator 0.9.0
   (`repo/docs/fips.md:20` — no statement found); behavior of `helm uninstall` on the
   backendTLSPolicy configmaps rule (not rendered here); whether `repo/config/ingress-ca-configmap.sh`
   is planned by the concurrent `config/` editor.

## 6. Second pass and final judgement (Claude, 2026-12-08)

An adversarial second reviewer (`O14b-report.md` in the workspace, not part of the repo) re-checked SR-01..SR-19 against
current line numbers and added AR-01..AR-06. Claude spot-checked SR-01, SR-03, SR-06, SR-08, SR-13, AR-02, AR-03 and
AR-05 against the chart and installer source and the offline render (`tests/results/ic-check.txt`).

**Status changes:**
- SR-04 and SR-19 are **resolved**. The installer allows the additional-CA value (`installer/install.py`,
  `MIN_ADDITIONAL_CA_CHART`) and `config/ingress-ca-configmap.sh` exists. The CA source key is `ca-bundle.crt`, not
  `ca.crt` as SR-19 suggested; the key name is to be confirmed live.
- SR-03 is downgraded to **low**. The KEK does end up in Helm release records, but reading those needs Secret read in
  the namespace, which already exposes the database credentials directly.
- SR-06 is downgraded to **low**. Every image the installer renders from our configs is digest-pinned, and on
  disconnected clusters a tag-only pull fails closed.
- SR-01, SR-02 and SR-05 stay **medium**. All other findings are low or info.

**New findings accepted (all low):**
- **AR-01:** the driver can create any ConfigMap in the namespace. Plant-first is the risk: whoever creates
  `openshell-ingress-ca` first chooses the trusted CA.
- **AR-02:** the CA volume is non-optional, so a missing ConfigMap stops the gateway from starting.
- **AR-03:** CA rotation needs a gateway restart.
- **AR-04:** the dashboard Route uses edge termination, so traffic is plaintext from the router to the pod.
- **AR-05:** in chart-directory mode the chart version is not checked against `Chart.yaml`.
- **AR-06** (possible DNS-rebinding window in the SSRF guard) is **unverified** and kept as a question.

**Fixed now:** `config/README.md` "Private ingress CA" section. It now says to create the ConfigMap before installing
with the overlay (AR-01/AR-02), gives the rotation steps with a gateway restart (AR-03), and says `allowed_ips` belongs
on the policy endpoint (SR-11).

**Before block B (shared cluster), Claude's call: no blocking code fix.** The mitigations are procedural:
1. Run `config/ingress-ca-configmap.sh` before installing with the overlay. We own the dedicated namespace
   `openshell-test`, so no one else can plant the ConfigMap there.
2. Check read-only whether the target HTTPS host resolves to a private IP. If it does, add `allowed_ips` to the policy
   endpoint.
3. Confirm that preflight prints no unpinned-image warning.
4. Tear down by deleting the namespace at the end of the block. That removes the certgen hook objects, the key Secrets,
   the KEK, the release records and the CA ConfigMaps. Then confirm that ClusterRole/Binding
   `openshell-node-reader-openshell-test` is gone.

**Hardening backlog (later):**
- Add a preflight that the CA ConfigMap exists (AR-02).
- Check `Chart.yaml` against the config's chart version (AR-05).
- Path containment in `load_config` (SR-08).
- A gateway ingress NetworkPolicy (SR-07), plus a check whether metrics on port 9090 need authentication.
- Use `--require-hashes` for the wheels (SR-12).
- Rework the CLI hints (SR-10, SR-13).
- Drop `--trustpass` (SR-09).
- Provision the KEK out of band with `existingSecret` (SR-03).
- Evaluate reencrypt for the dashboard Route (AR-04).
- Verify AR-06 in the supervisor source.
