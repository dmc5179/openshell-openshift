# MaaS (RHOAI Models-as-a-Service) as the OpenShell model provider

Interim stack: OpenShell gateway chart 0.1.7 + ODH images `v0.1.7-rhaiv.0`
(repo/config/interim-odh.json). Target: RHOAI 3.6 GA, chart 0.1.3
(repo/config/rhoai-3.6.json). Nothing here calls a MaaS endpoint or the
cluster; the only runnable artifact is `configure-maas-provider.sh`, which
talks to the OpenShell gateway through the `openshell` CLI and to nothing else.

Files:

| File | Purpose |
|---|---|
| `maas-profile.yaml` | Provider profile for MaaS (placeholder host `maas.apps.example.com`) |
| `configure-maas-provider.sh` | Render + lint + import the profile, create/rotate the provider; `--dry-run` saved as `dry-run.txt` |
| `dry-run.txt` | Output of `configure-maas-provider.sh --dry-run` with the token redacted |

Primary sources (not published; see `docs/reference/sources.md`) unless marked
upstream):

- `https://github.com/opendatahub-io/agent-ops/blob/main/guides/inference-routing-rhoai.md` — the RHOAI model-from-sandbox
  guide, written against exactly chart/CLI 0.1.7 + ODH runtime
  `v0.1.7-rhaiv.0`. Its example profile is
  `https://github.com/opendatahub-io/agent-ops/blob/main/examples/rhoai/openai-compatible.yaml`.
- `https://github.com/opendatahub-io/agent-ops/blob/main/demos/mlflow-openshell-tracing/README.md` — MaaS named as an
  inference provider; but it drives OpenShell CLI 0.0.116
  (README.md), whose `--type openai --config OPENAI_BASE_URL=...` pattern
  (README.md) predates the 0.1.x endpointless rules and is **not**
  repeated here.
- Upstream docs (newer than the pinned charts): upstream
  `docs/how-it-works/inference.mdx`, `docs/how-it-works/providers/overview.mdx`,
  `docs/how-it-works/providers/profiles.mdx`.
- ODH fork `https://github.com/opendatahub-io/openshell` — checkout is `v0.1.11-rhaiv.1`; the oldest tag
  available locally is `v0.1.8-rhaiv.0` (the pinned `v0.1.7-rhaiv.0` tag is not
  in the clone). Checked at `v0.1.8-rhaiv.0`: same 19-file `providers/`
  example set, no `rhoai-openai` anywhere, and the same
  `--credential KEY` reads-value-from-env behavior — so the statements below
  hold at the pinned level, with the tag caveat recorded.
- RHOAI 3.5 MaaS docs: Red Hat OpenShift AI 3.5 *Govern LLM access with
  Models-as-a-Service* (Red Hat OpenShift AI Self-Managed 3.5).

---

## Q1 — Which provider type: generic `openai` with a custom base URL, or `rhoai-openai`?

**Answer: neither is a product type. Use a custom profile that names the MaaS
endpoint** — `maas-openai` here, modeled on the agent-ops example that names
its profile `rhoai-openai` (`https://github.com/opendatahub-io/agent-ops/blob/main/examples/rhoai/openai-compatible`).

- There is no built-in `rhoai-openai` provider type. `grep -rn 'rhoai-openai'
  --include=*.yaml --include=*.md --include=*.rs .` over the ODH fork returns
  nothing, and upstream `providers/` (19 example profiles, `openai.yaml`,
  `nvidia.yaml`, ...) contains no RHOAI entry either. `rhoai-openai` is simply
  the `id` the agent-ops guide gave its custom profile; the guide deletes it
  again as a custom object (`https://github.com/opendatahub-io/agent-ops/blob/main/guides/inference-routing-rhoai`).
  Nothing ships in the RHOAI/ODH images beyond these example profiles — a
  gateway's catalog contains exactly what an operator imported (upstream
  `providers/README.md`, "no gateway loads them on its own").
- What the `rhoai-openai` example "adds" over the shipped `openai.yaml` is the
  three things a MaaS endpoint needs: the RHOAI route as the endpoint host,
  the `OPENAI_API_KEY` bearer credential, and an L7 path allow-list
  (`/v1/models`, `/v1/chat/completions`) — see
  `https://github.com/opendatahub-io/agent-ops/blob/main/guides/inference-routing-rhoai` for the import and
  `openshell provider create --type rhoai-openai --credential OPENAI_API_KEY`.
- Why not reuse the shipped `openai` profile and point `OPENAI_BASE_URL` at
  MaaS: the docs forbid it in prose — a provider that points
  `OPENAI_BASE_URL` elsewhere "is treated as endpointless rather than silently
  carrying the credential to the new host", and the fix is to "import a
  profile that names the intended endpoint" (`inference.mdx`). The
  code is the same rule: `provider_profile_endpoints_are_active` deactivates a
  profile's endpoints when a provider config key ending `_BASE_URL` names a
  host outside the profile's endpoint list, leaving "no policy layer, and the
  credential binds only through explicit sandbox policy"
  (`https://github.com/opendatahub-io/openshell/blob/main/crates/openshell-server/src/grpc/provider`,
  checked at `v0.1.8-rhaiv.0`; the policy gate that applies it is
  `provider.rs`).
- Practical consequence of the endpointless route: the automatic
  profile-derived L7 policy and endpoint binding are gone, and each sandbox
  policy would need an explicit `credential_binding.provider` entry
  (`overview.mdx`; `profiles.mdx` documents that the gateway withholds
  static credential keys from endpointless profiles with no explicit binding).
  So the mlflow-demo pattern (`--type openai --config OPENAI_BASE_URL=...`,
  `demos/mlflow-openshell-tracing/README.md`) is a 0.0.116-era
  shortcut that silently loses the policy boundary on 0.1.x.
- Is a custom profile needed because of `inference.mdx`? Yes — and the
  docs' own worked example for exactly this situation is the
  `ollama-openai.yaml` custom profile (`inference.mdx`), which is the
  same shape as `maas-profile.yaml` here (custom id, endpoint = the real host,
  credentials declared, `binaries` named). Related: a profile attachment does
  not choose the model — the model id rides in each request body
  (`inference.mdx`), which is why `MAAS_MODEL` is script input, not a
  profile field.

## Q2 — Where does the MaaS token live; does the sandbox agent ever see it?

**Answer: gateway-side, encrypted; the sandbox sees only an opaque
placeholder, and the supervisor substitutes the real value on requests the
profile allows.**

- The token enters through the operator's workstation, not the sandbox:
  `openshell provider create --name maas --type maas-openai --credential
  OPENAI_API_KEY` passes only the key *name* on the command line; "The CLI
  reads its value from the local environment and stores it at the gateway. The
  sandbox receives a placeholder that the supervisor resolves on allowed
  requests" (`inference-routing-rhoai.md`). The env-read behavior is in
  the pinned-level CLI:
  `https://github.com/opendatahub-io/openshell/blob/main/crates/openshell-cli/src/commands/common`
  (`--credential KEY` with no `=` requires the local env var and rejects an
  empty value; `KEY=VALUE` inline form exists but is not used).
- Gateway-side storage is the credential store backed by the gateway database,
  wrapped with the installer-created key-encryption key
  `openshell-credential-storage-key-encryption-key`
  (`https://github.com/opendatahub-io/openshell/blob/main/deploy/rhoai/install`, which notes the KEK
  secret is "reused by a `lookup` in the credential-storage template").
- Inside the sandbox, the credential env var holds a *revisioned* placeholder
  (`openshell:resolve:env:v<N>_...`; observed live), not the
  token — the guide has you verify the placeholder form
  (`inference-routing-rhoai.md`), and the format is defined in
  `https://github.com/opendatahub-io/openshell/blob/main/crates/openshell-core/src/provider_credentials`.
  Live correction (2026-12-10): the unversioned string
  `openshell:resolve:env:OPENAI_API_KEY` is rejected by the supervisor with
  HTTP 500 `credential_unavailable` for endpoint-bound credentials (upstream
  `crates/openshell-core/src/secrets.rs`) — clients must send the
  value of `$OPENAI_API_KEY` verbatim and never hard-code the placeholder.
- The isolation contract is explicit in the credential snapshot code: "Only
  the prepared environment crosses an isolation boundary; resolver material
  remains in the supervisor" (`provider_credentials.rs`). Static
  credential placeholders resolve only at endpoints the profile declares
  (`profiles.mdx`), and the supervisor withholds credentials entirely when
  the binding metadata is incomplete (`profiles.mdx`).
- Audit trail: the native endpoint (route host) is visible in client output
  and OCSF audit logs; "the token value stays outside the sandbox"
  (`inference-routing-rhoai.md`).

## Q3 — Trusting a private CA for the MaaS route

**Answer (chart 0.1.7, interim): the chart value
`supervisor.network.additionalCaConfigMapName` exists, but the vendored
installer's allow-list does not permit it — this needs a documented local
change or a post-install `helm upgrade` step (decision needed).**

- What the chart supports: `supervisor.network.additionalCaConfigMapName` —
  "Name of an operator-owned ConfigMap with a `ca.crt` key containing
  additional destination CA certificates for sandbox supervisors"
  (`https://github.com/opendatahub-io/openshell/blob/main/deploy/helm/openshell/values`). The agent-ops
  guide ties it to the model route: "Chart 0.1.7 supports
  `supervisor.network.additionalCaConfigMapName`, referencing a ConfigMap in
  the gateway namespace with the CA certificates in its `ca.crt` key"
  (`inference-routing-rhoai.md`).
- Mechanics (chart 0.1.7 README, from `repo/out/charts/helm-chart-0.1.7.tgz`,
  README.md): create the ConfigMap in the gateway namespace
  (`kubectl create configmap private-destination-ca -n openshell
  --from-file=ca.crt=...`), set the value, and the chart mounts the source
  into the gateway and renders
  `[openshell.supervisor.network].additional_ca_bundle`; the Kubernetes driver
  copies a content-addressed ConfigMap into each sandbox namespace and mounts
  it in the dedicated supervisor pod at
  `/etc/openshell/tls/additional/ca-bundle.pem`, passed via
  `--additional-ca-bundle`. The configured roots **augment** default trust and
  do not configure proxy/OIDC/mTLS trust. Changing the ConfigMap alone does
  not roll the gateway: restart the gateway, then recreate affected sandboxes.
- Which CA: the MaaS gateway is a Gateway API `Gateway` in `openshift-ingress`
  — the default tenant's `maas-default-gateway`
  (the RHOAI 3.5 MaaS docs), and per-tenant listeners
  terminate TLS with the `router-certs-default` secret
  (the RHOAI 3.5 MaaS docs), with manual Routes using
  re-encrypt termination (the RHOAI 3.5 MaaS docs).
  `router-certs-default` is the OpenShift default ingress router certificate,
  whose chain is the cluster service CA unless the customer replaced the
  default router certificate. **Inference (labeled as such):** the CA to put
  in the ConfigMap is the CA that signed the default ingress certificate on
  the target cluster (cluster service CA by default); confirm
  with `oc get cm -n openshift-config-managed default-ingress-cert` or by
  inspecting the served chain before the first sandbox test. The agent-ops
  guide's local curl check says the same thing for the operator side
  (`inference-routing-rhoai.md`: add `--cacert`, do not disable
  verification).
- Installer gap: `install.py` merges every config value through a per-chart
  allow-list (`repo/installer/install.py`, byte-identical to
  `https://github.com/opendatahub-io/openshell/blob/main/deploy/rhoai/install.py`), and the gateway allow-list
  contains only `COMMON_VALUES` + a few `server.*` keys + route annotations —
  no `supervisor` key (COMMON_VALUES defined at `install.py`; enforced
  by `merge_values` at `install.py` and `install.py`, which reject
  anything else with "Unsupported or installer-owned Helm value"). So
  `supervisor.network.additionalCaConfigMapName` cannot be set through the
  installer config today. Options (per docs/reference/design.md decision 2
  "use the installer; don't fork it"):
  1. list it as a local change to `EXTRA_VALUES` in
     `installer/PROVENANCE.md` and resync later, or
  2. apply it post-install with a one-shot `helm upgrade` of the mirrored
     chart (works, but leaves the installer's next re-run unaware of it).
- Target-stack caveat: **chart 0.1.3 has no such value at all.**
  `supervisor:` in `repo/out/charts/helm-chart-0.1.3.tgz` has only `image`
  and `sandboxRuntime`, and `grep -r additionalCa` over that chart returns
  nothing — the destination-CA knob appeared in 0.1.7. Since the RHOAI 3.6
  path pins chart 0.1.3 (repo/config/rhoai-3.6.json), private-CA trust for
  the MaaS route on the target stack is an open question to resolve at RHOAI
  3.6 GA (the shipped chart revision may differ from upstream 0.1.3; watch
  item in docs/reference/design.md). If it still lacks the knob, the interim answer is that
  the MaaS route must carry a certificate the supervisors already trust
  (e.g. re-terminate the route with a cert signed by a CA in the default
  trust bundle).

## Q4 — Egress destination for the sandbox network policy

**Answer: TCP 443 to the MaaS route host — `maas.apps.example.com:443` in the
stub — from the dedicated supervisor pod(s) in each sandbox namespace, plus
DNS (53) to cluster DNS. Sandbox workload pods need no direct MaaS egress.**

- The upstream connection to MaaS is made by the supervisor's L7 relay, not by
  the workload: the profile is `enforcement: enforce`, so the sandbox proxy
  hands matching requests to the supervisor, which resolves the credential and
  relays to the profile endpoint (architecture in `overview.mdx` and the
  transport table in `profiles.mdx`; the chart's supervisor NetworkPolicy
  describes supervisors as carrying "policy-approved sandbox egress" —
  `repo/out/charts/helm-chart-0.1.7.tgz`, `templates/supervisor-networkpolicy.yaml`).
- Today that chart template permits all supervisor egress (`egress: - {}`),
  so the network policy manifests in `../network` tighten it: allow egress from supervisor pods (label
  `app.kubernetes.io/component: supervisor`) to TCP 443 of
  `maas.apps.example.com` and to cluster DNS on 53. In-cluster this resolves
  to the OpenShift router backing the MaaS gateway (`openshift-ingress`
  namespace; the gateway/route facts in Q3), so if the policy writes `ipBlock` rules
  instead of DNS-based policy, the destination is the router service/pods in
  `openshift-ingress`, not the MaaS tenant namespace.
- Do not add gateway-namespace egress for MaaS: the gateway never calls the
  model endpoint; it only stores credentials and pushes policy (Q2).
- Same destination set applies to the 0.1.3 target chart — its supervisor
  NetworkPolicy template has the same shape (checked in
  `repo/out/charts/helm-chart-0.1.3.tgz`).

---

## Obtaining and rotating the MaaS token

Per the RHOAI 3.5 MaaS docs (the RHOAI 3.5 MaaS docs):

- MaaS auth changed in 3.4: service-account tokens are out; "Inference
  endpoints accept only API keys with the `sk-oai-` prefix"
  (the RHOAI 3.5 MaaS docs, restated at :1359-1361). A
  MaaSSubscription (token quota) plus a MaaSAuthPolicy (gateway access) must
  both cover the caller's group, or requests get 429 / 403 respectively
  (the RHOAI 3.5 MaaS docs).
- Obtain (self-service, dashboard): Gen AI studio → API keys → Create API key;
  pick the subscription and an expiration of 30/60/90 (default)/180 days,
  1 year, or custom 1–365 (the RHOAI 3.5 MaaS docs). The
  plaintext key is shown once (the RHOAI 3.5 MaaS docs);
  save it straight into `repo/secrets/` (mode 600, git-ignored) — the script
  takes it from `MAAS_TOKEN_FILE` and never echoes it.
- Obtain (quick test): the Endpoints dialog issues a temporary
  1-hour, subscription-scoped key (the RHOAI 3.5 MaaS docs)
  — convenient for a one-shot smoke test, not for a standing provider.
- Lifetime: chosen at creation, capped by the tenant's `maxExpirationDays`
  (default cap 90 days when unset —
  the RHOAI 3.5 MaaS docs); changes to the cap affect
  only keys created afterwards (the RHOAI 3.5 MaaS docs).
- Rotate: create a new key, then re-register it on the existing provider:
  `MAAS_TOKEN_FILE=... ./configure-maas-provider.sh --rotate`, which runs
  `openshell provider update maas --credential OPENAI_API_KEY --wait` (the
  same update flow as `inference-routing-rhoai.md`). Then restart
  long-running agent processes in affected sandboxes so they pick up the new
  placeholder revision (`inference-routing-rhoai.md`, and the
  poll-for-provider-changes behavior in `inference.mdx`).
- Revoke: permanent, per key or per user; revoked keys get 401 on
  `/maas-api/v1/models` (the RHOAI 3.5 MaaS docs,
  procedure at :3503+). Rotating by hand = revoke old + update provider; the
  script does not revoke for you (no MaaS API calls from this repo).

### Per-team tokens vs one shared token

Recommendation: **one MaaS API key per team, one OpenShell provider instance
per team workspace.**

- MaaS keys are subscription-bound and group membership is frozen at key
  creation (the RHOAI 3.5 MaaS docs) — a shared key hides whose
  quota is consumed and survives team membership changes it should not.
- Revocation is per key (the RHOAI 3.5 MaaS docs+`): with
  per-team keys, revoking one team's key never disturbs the others; with a
  shared key it is all or nothing.
- Usage attribution/showback is per subscription in the MaaS observability
  dashboard (the RHOAI 3.5 MaaS docs); shared keys blur
  per-team usage numbers.
- OpenShell side, per-workspace profile imports (drop `--global`) keep each
  team's provider and credential scoped to that workspace (upstream
  `providers/README.md`); the profile file itself is shared, only the key
  differs.
- Exception: a single lab/validation provider (this repo's `maas` default) is
  fine for smoke tests — it never carries team traffic.

## Related work

**Network policy:** egress allow-list per sandbox namespace =
supervisor pods → `maas.apps.example.com:443` (TCP) + cluster DNS :53; nothing
from the gateway namespace to MaaS; workload pods → supervisor runtime port
only (already covered by the chart's supervisor ingress rule). Replace the
stub host with the real route host from `MAAS_URL` at install time.

**Validation:** a minimal chat completion from inside a sandbox —
exactly the agent-ops flow:

1. Attach the provider at sandbox create and pass the base URL
   (`inference-routing-rhoai.md`):
   `openshell sandbox create --name <sandbox> --from <workload-image>
   --provider maas --env "OPENAI_BASE_URL=https://maas.apps.example.com/v1" -- sleep infinity`
2. Confirm the sandbox holds only the placeholder
   (`inference-routing-rhoai.md`): `case "$OPENAI_API_KEY" in
   openshell:resolve:*) echo placeholder ;; esac`
3. Model discovery, then the minimal completion
   (`inference-routing-rhoai.md`): `curl -sS
   "${OPENAI_BASE_URL}/models" -H "Authorization: Bearer ${OPENAI_API_KEY}"`,
   then POST `${OPENAI_BASE_URL}/chat/completions` with
   `{"model":"<served-model-id>",...}`. Pass an unapproved binary (python3)
   once to confirm the denial path (`inference-routing-rhoai.md`).
4. Negative test outside any sandbox: an unauthenticated GET to the route must
   be 401/403 (`inference-routing-rhoai.md`, MaaS-side expectation in
   the RHOAI 3.5 MaaS docs).

## Open issues

- `supervisor.network.additionalCaConfigMapName` is installer-blocked (Q3) —
  open decision: PROVENANCE-listed EXTRA_VALUES change vs post-install
  `helm upgrade`.
- Chart 0.1.3 (RHOAI 3.6 target) has no destination-CA knob (Q3) — re-check at
  RHOAI 3.6 GA; may force re-signing the MaaS route cert instead.
- The exact signing CA of the default ingress certificate on the target
  cluster (Q3) is an inference until the served chain is inspected.
- The local ODH clone lacks the `v0.1.7-rhaiv.0` tag (Q1/Q2 caveats);
  `v0.1.8-rhaiv.0` is the nearest verifiable level.
