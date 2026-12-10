# O12: network policy for the OpenShell namespace (`openshell-test`)

Offline design + manifests for live test L-T13. Written 2026-12-08, no cluster access.
Everything here is namespace-local: **never attach Routes, HTTPRoutes or policies to the shared
Gateways `maas-default-gateway`, `mcp-gateway` or `data-science-gateway`** (FINDINGS.md:406).

## Files

| File | Layer | Purpose |
|---|---|---|
| `egressfirewall.yaml` | EgressFirewall (OVN) | namespace-wide egress backstop: kube API 6443, MaaS 443, Keycloak 443, console route 443 (optional), deny the rest |
| `networkpolicy-gateway-ingress.yaml` | NetworkPolicy | ingress to the gateway pod: router, sandbox/supervisor, dashboard, monitoring |
| `openshell-policy-example.yaml` | OpenShell policy | per-sandbox L7 allowlist: MaaS host on 443 only |
| *(no dashboard NP)* | — | the console chart already ships one; see "Why no dashboard NetworkPolicy" below |

The OCP 4.22 EgressFirewall reference excerpt pulled from the local docs mirror is saved at
`../docs-egressfirewall-422.txt` (workspace root); line numbers below refer to it.

## Layering: who controls what

Three independent layers, each covering what the others cannot:

1. **OpenShell policy = per-sandbox L7 allowlist**, enforced by the supervisor's egress broker:
   every outbound connection is checked against `network_policies` and denied unless a rule
   allows it (`upstream/openshell/docs/how-it-works/policies/network-rules.mdx:15-17`).
   Only this layer understands paths, request shapes and per-binary rules
   (`.../policies/schema.mdx:108-121`). It never sees the EgressFirewall and cannot stop
   non-OpenShell pods.
2. **NetworkPolicy = ingress + in-namespace flows**, pod/node identity based. This is the only
   layer that can gate who reaches the gateway pod (SR-07: the gateway pod had no ingress NP at
   all, `repo/docs/security-review.md:148`) and who reaches the dashboard.
3. **EgressFirewall = hard backstop for the whole namespace**, OVN ACL evaluated for every pod
   in the namespace regardless of who created it (`docs-egressfirewall-422.txt:1-5`). It matches
   CIDR/DNS names/ports only (`docs-egressfirewall-422.txt:180-186`), is limited to one CR named
   `default` and 8000 rules per project (`docs-egressfirewall-422.txt:64,166-167`), and its rules
   are evaluated first-match-wins in listed order (`docs-egressfirewall-422.txt:82`).

### Why namespace NetworkPolicies cannot restrict the supervisor

The OpenShell driver gives every supervisor pod an allow-all **egress** NetworkPolicy and every
workload pod a deny-all egress policy: upstream v0.1.7
`crates/openshell-driver-kubernetes/src/isolation.rs:182-199` (allow-all rule with the comment
"Namespace-wide default-deny policies are additive with this rule", isolation.rs:182, empty
catch-all egress rule at isolation.rs:197) and isolation.rs:174-178 (workload egress: explicit
empty list = no new connections, including DNS and the API). NetworkPolicy rules are additive
per direction: a pod is restricted only if some policy selects it, and allowed if **any**
selecting policy allows the flow. The driver's supervisor policy therefore always wins over a
namespace default-deny — confirmed as a design fact in SR-15
(`repo/docs/security-review.md:156`) and by another internal test team (FINDINGS.md:256-260).

Consequences:

- Sandbox egress discipline must come from the OpenShell policy (layer 1) plus, for anything
  that leaves the cluster, the EgressFirewall (layer 3).
- A namespace default-deny **ingress** NP is still meaningful for the gateway and dashboard —
  the driver creates no ingress NP for them; this directory ships the targeted rules instead.
- A default-deny **egress** NP for the whole namespace is pointless for the supervisor and
  actively harmful for the gateway/dashboard (they would need a full egress rule set for DNS,
  Keycloak, sandbox boundary flows). We deliberately ship none.

### What the EgressFirewall does and does not see

- It applies to traffic leaving the pod network. Pod-to-pod overlay traffic in the namespace
  (gateway ↔ supervisor boundary port, gateway → sandbox SSH 2222) is outside its scope — that
  is what the chart's `openshell-sandbox-ssh` NP covers (`repo/tests/results/ic-check.txt:17-45`).
  The internal test team ran the same EF shape live with working sandbox flows
  (FINDINGS.md:242-244,261-262); L-T13 step 7 re-verifies it on 0.1.7.
- Two documented holes: EF rules never apply to traffic going through a Route, and never to
  host-network pods (`docs-egressfirewall-422.txt:25-28`). So the ingress path is protected by
  NetworkPolicy, not by the EF.

## Manifest decisions

### `egressfirewall.yaml`

Rule order (first match wins, `docs-egressfirewall-422.txt:82`):

1. **Allow TCP 6443 → control-plane nodes (`nodeSelector` peer).** A final deny `0.0.0.0/0`
   also blocks the kube API because `kubernetes.default.svc` is NATed to the control-plane node
   IPs (`docs-egressfirewall-422.txt:29-33`, KCS 7078619; found live when an internal test deployment's certgen
   hook timed out, FINDINGS.md:263-264). 4.22 supports the `nodeSelector` peer natively
   (`docs-egressfirewall-422.txt:273-290`), so no `cidrSelector` fallback is needed; on a cluster
   without the control-plane label, allow the control-plane node CIDR(s) on 6443 instead (find
   the IPs: `oc get ep kubernetes -n default`, `docs-egressfirewall-422.txt:60`).
2. **Cluster DNS: intentionally not a rule.** DNS pods are host-networked
   (`docs-egressfirewall-422.txt:28`), the docs state EF dnsName rules do not affect local DNS
   resolution through CoreDNS (`docs-egressfirewall-422.txt:66`), and an internal test team's live
   EF had no DNS rule (`policy/templates/egressfirewall.yaml.tmpl` in
   an internal test deployment). A ready-to-paste rule sits in a comment
   in `egressfirewall.yaml` in case L-T13 step 8 proves otherwise.
3. **Allow TCP 443 → `dnsName: maas.apps.example.com`.** The supervisor pod (which opens all
   sandbox upstream connections, isolation.rs:136-139) needs this to reach MaaS; the workload
   pod itself cannot egress at all (isolation.rs:174-178). 443 only: the plain-HTTP variant was
   dropped because keys would cross the ELB and pod network unencrypted (FINDINGS.md:312-314).
   The host resolves to public AWS ELB IPs on the live cluster, so `dnsName` works and no
   `allowed_ips` is needed (FINDINGS.md:411-412).
4. **Allow TCP 443 → `dnsName: keycloak.apps.example.com`.** The *gateway* pod fetches and
   refreshes the OIDC JWKS from the issuer (`repo/tests/results/ic-check.txt:158-160`,
   `jwks_ttl_secs = 3600`). NetworkPolicy cannot grant the gateway that egress (see layering),
   so the EF is the layer that must allow it.
5. **Allow TCP 443 → the console/dashboard route host (`dnsName:
   console-openshift-console.apps.example.com`)** — batch 2A addition, applied live 2026-12-10 at the
   cluster coordinator's request so the intent is written down (EF-CONSOLE, inserted after the EF-99
   comment, before the deny). Proven live: the sandbox curl to the console route returned `200` under
   the EF (SUMMARY-A.md:25, `A3-probes-sandbox.txt:2-4`). Caveat: an EF allow for one router host
   allows every `*.apps` route — isolation is per IP, not per hostname; see the comment block in
   `egressfirewall.yaml` (FINDINGS.md:608-610).
6. **Deny `0.0.0.0/0`**, last. Documented side effects to remember: it blocks the API server
   unless rule 1 is present (`docs-egressfirewall-422.txt:29-33`), and in OVN shared-gateway
   mode a dropped reply destination drops ingress replies (`docs-egressfirewall-422.txt:65`).
   `dnsName` entries are polled with a 30-minute TTL floor and are only recommended for names
   with infrequent IP changes (`docs-egressfirewall-422.txt:85-89`) — true for both ELB hosts.

### `networkpolicy-gateway-ingress.yaml`

Selects the gateway pod with the render's real labels `app.kubernetes.io/name: openshell`,
`app.kubernetes.io/instance: openshell` (`repo/tests/results/ic-check.txt:464-469`); ports 8080
gRPC / 8081 health / 9090 metrics (`ic-check.txt:574-582`, binds at `ic-check.txt:135,140,142`).
Ingress rules:

- **router namespace `openshift-ingress` → 8080**: the chart's Route is passthrough with
  `targetPort: grpc` (`ic-check.txt:691-698`), so requests arrive from router pods; the console
  chart uses the same namespace selector for its own NP (`ic-check.txt:851-854`).
- **pods `openshell.ai/managed-by: openshell` → 8080** (NP-08): sandbox supervisors call the
  gateway on the gRPC port; the label and port were verified live by another internal test team
  (an internal test deployment's NetworkPolicy template,
  FINDINGS.md:261-262). Needed as soon as any other ingress rule exists, because NetworkPolicy
  is additive per direction: one selecting rule and everything unlisted is dropped.
- **dashboard pods (`app.kubernetes.io/name: console`, `app.kubernetes.io/instance:
  openshell-dashboard`, `ic-check.txt:913-918`) → 8080**: the dashboard dials
  `grpcs://openshell...:8080` (`ic-check.txt:952-953`).
- **`openshift-monitoring` Prometheus pods → 9090**: 9090 serves unauthenticated metrics
  (`ic-check.txt:142`; flagged in `repo/docs/security-review.md:259`), so the source is pinned
  to the scraper only. Delete the rule where nothing scrapes the namespace.
- **No rule for 8081 (health)**: kubelet probes come from the node's host network, which
  NetworkPolicy does not gate (`docs-egressfirewall-422.txt:28`). Keep 8081 closed to pods.

### Why no dashboard NetworkPolicy (deliverable 3: none needed)

The console chart already renders `NetworkPolicy openshell-dashboard` selecting the dashboard
pods, allowing ingress only from namespace `openshift-ingress` on TCP 4180
(`repo/tests/results/ic-check.txt:833-857`). Gap analysis:

- Ingress to the dashboard is exactly that Route path; nothing else in the design calls the
  dashboard (it is a one-way proxy: dashboard → gateway, covered on the gateway side by GI-03).
- The policy is Ingress-only, so the dashboard's egress (to the gateway) stays open — which is
  what we want; an egress default-deny would also break it and is out of scope (see layering).
- Adding a second, wider NP would only *loosen* the chart's stance (additive rules), so
  `networkpolicy-dashboard.yaml` would be a regression, not a hardening.

The only residual gap: the chart NP cannot distinguish which router (it allows the whole
`openshift-ingress` namespace) — same posture as our gateway rule; acceptable for L-T13.

### `openshell-policy-example.yaml`

Allows only `maas.apps.example.com:443` (REST, read-write) for the listed binaries. Schema per
upstream docs HEAD: `network_policies` map of rule → endpoints × binaries
(`.../policies/schema.mdx:108-121`), endpoint fields (`schema.mdx:129-135`), rest endpoints need
`access` or `rules` but not both (`schema.mdx:219-221`), binaries matched by executable path
(`network-rules.mdx:56-58`). Apply at sandbox create:

```
openshell sandbox create --name <name> --policy ./openshell-policy-example.yaml
# or once per shell: export OPENSHELL_SANDBOX_POLICY="$PWD/openshell-policy-example.yaml"
```

(`.../policies/manage-policies.mdx:31-49`; without a policy the sandbox falls back to the image
policy or the restrictive default, `manage-policies.mdx:52-53`.) The gateway only carries
`policy_validation_failure_mode = "fail_closed"` (`repo/tests/results/ic-check.txt:144`); at
chart 0.1.7 the rules used here (host/port/protocol/access + `allowed_ips`) are core schema, but
the exact file is still to be proven on the 0.1.7 images in L-T13 step 5.

`allowed_ips` (commented in the file): needed only when the MaaS host resolves to a private
address — otherwise the SSRF guard drops the connection and the supervisor log shows a bare
`NET:FAIL [LOW]` (FINDINGS.md:322-324). Semantics: every resolved address must fall inside the
list, endpoints sharing host+port must agree, DNS rotation must be considered
(`network-rules.mdx:425-428`); loopback/link-local/metadata are always blocked and the
control-plane ports 2379/2380/6443/10250/10255 are blocked on exact-host endpoints
(`schema.mdx:146-155`) — so the sandbox cannot reach the kube API through this layer by design.

## Finding the real values before applying

- **MaaS / Keycloak hostnames**: MaaS is a Gateway API listener behind the ingress ELB, Keycloak
  a Route (FINDINGS.md:289-290) — read them read-only with
  `oc get gateway -A` and `oc get route -n keycloak-oidc-test`.
  Substitute the real names for `maas.apps.example.com` / `keycloak.apps.example.com` in
  `egressfirewall.yaml` (rules EF-03/EF-04) and `openshell-policy-example.yaml`.
- **Control-plane node label**: `node-role.kubernetes.io/control-plane` (the label the internal test team
  template uses, `policy/templates/egressfirewall.yaml.tmpl:24`); confirm with
  `oc get nodes -L node-role.kubernetes.io/control-plane`.
- **API server IPs** (only for the `cidrSelector` fallback): `oc get ep kubernetes -n default`
  (`docs-egressfirewall-422.txt:60`).

## Apply order

1. Create namespace `openshell-test`, create the CA ConfigMap for option a
   (`repo/config/ingress-ca-configmap.sh`, see `repo/config/README.md`).
2. Apply `egressfirewall.yaml`. **Before the chart install.** With EF-05 (6443) included it is
   safe at any time — but if an EF is added *later without* rule 1, the first `helm upgrade`
   afterwards hangs in the pre-install certgen hook Job (hooks `pre-install,pre-upgrade`,
   `repo/tests/results/ic-check.txt:716`; Job talks to the API server, FINDINGS.md:263-264).
3. Apply `networkpolicy-gateway-ingress.yaml` (any time before first use; it only restricts).
4. Install the chart (pinned 0.1.7 render, `repo/tests/results/ic-check.txt`), verify the
   certgen Job completes.
5. Create sandboxes with `openshell-policy-example.yaml` (or the real policy derived from it).
6. Teardown note (O15): delete the namespace; remember the hook-created Role
   `openshell-certgen` and the driver's immutable `openshell-additional-ca-*` ConfigMaps
   (FINDINGS.md:321,325-326).

## Live test plan L-T13

Read-only first, per demo-cluster rules (FINDINGS.md:232-238). Expected results, all from inside
`openshell-test` unless stated:

| # | From | Command | Expected |
|---|---|---|---|
| 1 | sandbox (via `openshell exec`) | `curl -sS https://maas.apps.example.com/... -H "Authorization: Bearer $MAAS_KEY"` | HTTP response (allow at both layers) |
| 2 | sandbox | `curl -m 5 https://example.com` | denied by OpenShell policy (`network-rules.mdx:15-17`) — `NET:FAIL`-style denial |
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

Expected failures are as much a pass as the allows; record raw outputs under
`repo/tests/results/live-blockB/`.

## Results (2026-12-10, OpenShift 4.22, chart 0.1.7)

Run as batch 2A — status PASS, 15:43–16:05 UTC, EF `default` + gateway-ingress NP applied 15:51:58Z
and left in place, gateway/dashboard pods never restarted
(`repo/tests/results/live-blockB2/SUMMARY-A.md`) — plus the helm upgrade from batch 2C
(`repo/tests/results/live-blockB2/SUMMARY-C.md`). Raw outputs are the `A*.txt` / `C-*.txt` files
next to those summaries.

| # | Step | Result | Evidence (live-blockB2/) |
|---|---|---|---|
| 1 | sandbox → MaaS HTTPS | PASS (indirect) — the plan's bearer-key curl was not run; MaaS egress proven at TCP from the supervisor (EF-03) and the policy allowlist enforced live (steps 2/5) | `A3-probes-supervisor.txt:2-3` (SUMMARY-A.md:27) |
| 2 | sandbox → example.com | PASS — policy deny, as expected | `NET:REFUSE … [reason:policy_dns_ineligible]` + `NET:OPEN … DENIED /usr/bin/curl(0)` (SUMMARY-A.md:26, `A3-probes-sandbox.txt:7-16`) |
| 3 | supervisor → MaaS TCP 443 | PASS | rc=0 (SUMMARY-A.md:27, `A3-probes-supervisor.txt:2-3`) |
| 4 | supervisor → example.com / 1.1.1.1 | PASS — EF-99 deny, as expected | both exit 124 (SUMMARY-A.md:28, `A3-probes-supervisor.txt:6-11`) |
| 5 | policy accepted verbatim at 0.1.7 | PASS | supervisor `Acknowledged initial policy revision as loaded` (SUMMARY-A.md:21, `A1-sandbox-lt13.txt:56-62`) |
| 6 | gateway → Keycloak 443 | PASS — succeeds, and zero OIDC/JWKS/error log lines after the apply while gRPC stayed live | SUMMARY-A.md:30-31, `A3-probe6-gateway.txt` |
| 7 | sandbox create / exec / SSH | PASS (create + exec); SKIP for `sandbox connect` — interactive-only in 0.1.7-rhaiv.0 | SUMMARY-A.md:32-33, `A3-probes-sandbox.txt:19-26` |
| 8 | supervisor `getent hosts` MaaS | PASS — resolves to its public ELB IPs; no DNS rule needed | SUMMARY-A.md:34, `A3-probes-supervisor.txt:15-18` |
| 9 | other-namespace pod → gateway 8080 | PASS — timeout (gateway ingress NP); control flow to `kubernetes.default.svc:443` connects; probe namespace deleted | SUMMARY-A.md:35-37, `A3-probe9-np.txt` |
| 10 | gateway Route from this host | PASS — TLSv1.3 handshake completes, HTTP/2 404 from the gateway itself (it serves its own cert; the CLI trusts it via its stored ca.crt); both Routes present. Browser/dashboard BFF check deferred to the cluster owner | SUMMARY-A.md:38-39,68-73, `A3-probes-routes-monitoring.txt` |
| 11 | helm upgrade with EF applied | PASS — certgen hook Job `Completed` under the deny-all EF (EF-05 proven), both releases → rev 2 deployed, pod UIDs unchanged | SUMMARY-C.md:29-31, `C-3-hook-rollout.txt:53-58`; FINDINGS.md:672 |
| 12 | Prometheus target | SKIP — nothing scrapes the namespace (`oc get servicemonitor,podmonitor -n openshell-test` → no resources found); GI-04 remains untested | SUMMARY-A.md:41, `A3-probes-routes-monitoring.txt:27` |

Exec-path caveat (SUMMARY-C.md:37,99-105): raw `oc exec` into the sandbox workload container has
**no DNS/egress** — DNS via the pod's stub resolver (127.0.0.53) fails from that exec context
(curl exit 6, even for in-cluster names, `C-4-lt13-curl.txt`, `C-4-lt13-curl-retries.txt:4-11,18-26`).
Egress works only through `openshell sandbox exec` (the supervisor path): the same curl returns `200`
through it (`C-4-lt13-curl-retries.txt:13-16`). All egress probes above used that canonical path —
write and test egress policy against `openshell sandbox exec`, not `oc exec`.

### Batch-2 confirmation of the section-15 open checks

`FINDINGS.md:444-447` listed three checks "to verify live in batch 2"; all three are confirmed:

1. **Driver pods do not carry the gateway NP's selector labels** (`app.kubernetes.io/name=openshell`
   + `instance=openshell`), so they cannot fall under `openshell-gateway-ingress`. The driver labels
   its pods only `openshell.ai/boundary-role` / `openshell.ai/boundary-pair` (upstream v0.1.7
   `crates/openshell-driver-kubernetes/src/isolation.rs:211-220`, `role_labels()` /
   `pair_role_labels()`); the driver's `app.kubernetes.io/name` uses are selectors to *find* the
   gateway, not labels it sets (config.rs:2340, driver.rs:13895). Live: the driver NP `os-control-…`
   selects `openshell.ai/boundary-pair=…` (A6-end-state.txt:37). No `--show-labels` capture of the
   driver pods was taken, so this rests on the driver source plus function: every supervisor→gateway
   relay, exec and Route flow worked with the NP applied (`A3-probe6-gateway.txt:11`,
   `A3-probes-sandbox.txt:19-21`, `C-4-lt13-curl-retries.txt:13-16`).
2. **The router reaches the gateway through the `kubernetes.io/metadata.name=openshift-ingress`
   selector** (the cloud router is not host-network). With the NP applied, the gateway Route served a
   completed TLSv1.3 handshake and an HTTP/2 404 from the gateway itself
   (`A3-probes-routes-monitoring.txt:8-15,29-32`), and post-upgrade the sandbox console curl through
   the same router path returned `200` (`C-4-lt13-curl-retries.txt:13-16`).
3. **EF applied with EF-05 in place**: the EF landed 2026-12-10, after the 2026-12-08 chart install,
   and the batch-2C `helm upgrade` then ran the pre-install/pre-upgrade certgen hook Job to
   `Completed` under the deny-all EF (`C-3-hook-rollout.txt:53-54`; SUMMARY-C.md:29) — the
   nodeSelector 6443 allow reaches the API server under the EF, so an EF is safe to add after install
   as long as rule 1 (EF-01/EF-05) is present.

## Dedicated-cluster option (note only)

On a cluster we fully control, a cluster-scoped `AdminNetworkPolicy`/`BANP` could add an egress
backstop that even the supervisor cannot opt out of (the driver's own NP is only additive; an ANP
priority sits above namespaced NPs — tiering described in `docs-egressfirewall-422.txt:245`, and
FINDINGS.md:260/SR-15 `repo/docs/security-review.md:156` name it as the remaining gap). Not
applicable to the shared lab cluster; nothing here depends on it.

## Additional notes from the other teams (2026-12-08)

- MaaS host resolves to **public** ELB IPs → `dnsName` rules suffice; keep the `allowed_ips`
  note only for private clusters (FINDINGS.md:411-412).
- `additionalCaConfigMapName` takes one ConfigMap with a single `ca.crt` (FINDINGS.md:413-414).
  Our design gives sandboxes no kube API access, so the ingress CA alone is right; if a sandbox
  ever needed both the kube API and the ingress, the bundle would have to combine
  `kube-root-ca.crt` and the ingress CA in one `ca.crt` (untested).
- Never pin chart 0.1.10 / 0.1.10-rhaiv.*: egress broker panic on RHCOS 9 kernels, fixed in
  0.1.11 (FINDINGS.md:248-252). Our pins (0.1.7 interim, 0.1.3 RHOAI 3.6) are unaffected.

## Open questions

1. **Answered 2026-12-10 (L-T13 step 5):** 0.1.7 accepts the policy verbatim — no schema drift —
   once the file is **one YAML document (no leading `---`) with `version: 1` and canonical
   `/usr/bin/...` binary paths** (FINDINGS.md:531; live acceptance: supervisor `Acknowledged initial
   policy revision as loaded`, A1-sandbox-lt13.txt:56-62, SUMMARY-A.md:21; the applied lt13 policy,
   run-blockB/policy-lt13.yaml:7-11). No EF change was needed. Note: the shipped
   `openshell-policy-example.yaml` predates this finding (leading `---` comment block, no
   `version: 1`) — reformat it to that shape before first use.
2. Is the `openshift-monitoring` Prometheus pod label exactly `app.kubernetes.io/name:
   prometheus` on 4.22 (standard, but unverified offline)? Check once live before relying on
   GI-04. **Still open — not tested in batch 2:** nothing scrapes `openshell-test`
   (`oc get servicemonitor,podmonitor -n openshell-test` → no resources found,
   A3-probes-routes-monitoring.txt:27), so the label was never checked live.
3. **Answered 2026-12-10 (L-T13 step 7):** the EF does **not** touch pod-to-pod overlay traffic on
   this OVN version. With the EF + gateway-ingress NP applied: sandbox create + exec worked
   (A3-probes-sandbox.txt:19-21), the supervisor→gateway gRPC relay served `ExecSandbox (relay)`
   (A3-probe6-gateway.txt:11), and the gateway/dashboard restart counters were unchanged after the
   apply (A2-egressfirewall-np.txt:44-47 vs A6-end-state.txt:5-8). No EF allow for the namespace pod
   CIDR was needed; the deny stays.
4. Should the gateway's JWKS fetch be pinned harder (egress to Keycloak only via the EF rule's
   dnsName is already host-scoped; an L7 pin would live in the gateway, which has no policy
   engine) — accepted residual risk, same as SR-07's JWT-only guard.
