# Live test results

Scrubbed summary of the live-cluster test blocks run against a shared OpenShift 4.22 test
cluster (FIPS mode, OpenShift AI 3.5, external OIDC with Red Hat build of Keycloak 26.6).
Raw outputs stay out of this public repo; only facts are reproduced here. Dates:
2026-12-08 (read-only block A, L-T1..L-T9, then batch 1: install, sandbox lifecycle, CA
trust, quick egress) and 2026-12-10 (batch 2: full egress under an EgressFirewall, FIPS
evidence, Keycloak client configuration, helm upgrade, MaaS provider end to end, installer
authorization checks, a directly created Agent Sandbox CR). All writes stayed inside one
dedicated test namespace.

## Setup under test

- Gateway chart 0.1.7 (Helm release `openshell`), dashboard chart 0.1.5 (release
  `openshell-dashboard`), CLI 0.1.7-rhaiv.0, Red Hat build of Agent Sandbox 0.9.0 with the
  `sandboxes.agents.x-k8s.io` CRD serving v1beta1 only. Auth via a test admin user with the
  `openshell-admin` role.
- ODH images pinned by digest in the run config (same digests as `config/interim-odh.json`):

  | Component | Image (digest) |
  |---|---|
  | Gateway | `quay.io/opendatahub/odh-openshell-gateway@sha256:8f7f886d53ad7d7a8338c4892662f160314f274d26fd7fddfe998a931535403f` |
  | Supervisor | `quay.io/opendatahub/odh-openshell-supervisor@sha256:ad503ffb861a658243405957c2d629d06dae505f3370e43ac35176125d8a1326` |
  | Sandbox runtime | `quay.io/opendatahub/odh-openshell-sandbox@sha256:8e63d230ea4950d9b0be9e173b400c9b11f9a898bea16bc1085c52a041601e7c` |
  | Dashboard | `quay.io/opendatahub/odh-openshell-dashboard@sha256:cfb3b592c5909c7c1a5d5622f98a20bf8c503554d53b3441abb189140254450b` |
  | Auth proxy | `registry.access.redhat.com/hi/oauth2-proxy@sha256:fa4516e1c5bf6be0a7fc5291adc536e867951deee3449422a8bcfdef173c8edf` |

- HTTPS probe sandboxes ran
  `registry.access.redhat.com/ubi9/ubi@sha256:0101e9eef89921460f0a0d35d32eac85f4197b184b7bf110ef49692d48ca5b90`
  (UBI 9.9); the default ODH sandbox image ships no TLS client.
- Not tested: Kata (the cluster has no sandboxed-containers operator and no `kata`
  RuntimeClass, so `repo/kata/` stays design-only) and the air-gapped install (L-T24; no
  disconnected run).

## Results

| ID | Test | Result | Key evidence |
|---|---|---|---|
| L-T10 | Gateway + dashboard install | PASS | Helm releases `openshell` 0.1.7 and `openshell-dashboard` 0.1.5 deployed; gateway StatefulSet 1/1; gateway logs show OIDC discovery and JWKS loaded; 0 `NET:FAIL` lines |
| L-T11 | Keycloak client configuration script | PASS (idempotent) | Two runs left identical clients, no duplicates: API client public with every flow off; dashboard client confidential, standard flow, PKCE S256, callback/web-origin/post-logout set; CLI client public, PKCE S256, loopback redirects only; audience mapper on both login clients; no token minted |
| L-T12 | Sandbox lifecycle (create → Ready → delete) | PASS | CR `agents.x-k8s.io/v1beta1`; pod named `<workspace>--<name>`; SCC annotation `restricted-v2`, `runAsNonRoot` on pod and containers; driver-created PVC Bound; no RuntimeClass; delete confirmed gone |
| L-T13 (quick) | Egress policy at TCP/DNS layer | PASS | Non-policy hostnames DNS-refused (`policy_dns_ineligible`) and TCP connects denied; a policy-allowed route host connected; no broker panic |
| L-T13 (full) | Egress under EgressFirewall + gateway-ingress NetworkPolicy | PASS | Sandbox → console route 200; sandbox → example.com denied; supervisor → MaaS gateway TCP OK; supervisor → example.com and a public resolver time out under the EF deny-all; gateway → Keycloak OK with 0 OIDC/JWKS errors; `sandbox exec` works under the EF; a pod in another namespace cannot reach gateway port 8080 |
| L-T15 | Additional ingress CA in the supervisor (option a) | PASS | Driver materialized a ConfigMap byte-identical to the namespace ingress CA, present in the in-sandbox CA bundle; from a curl-capable sandbox the console route returned 200 with `openssl s_client` verify return code 0 through the supervisor |
| L-T17 | FIPS evidence (read-only) | PASS (evidence only) | `fips_enabled=1` in every pod; sandbox userland runs the RHEL OpenSSL FIPS provider with crypto policy `FIPS`; the gateway's own TLS negotiates ChaCha20 and the X25519MLKEM768 group (not FIPS-restricted) while the OpenShift router offers AES-GCM only |
| L-T18 | Install posture checks | PASS | `--check` render clean; cluster-scoped render is exactly the node-reader ClusterRole/Binding pair; preflight passed with `--adopt-existing` (namespace was created by hand in batch 1); `validate.py status` 5 PASS before and after |
| — | Helm upgrade of both releases under the EgressFirewall | PASS | Both releases went to revision 2 (deployed); the certgen hook Job completed under the EF deny-all (EF-05); workload pod UIDs unchanged (no pod-spec change); post-upgrade CLI status and sandbox console curl still work |
| L-T14 | Dashboard browser login and CLI login (PKCE) | PASS | Dashboard: fresh browser login through the realm as the test admin, no errors, landed on Workspaces; sandbox shown Ready with its policy revision history (revisions 1 and 2, 2 active); logout and re-login worked. CLI: PKCE login on a loopback port (batch 1) |
| L-T16 | MaaS end to end (chat completion + key hygiene) | PASS | Provider registered via `providers/configure-maas-provider.sh` (dry-run and provider list/get show the credential name only, no key); from a UBI 9 sandbox with the provider attached, `GET /v1/models` 200 (served id `<served-model-id>`), chat completion 200 via `validate.py maas`, key scan 0 matches in sandbox env and files, bogus key 403, non-allowed host denied by policy; gateway at helm revision 2, so this also covers MaaS after the helm upgrade (L-T18 MaaS part) |
| L-T19 | RHOAI dashboard lists OpenShell sandboxes | PASS (with a Developer Preview flag) | With the dashboard flags `agentOps` (+ `agentOpsDeploy`) on — default off; tested as a per-browser `devFeatureFlags` override, no cluster change — AI hub → Agents, project selected, lists the sandbox as `<workspace>--<name>`: resource type agent, workload status Ready, Sandbox "Sandboxed", framework blank. No Agents tab on the project page. After the test, `agentOps: true` was set in the shared `odh-dashboard-config` (backed up first), which turns the view on for all dashboard users — see runbook section 9.6 |
| D1 | Installer authorization checks (`installer/verify.py`) | PASS (8/8) | No session and no token → 401 from the public API and the gateway; test admin token 200; ordinary test user token 200; admin 200 on both workspaces (platform admin); ordinary test user 200 on a member workspace and 403 on a non-member one; CLI cross-check agrees ("not a member of workspace"). Cleanup: member and both workspaces removed, token files deleted |
| D2 | Keycloak client-configuration script fix, rerun live | PASS | The fixed script (`kcadm --config` after the subcommand; PEM CA via a temporary PKCS12 truststore passed with `KC_OPTS`) ran against Red Hat build of Keycloak 26.6.9 in a throwaway realm: dry-run, a creating run, then an idempotent rerun with no duplicate clients; the verification pass showed the expected clients (PKCE S256, audience mappers, role mappings); realm deleted afterwards |
| D3 | Sandbox CR created directly through Agent Sandbox (no OpenShell labels) | PASS | A raw Sandbox CR was admitted and its pod Ready; the controller created no Service, PVC or NetworkPolicy for it; the OpenShell gateway ignored it (no reconcile or log lines for it); the dashboard AI hub → Agents view did NOT list it — only OpenShell-managed sandboxes appear; deleted afterwards, pod gone |

## Lessons

Details live in the runbook; only the one-line versions are repeated here.

- Sandbox images need a TLS client (curl/openssl) for HTTPS tests; the ODH sandbox image has
  none, so those probes exit 127 and read as false negatives — recreate the probe sandbox
  from UBI 9 by digest via `sandbox create --from` (`docs/runbook-connected.md` §8).
- Attach the egress policy at `sandbox create --policy`; `policy set` cannot replace the
  default filesystem policy on a live sandbox. Policy files need `version: 1`, exactly one
  YAML document, and canonical binary paths (`/usr/bin/...`) (`docs/runbook-connected.md` §7).
- The supervisor re-terminates TLS: in-sandbox clients must use the `SSL_CERT_FILE` bundle;
  tools that pin their own CA store (Python certifi, Java truststores) fail
  (`docs/runbook-connected.md` §9.4).
- CLI sessions expire after a few hours (`invalid_grant: Token is not active`); re-run
  `openshell gateway login` before continuing a long test run (`docs/runbook-connected.md` §8).
- After a cluster restart or park/resume, sandboxes do not come back on their own: the
  Sandbox CR and workspace PVC survive but the workload and supervisor pods must be
  recreated (`docs/runbook-connected.md` §9.5).
- Egress denials log `NET:REFUSE`/`DENIED`, not `NET:FAIL` — validators must count them
  separately. EgressFirewall `dnsName` rules match resolved IPs, so host-level isolation
  comes from the OpenShell policy, not the EF (`docs/runbook-connected.md` §4, §7).
- Red Hat build of Keycloak 26.6 `kcadm` quirks: `--config` must come after the subcommand,
  and a PEM CA certificate needs a temporary PKCS12 truststore passed via `KC_OPTS`
  (`keycloak/configure-openshell-clients.sh`; `docs/runbook-connected.md` §3).
- The runtime injects a revisioned credential placeholder
  (`openshell:resolve:env:v<N>_...`) into the sandbox's `OPENAI_API_KEY`; the unversioned
  form is rejected with HTTP 500 `credential_unavailable`, so clients send the value of
  `$OPENAI_API_KEY` verbatim and never hard-code the placeholder
  (`providers/README.md` Q2; `docs/runbook-connected.md` §7).
- MaaS gateway pods can fail closed after a cluster resume: a pod whose Envoy did not load
  the Kuadrant wasm plugin returns empty-body 503 on about half the requests — check each
  MaaS gateway pod before MaaS tests (`docs/runbook-connected.md` §7).
- CLI sign-in: a browser already signed in to the IdP silently reuses that session — use a
  clean private window or add `prompt=login` to the auth URL; `openshell gateway login`
  waits only 120 s for the callback (`docs/runbook-connected.md` §3, §8).

## Known gaps / not claimed

- The gateway's own TLS (passthrough Route) is not restricted to FIPS algorithms: on the
  FIPS-mode cluster it still negotiates TLS 1.3 ChaCha20 and the X25519MLKEM768
  post-quantum group. Claim, evidence and customer guidance: `docs/fips.md` (§3, §4).
- MaaS checks covered `GET /v1/models` and one minimal `POST /v1/chat/completions`
  against a single served model; the `/v1/completions` path the profile also allows was
  not exercised, and no streaming call was made.
- Park/resume loses sandbox pods (CR and PVC survive; recreate the sandboxes) —
  `docs/runbook-connected.md` §9.5. Whether OpenShell or Agent Sandbox can reconcile this
  automatically is open.
- The CA-trust negative control was not run on the cluster: "upstream public roots plus the
  additional CA only" rests on code evidence (the supervisor's TLS re-origination root
  store) plus the client-side contrast (the same host fails verification with the image's
  public-root bundle). A strict control needs a reinstall without
  `additionalCaConfigMapName`.
- Least-privilege OpenShift RBAC for the operator kubeconfig remains untested: the
  installer's `verify.py` authorization checks passed live (D1 row, 8/8), but the batch
  kubeconfig was cluster-admin.
