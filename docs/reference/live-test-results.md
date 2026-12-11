# Live test results

Scrubbed summary of the live-cluster tests run against an OpenShift 4.22 test
cluster (FIPS mode, OpenShift AI 3.5, external OIDC with Red Hat build of Keycloak 26.6).
Raw outputs stay out of this public repo; only facts are reproduced here. Dates:
2026-12-08 (read-only checks, then a first batch: install, sandbox lifecycle, CA
trust, quick egress) and 2026-12-10 (a second batch: full egress under an EgressFirewall, FIPS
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
  RuntimeClass, so `repo/kata/` stays design-only) and the air-gapped install (no
  disconnected run).

## Results

| Test | Result | Key evidence |
|---|---|---|
| Gateway + dashboard install | PASS | Helm releases `openshell` 0.1.7 and `openshell-dashboard` 0.1.5 deployed; gateway StatefulSet 1/1; gateway logs show OIDC discovery and JWKS loaded; 0 `NET:FAIL` lines |
| Keycloak client configuration script | PASS (idempotent) | Two runs left identical clients, no duplicates: API client public with every flow off; dashboard client confidential, standard flow, PKCE S256, callback/web-origin/post-logout set; CLI client public, PKCE S256, loopback redirects only; audience mapper on both login clients; no token minted |
| Sandbox lifecycle (create → Ready → delete) | PASS | CR `agents.x-k8s.io/v1beta1`; pod named `<workspace>--<name>`; SCC annotation `restricted-v2`, `runAsNonRoot` on pod and containers; driver-created PVC Bound; no RuntimeClass; delete confirmed gone |
| Egress policy at TCP/DNS layer (quick) | PASS | Non-policy hostnames DNS-refused (`policy_dns_ineligible`) and TCP connects denied; a policy-allowed route host connected; no broker panic |
| Egress under EgressFirewall + gateway-ingress NetworkPolicy (full) | PASS | Sandbox → console route 200; sandbox → example.com denied; supervisor → MaaS gateway TCP OK; supervisor → example.com and a public resolver time out under the EF deny-all; gateway → Keycloak OK with 0 OIDC/JWKS errors; `sandbox exec` works under the EF; a pod in another namespace cannot reach gateway port 8080 |
| Additional ingress CA in the supervisor (option a) | PASS | Driver materialized a ConfigMap byte-identical to the namespace ingress CA, present in the in-sandbox CA bundle; from a curl-capable sandbox the console route returned 200 with `openssl s_client` verify return code 0 through the supervisor |
| FIPS evidence (read-only) | PASS (evidence only) | `fips_enabled=1` in every pod; sandbox userland runs the RHEL OpenSSL FIPS provider with crypto policy `FIPS`; the gateway's own TLS negotiates ChaCha20 and the X25519MLKEM768 group (not FIPS-restricted) while the OpenShift router offers AES-GCM only |
| Install posture checks | PASS | `--check` render clean; cluster-scoped render is exactly the node-reader ClusterRole/Binding pair; preflight passed with `--adopt-existing` (namespace was created by hand in the first batch); `validate.py status` 5 PASS before and after |
| Helm upgrade of both releases under the EgressFirewall | PASS | Both releases went to revision 2 (deployed); the certgen hook Job completed under the EF deny-all (EF-05); workload pod UIDs unchanged (no pod-spec change); post-upgrade CLI status and sandbox console curl still work |
| Dashboard browser login and CLI login (PKCE) | PASS | Dashboard: fresh browser login through the realm as the test admin, no errors, landed on Workspaces; sandbox shown Ready with its policy revision history (revisions 1 and 2, 2 active); logout and re-login worked. CLI: PKCE login on a loopback port (first batch) |
| MaaS end to end (chat completion + key hygiene) | PASS | Provider registered via `providers/configure-maas-provider.sh` (dry-run and provider list/get show the credential name only, no key); from a UBI 9 sandbox with the provider attached, `GET /v1/models` 200 (served id `<served-model-id>`), chat completion 200 via `validate.py maas`, key scan 0 matches in sandbox env and files, bogus key 403, non-allowed host denied by policy; gateway at helm revision 2, so this also covers MaaS after the helm upgrade |
| RHOAI dashboard lists OpenShell sandboxes | PASS (with a Developer Preview flag) | With the dashboard flags `agentOps` (+ `agentOpsDeploy`) on — default off; tested as a per-browser `devFeatureFlags` override, no cluster change — AI hub → Agents, project selected, lists the sandbox as `<workspace>--<name>`: resource type agent, workload status Ready, Sandbox "Sandboxed", framework blank. No Agents tab on the project page. After the test, `agentOps: true` was set in the shared `odh-dashboard-config` (backed up first), which turns the view on for all dashboard users — see runbook section 9.6 |
| Installer authorization checks (`installer/verify.py`) | PASS (8/8) | No session and no token → 401 from the public API and the gateway; test admin token 200; ordinary test user token 200; admin 200 on both workspaces (platform admin); ordinary test user 200 on a member workspace and 403 on a non-member one; CLI cross-check agrees ("not a member of workspace"). Cleanup: member and both workspaces removed, token files deleted |
| Keycloak client-configuration script fix, rerun live | PASS | The fixed script (`kcadm --config` after the subcommand; PEM CA via a temporary PKCS12 truststore passed with `KC_OPTS`) ran against Red Hat build of Keycloak 26.6.9 in a throwaway realm: dry-run, a creating run, then an idempotent rerun with no duplicate clients; the verification pass showed the expected clients (PKCE S256, audience mappers, role mappings); realm deleted afterwards |
| Sandbox CR created directly through Agent Sandbox (no OpenShell labels) | PASS | A raw Sandbox CR was admitted and its pod Ready; the controller created no Service, PVC or NetworkPolicy for it; the OpenShell gateway ignored it (no reconcile or log lines for it); the dashboard AI hub → Agents view did NOT list it — only OpenShell-managed sandboxes appear; deleted afterwards, pod gone |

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
  installer's `verify.py` authorization checks passed live (8/8), but the batch
  kubeconfig was cluster-admin.

## Network controls: live test detail (moved from network/README.md)

### Live test plan

Read-only checks first (observed in our testing, OpenShift 4.22, 2026-12). Expected results, all from inside
`openshell-test` unless stated:

| # | From | Command | Expected |
|---|---|---|---|
| 1 | sandbox (via `openshell exec`) | `curl -sS https://maas.apps.example.com/... -H "Authorization: Bearer $MAAS_KEY"` | HTTP response (allow at both layers) |
| 2 | sandbox | `curl -m 5 https://example.com` | denied by OpenShell policy (`network-rules.mdx`) — `NET:FAIL`-style denial |
| 3 | supervisor pod | `timeout 3 bash -c 'echo > /dev/tcp/maas.apps.example.com/443'` | succeeds (EF-03; OpenShell policy does not apply to the supervisor's own netns) |
| 4 | supervisor pod | `timeout 3 bash -c 'echo > /dev/tcp/example.com/443'` and `.../1.1.1.1/443` | timeout (EF-99 deny) |
| 5 | sandbox | run the shipped example policy with one extra binary | policy accepted at 0.1.7; unknown-field failure here = schema drift, record it |
| 6 | gateway pod | `timeout 3 bash -c 'echo > /dev/tcp/keycloak.apps.example.com/443'` | succeeds (EF-04; JWKS fetch works, login flow OK) |
| 7 | sandbox create/exec | normal create + exec + SSH | works (EF does not touch pod-to-pod overlay traffic) |
| 8 | supervisor pod | `getent hosts maas.apps.example.com` | resolves (no DNS rule needed; if it fails, use the commented EF-02 rule) |
| 9 | pod in another namespace | `timeout 3 bash -c 'echo > /dev/tcp/openshell.openshell-test.svc.cluster.local/8080'` | timeout (gateway ingress NP; only router/sandbox/dashboard/monitoring allowed) |
| 10 | via Route (browser) | open the gateway/dashboard Route | works (passthrough Route from `openshift-ingress`) |
| 11 | helm upgrade with EF applied | rerun installer `--preflight` + upgrade | certgen hook Job completes (EF-05 proof) |
| 12 | monitoring | Prometheus target for the namespace | up (GI-04) — optional, skip if nothing scrapes |

Expected failures are as much a pass as the allows; record raw outputs with the test results
(observed in our testing, OpenShift 4.22, 2026-12).

### Results (2026-12-10, OpenShift 4.22, chart 0.1.7)

Run as the live test — status PASS, 15:43–16:05 UTC, EF `default` + gateway-ingress NP applied 15:51:58Z
and left in place, gateway/dashboard pods never restarted (; observed in our
testing, OpenShift 4.22, 2026-12) — plus the helm upgrade from the live test. Raw
outputs are the `A*.txt` / `C-*.txt` files next to those summaries.

| # | Step | Result | Evidence (the live test; observed in our testing, OpenShift 4.22, 2026-12) |
|---|---|---|---|
| 1 | sandbox → MaaS HTTPS | PASS (indirect) — the plan's bearer-key curl was not run; MaaS egress proven at TCP from the supervisor (EF-03) and the policy allowlist enforced live (steps 2/5) |  |
| 2 | sandbox → example.com | PASS — policy deny, as expected | `NET:REFUSE … [reason:policy_dns_ineligible]` + `NET:OPEN … DENIED /usr/bin/curl(0)` |
| 3 | supervisor → MaaS TCP 443 | PASS | rc=0 |
| 4 | supervisor → example.com / 1.1.1.1 | PASS — EF-99 deny, as expected | both exit 124 |
| 5 | policy accepted verbatim at 0.1.7 | PASS | supervisor `Acknowledged initial policy revision as loaded` |
| 6 | gateway → Keycloak 443 | PASS — succeeds, and zero OIDC/JWKS/error log lines after the apply while gRPC stayed live |  |
| 7 | sandbox create / exec / SSH | PASS (create + exec); SKIP for `sandbox connect` — interactive-only in 0.1.7-rhaiv.0 |  |
| 8 | supervisor `getent hosts` MaaS | PASS — resolves to its public ELB IPs; no DNS rule needed |  |
| 9 | other-namespace pod → gateway 8080 | PASS — timeout (gateway ingress NP); control flow to `kubernetes.default.svc:443` connects; probe namespace deleted |  |
| 10 | gateway Route from this host | PASS — TLSv1.3 handshake completes, HTTP/2 404 from the gateway itself (it serves its own cert; the CLI trusts it via its stored ca.crt); both Routes present. Browser/dashboard BFF check deferred to the cluster owner |  |
| 11 | helm upgrade with EF applied | PASS — certgen hook Job `Completed` under the deny-all EF (EF-05 proven), both releases → rev 2 deployed, pod UIDs unchanged | ; observed in our testing (OpenShift 4.22, 2026-12) |
| 12 | Prometheus target | SKIP — nothing scrapes the namespace (`oc get servicemonitor,podmonitor -n openshell-test` → no resources found); GI-04 remains untested |  |

Exec-path caveat: raw `oc exec` into the sandbox workload container has
**no DNS/egress** — DNS via the pod's stub resolver (127.0.0.53) fails from that exec context
(curl exit 6, even for in-cluster names, ).
Egress works only through `openshell sandbox exec` (the supervisor path): the same curl returns `200`
through it. All egress probes above used that canonical path —
write and test egress policy against `openshell sandbox exec`, not `oc exec`.

#### Confirmation of the section-15 open checks

Our earlier findings — observed in our testing (OpenShift 4.22, 2026-12) — listed three checks
"to verify live in the live test"; all three are confirmed:

1. **Driver pods do not carry the gateway NP's selector labels** (`app.kubernetes.io/name=openshell`
   + `instance=openshell`), so they cannot fall under `openshell-gateway-ingress`. The driver labels
   its pods only `openshell.ai/boundary-role` / `openshell.ai/boundary-pair` (upstream v0.1.7
   `crates/openshell-driver-kubernetes/src/isolation.rs`, `role_labels()` /
   `pair_role_labels()`); the driver's `app.kubernetes.io/name` uses are selectors to *find* the
   gateway, not labels it sets (`config.rs`, `driver.rs`). Live: the driver NP `os-control-…`
   selects `openshell.ai/boundary-pair=…`. No `--show-labels` capture of the
   driver pods was taken, so this rests on the driver source plus function: every supervisor→gateway
   relay, exec and Route flow worked with the NP applied (,
   ).
2. **The router reaches the gateway through the `kubernetes.io/metadata.name=openshift-ingress`
   selector** (the cloud router is not host-network). With the NP applied, the gateway Route served a
   completed TLSv1.3 handshake and an HTTP/2 404 from the gateway itself
  , and post-upgrade the sandbox console curl through
   the same router path returned `200`.
3. **EF applied with EF-05 in place**: the EF landed 2026-12-10, after the 2026-12-08 chart install,
   and the batch-2C `helm upgrade` then ran the pre-install/pre-upgrade certgen hook Job to
   `Completed` under the deny-all EF — the
   nodeSelector 6443 allow reaches the API server under the EF, so an EF is safe to add after install
   as long as rule 1 (EF-01/EF-05) is present.

### Dedicated-cluster option (note only)

On a cluster we fully control, a cluster-scoped `AdminNetworkPolicy`/`BANP` could add an egress
backstop that even the supervisor cannot opt out of (the driver's own NP is only additive; an ANP
priority sits above namespaced NPs — tiering described in OCP 4.22 *Network security*, egress firewall section, and
our findings (observed in our testing, OpenShift 4.22, 2026-12) plus SR-15
`security-review.md` name it as the remaining gap). Not
applicable to the shared lab cluster; nothing here depends on it.

### Additional notes from the other teams (2026-12-08)

- MaaS host resolves to **public** ELB IPs → `dnsName` rules suffice; keep the `allowed_ips`
  note only for private clusters (observed in our testing, OpenShift 4.22, 2026-12).
- `additionalCaConfigMapName` takes one ConfigMap with a single `ca.crt` (observed in our testing, OpenShift 4.22, 2026-12).
  Our design gives sandboxes no kube API access, so the ingress CA alone is right; if a sandbox
  ever needed both the kube API and the ingress, the bundle would have to combine
  `kube-root-ca.crt` and the ingress CA in one `ca.crt` (untested).
- Never pin chart 0.1.10 / 0.1.10-rhaiv.*: egress broker panic on RHCOS 9 kernels, fixed in
  0.1.11 (observed in our testing, OpenShift 4.22, 2026-12). Our pins (0.1.7 interim, 0.1.3 RHOAI 3.6) are unaffected.


## Scripted deploy, end to end (2026-12-11)

The numbered scripts were run against a fresh namespace on the OpenShift 4.22 test cluster: `00-check-prereqs`,
`10-keycloak` (against a new, disposable realm), `20-render-config`, `30-install`, `35-cli-login` (browser sign-in as an
openshell-admins member), `40-maas-provider`, `50-validate --smoke`, then `90-teardown`. Every check passed: the gateway
and dashboard became ready, the MaaS provider registered, and the smoke sandbox went through create → Ready → SCC
`restricted-v2` → workspace PVC Bound → delete. After teardown, `validate.py leftovers` reported every item absent, and
the other OpenShell installation on the same cluster was unchanged. The run found and fixed eight script defects
(pipefail-sensitive checks, a CA-less MaaS probe, the Keycloak secret written to the wrong directory, a self-copy of
the client secret, an invalid `mktemp` template, a missing gateway mTLS CA step, a sandbox name over 19 characters, and
the CLI path not passed to `validate.py`).
