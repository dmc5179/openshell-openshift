# Network policy for the OpenShell namespace

Design notes and manifests for the OpenShell namespace network policy, written
2026-12-08 before the live test; results below.
Everything here is namespace-local: **never attach Routes, HTTPRoutes or policies to the shared
Gateways `maas-default-gateway`, `mcp-gateway` or `data-science-gateway`** (observed in our testing,
OpenShift 4.22, 2026-12).

## Files

| File | Layer | Purpose |
|---|---|---|
| `egressfirewall.yaml` | EgressFirewall (OVN) | namespace-wide egress backstop: kube API 6443, MaaS 443, Keycloak 443, console route 443 (optional), deny the rest |
| `networkpolicy-gateway-ingress.yaml` | NetworkPolicy | ingress to the gateway pod: router, sandbox/supervisor, dashboard, monitoring |
| `openshell-policy-example.yaml` | OpenShell policy | per-sandbox L7 allowlist: MaaS host on 443 only |
| `openshell-policy-full-example.yaml` | OpenShell policy (draft) | full example: filesystem, Landlock, process and network; see [../docs/bring-your-own-agent.md](../docs/bring-your-own-agent.md) |
| *(no dashboard NP)* | — | the console chart already ships one; see "Why no dashboard NetworkPolicy" below |

EgressFirewall statements below are cited to OpenShift Container Platform 4.22
*Network security*, "Configuring an egress firewall for a project" (published Red Hat
documentation); short cites read "OCP 4.22 *Network security*, egress firewall section".

## Layering: who controls what

Three independent layers, each covering what the others cannot:

1. **OpenShell policy = per-sandbox L7 allowlist**, enforced by the supervisor's egress broker:
   every outbound connection is checked against `network_policies` and denied unless a rule
   allows it (https://github.com/opendatahub-io/openshell/blob/main/docs/how-it-works/policies/network-rules.mdx).
   Only this layer understands paths, request shapes and per-binary rules
   (https://github.com/opendatahub-io/openshell/blob/main/docs/how-it-works/policies/schema.mdx).
   It never sees the EgressFirewall and cannot stop
   non-OpenShell pods.
2. **NetworkPolicy = ingress + in-namespace flows**, pod/node identity based. This is the only
   layer that can gate who reaches the gateway pod (SR-07: the gateway pod had no ingress NP at
   all, `docs/reference/security-review.md`) and who reaches the dashboard.
3. **EgressFirewall = hard backstop for the whole namespace**, OVN ACL evaluated for every pod
   in the namespace regardless of who created it (OCP 4.22 *Network security*, egress firewall section). It matches
   CIDR/DNS names/ports only (OCP 4.22 *Network security*, egress firewall section), is limited to one CR named
   `default` and 8000 rules per project (OCP 4.22 *Network security*, egress firewall section), and its rules
   are evaluated first-match-wins in listed order (OCP 4.22 *Network security*, egress firewall section).

### Why namespace NetworkPolicies cannot restrict the supervisor

The OpenShell driver gives every supervisor pod an allow-all **egress** NetworkPolicy and every
workload pod a deny-all egress policy: upstream v0.1.7
https://github.com/opendatahub-io/openshell/blob/main/crates/openshell-driver-kubernetes/src/isolation.rs
(allow-all rule with the comment "Namespace-wide default-deny policies are additive with this
rule"; empty catch-all egress rule; workload egress: explicit empty list = no new connections,
including DNS and the API). NetworkPolicy rules are additive
per direction: a pod is restricted only if some policy selects it, and allowed if **any**
selecting policy allows the flow. The driver's supervisor policy therefore always wins over a
namespace default-deny — confirmed as a design fact in SR-15
(`docs/reference/security-review.md`) and observed live (OpenShift 4.22, 2026-12).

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
  is what the chart's `openshell-sandbox-ssh` NP covers (the rendered 0.1.7 chart).
  The same EF shape ran live with working sandbox flows (observed in our
  testing, OpenShift 4.22, 2026-12); step 7 of the live test below re-verifies it on 0.1.7.
- Two documented holes: EF rules never apply to traffic going through a Route, and never to
  host-network pods (OCP 4.22 *Network security*, egress firewall section). So the ingress path is protected by
  NetworkPolicy, not by the EF.

## Manifest decisions

### `egressfirewall.yaml`

Rule order (first match wins, OCP 4.22 *Network security*, egress firewall section):

1. **Allow TCP 6443 → control-plane nodes (`nodeSelector` peer).** A final deny `0.0.0.0/0`
   also blocks the kube API because `kubernetes.default.svc` is NATed to the control-plane node
   IPs (OCP 4.22 *Network security*, egress firewall section, KCS 7078619; found live when a certgen
   hook Job timed out — observed in our testing, OpenShift 4.22, 2026-12). 4.22 supports the
   `nodeSelector` peer natively (OCP 4.22 *Network security*, egress firewall section), so no `cidrSelector` fallback is
   needed; on a cluster without the control-plane label, allow the control-plane node CIDR(s) on
   6443 instead (find the IPs: `oc get ep kubernetes -n default`, OCP 4.22 *Network security*, egress firewall section).
2. **Cluster DNS: intentionally not a rule.** DNS pods are host-networked
   (OCP 4.22 *Network security*, egress firewall section), the docs state EF dnsName rules do not affect local DNS
   resolution through CoreDNS (OCP 4.22 *Network security*, egress firewall section), and live EFs of this
   shape have shipped no DNS rule. A ready-to-paste rule sits in a comment
   in `egressfirewall.yaml` in case a cluster proves otherwise.
3. **Allow TCP 443 → `dnsName: maas.apps.example.com`.** The supervisor pod (which opens all
   sandbox upstream connections, `isolation.rs`) needs this to reach MaaS; the workload
   pod itself cannot egress at all (`isolation.rs`). 443 only: the plain-HTTP variant was
   dropped because keys would cross the ELB and pod network unencrypted (observed in our testing,
   OpenShift 4.22, 2026-12). The host resolves to public AWS ELB IPs on the live cluster, so
   `dnsName` works and no `allowed_ips` is needed (observed in our testing, OpenShift 4.22,
   2026-12).
4. **Allow TCP 443 → `dnsName: keycloak.apps.example.com`.** The *gateway* pod fetches and
   refreshes the OIDC JWKS from the issuer (the rendered 0.1.7 chart,
   `jwks_ttl_secs = 3600`). NetworkPolicy cannot grant the gateway that egress (see layering),
   so the EF is the layer that must allow it.
5. **Allow TCP 443 → the console/dashboard route host (`dnsName:
   console-openshift-console.apps.example.com`)** — addition applied live 2026-12-10 at the
   cluster coordinator's request so the intent is written down (EF-CONSOLE, inserted after the EF-99
   comment, before the deny). Proven live: the sandbox curl to the console route returned `200` under
   the EF (observed in our testing). Caveat: an EF allow for one router host
   allows every `*.apps` route — isolation is per IP, not per hostname; see the comment block in
   `egressfirewall.yaml` (observed in our testing, OpenShift 4.22, 2026-12).
6. **Deny `0.0.0.0/0`**, last. Documented side effects to remember: it blocks the API server
   unless rule 1 is present (OCP 4.22 *Network security*, egress firewall section), and in OVN shared-gateway
   mode a dropped reply destination drops ingress replies (OCP 4.22 *Network security*, egress firewall section).
   `dnsName` entries are polled with a 30-minute TTL floor and are only recommended for names
   with infrequent IP changes (OCP 4.22 *Network security*, egress firewall section) — true for both ELB hosts.

### `networkpolicy-gateway-ingress.yaml`

Selects the gateway pod with the render's real labels `app.kubernetes.io/name: openshell`,
`app.kubernetes.io/instance: openshell` (the rendered 0.1.7 chart); ports 8080
gRPC / 8081 health / 9090 metrics (the rendered 0.1.7 chart).
Ingress rules:

- **router namespace `openshift-ingress` → 8080**: the chart's Route is passthrough with
  `targetPort: grpc` (the rendered 0.1.7 chart), so requests arrive from router pods; the console
  chart uses the same namespace selector for its own NP (the rendered 0.1.7 chart).
- **pods `openshell.ai/managed-by: openshell` → 8080** (NP-08): sandbox supervisors call the
  gateway on the gRPC port; the label and port were verified live (observed in our testing, OpenShift
  4.22, 2026-12). Needed as soon as any other ingress rule exists, because NetworkPolicy
  is additive per direction: one selecting rule and everything unlisted is dropped.
- **dashboard pods (`app.kubernetes.io/name: console`, `app.kubernetes.io/instance:
  openshell-dashboard`, the rendered 0.1.7 chart) → 8080**: the dashboard dials
  `grpcs://openshell...:8080` (the rendered 0.1.7 chart).
- **`openshift-monitoring` Prometheus pods → 9090**: 9090 serves unauthenticated metrics
  (the rendered 0.1.7 chart; flagged in `docs/reference/security-review.md`), so the source is pinned
  to the scraper only. Delete the rule where nothing scrapes the namespace.
- **No rule for 8081 (health)**: kubelet probes come from the node's host network, which
  NetworkPolicy does not gate (OCP 4.22 *Network security*, egress firewall section). Keep 8081 closed to pods.

### Why no dashboard NetworkPolicy (deliverable 3: none needed)

The console chart already renders `NetworkPolicy openshell-dashboard` selecting the dashboard
pods, allowing ingress only from namespace `openshift-ingress` on TCP 4180
(the rendered 0.1.7 chart). Gap analysis:

- Ingress to the dashboard is exactly that Route path; nothing else in the design calls the
  dashboard (it is a one-way proxy: dashboard → gateway, covered on the gateway side by GI-03).
- The policy is Ingress-only, so the dashboard's egress (to the gateway) stays open — which is
  what we want; an egress default-deny would also break it and is out of scope (see layering).
- Adding a second, wider NP would only *loosen* the chart's stance (additive rules), so
  `networkpolicy-dashboard.yaml` would be a regression, not a hardening.

The only residual gap: the chart NP cannot distinguish which router (it allows the whole
`openshift-ingress` namespace) — same posture as our gateway rule; acceptable.

### `openshell-policy-example.yaml`

Allows only `maas.apps.example.com:443` (REST, read-write) for the listed binaries. Schema per
upstream docs HEAD: `network_policies` map of rule → endpoints × binaries, endpoint fields,
rest endpoints need `access` or `rules` but not both, binaries matched by executable path
(`schema.mdx`, `network-rules.mdx`). Apply at sandbox create:

```
openshell sandbox create --name <name> --policy ./openshell-policy-example.yaml
# or once per shell: export OPENSHELL_SANDBOX_POLICY="$PWD/openshell-policy-example.yaml"
```

(https://github.com/opendatahub-io/openshell/blob/main/docs/how-it-works/policies/manage-policies.mdx;
without a policy the sandbox falls back to the image policy or the restrictive default.) The gateway only carries
`policy_validation_failure_mode = "fail_closed"` (the rendered 0.1.7 chart); at
chart 0.1.7 the rules used here (host/port/protocol/access + `allowed_ips`) are core schema, and
the file's shape (one YAML document, `version: 1`, canonical `/usr/bin/...` paths) is the one
that loaded live on the 0.1.7 images.

`allowed_ips` (commented in the file): needed only when the MaaS host resolves to a private
address — otherwise the SSRF guard drops the connection and the supervisor log shows a bare
`NET:FAIL [LOW]` (observed in our testing,
OpenShift 4.22, 2026-12). Semantics: every resolved address must fall inside the
list, endpoints sharing host+port must agree, DNS rotation must be considered
(`network-rules.mdx`); loopback/link-local/metadata are always blocked and the
control-plane ports 2379/2380/6443/10250/10255 are blocked on exact-host endpoints
(`schema.mdx`) — so the sandbox cannot reach the kube API through this layer by design.

## Finding the real values before applying

- **MaaS / Keycloak hostnames**: MaaS is a Gateway API listener behind the ingress ELB, Keycloak
  a Route (observed in our testing, OpenShift 4.22, 2026-12) — read them read-only with
  `oc get gateway -A` and `oc get route -n keycloak-oidc-test`.
  Substitute the real names for `maas.apps.example.com` / `keycloak.apps.example.com` in
  `egressfirewall.yaml` (rules EF-03/EF-04) and `openshell-policy-example.yaml`.
- **Control-plane node label**: `node-role.kubernetes.io/control-plane`; confirm with
  `oc get nodes -L node-role.kubernetes.io/control-plane`.
- **API server IPs** (only for the `cidrSelector` fallback): `oc get ep kubernetes -n default`
  (OCP 4.22 *Network security*, egress firewall section).

## Apply order

1. Create the namespace, create the CA ConfigMap for option a
   (`repo/config/ingress-ca-configmap.sh`, see `repo/config/README.md`).
2. Apply `egressfirewall.yaml`. **Before the chart install.** With EF-05 (6443) included it is
   safe at any time — but if an EF is added *later without* rule 1, the first `helm upgrade`
   afterwards hangs in the pre-install certgen hook Job (hooks `pre-install,pre-upgrade`,
   the rendered 0.1.7 chart; Job talks to the API server — observed in our testing,
   OpenShift 4.22, 2026-12).
3. Apply `networkpolicy-gateway-ingress.yaml` (any time before first use; it only restricts).
4. Install the chart (pinned 0.1.7 render, the rendered 0.1.7 chart), verify the
   certgen Job completes.
5. Create sandboxes with `openshell-policy-example.yaml` (or the real policy derived from it).
6. Teardown: delete the namespace; remember the hook-created Role
   `openshell-certgen` and the driver's immutable `openshell-additional-ca-*` ConfigMaps
   (observed in our testing, OpenShift 4.22, 2026-12).

## Verified live

On OpenShift 4.22 with chart 0.1.7, the EgressFirewall and the gateway-ingress NetworkPolicy were applied to a running
install and left in place. Sandbox egress followed the OpenShell policy, the namespace backstop blocked everything
else, sandbox create and exec kept working, and the gateway and dashboard never restarted. The step-by-step test
plan and results are in [docs/reference/live-test-results.md](../docs/reference/live-test-results.md).

## Open questions

1. **Answered (live test, 2026-12):** 0.1.7 accepts the policy verbatim — no schema drift —
   once the file is **one YAML document (no leading `---`) with `version: 1` and canonical
   `/usr/bin/...` binary paths** (observed in our testing, OpenShift 4.22, 2026-12; live
   supervisor logged `Acknowledged initial policy revision as loaded`). No EF change was needed. The shipped
   `openshell-policy-example.yaml` is in that shape.
2. Is the `openshift-monitoring` Prometheus pod label exactly `app.kubernetes.io/name:
   prometheus` on 4.22 (standard, but unverified offline)? Check once live before relying on
   GI-04. **Still open:** in our test nothing scraped the namespace
   (`oc get servicemonitor,podmonitor -n <namespace>` → no resources found),
   so the label was never checked live.
3. **Answered (live test, 2026-12):** the EF does **not** touch pod-to-pod overlay traffic on
   this OVN version. With the EF + gateway-ingress NP applied, sandbox create + exec worked,
   the supervisor→gateway gRPC relay served `ExecSandbox (relay)`,
   and the gateway/dashboard restart counters were unchanged after the
   apply. No EF allow for the namespace pod
   CIDR was needed; the deny stays.
4. Should the gateway's JWKS fetch be pinned harder (egress to Keycloak only via the EF rule's
   dnsName is already host-scoped; an L7 pin would live in the gateway, which has no policy
   engine) — accepted residual risk, same as SR-07's JWT-only guard.
