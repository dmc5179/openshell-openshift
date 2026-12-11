# In-cluster MaaS endpoint for OpenShell supervisors

Decision: option c (2026-12-07) — reach MaaS through an in-cluster endpoint instead of the
external route, to dodge the private-CA trust gap recorded in README.md Q3. Problem: the
supervisor's upstream TLS trusts only Mozilla roots plus CAs in the supervisor image
(`tls.rs`), not the OpenShift service CA. This file works through the four design questions
and picks a variant.

Method (nothing called, nothing downloaded): doc-read of the RHOAI 3.5 MaaS docs
(Red Hat OpenShift AI 3.5 *Govern LLM access with Models-as-a-Service*) plus the OCP 4.22 "Network security"
chapter (cited by section, no line numbers) and full-text searches of the
docs for `maas-default-gateway`, `Models-as-a-Service gateway`, `AuthPolicy`,
`RateLimitPolicy`, `IPsec OVN-Kubernetes`; code-read of the ODH fork at
`v0.1.11-rhaiv.1` (c1f9051) — `tls.rs`, `run.rs`, `proxy.rs`, `driver_utils.rs`,
`upstream_proxy.rs`, `policy.rs`, kubernetes-driver `config.rs`; chart-read of
`repo/out/charts/helm-chart-0.1.3.tgz` and `helm-chart-0.1.7.tgz` (`values.yaml`,
`_helpers.tpl`, README tables); installer-read of `repo/installer/install.py`. Upstream
docs read at upstream HEAD (`inference.mdx`, `profiles.mdx`).

---

## Q1 — What fronts MaaS in-cluster (and do the policies apply there?)

**Answer: a Gateway API Gateway (`maas-default-gateway`, namespace `openshift-ingress`)
backed by a Gateway-controller Service in the same namespace, with one documented listener —
port 443, HTTPS, TLS terminated with `router-certs-default`. Auth and rate limits are
enforced on the gateway data plane, so they cover in-cluster traffic to that Service
(inference; to be confirmed on a cluster). No in-cluster URL is documented.**

- The Gateway: `maas-default-gateway` in `openshift-ingress`, `openshift-default`
  GatewayClass, annotations `opendatahub.io/managed: "false"` and
  `security.opendatahub.io/authorino-tls-bootstrap: "true"`
  (the RHOAI 3.5 MaaS docs; existence re-stated at
  the RHOAI 3.5 MaaS docs).
- Listener: the MaaS prerequisites require "a listener on port 443 with HTTPS protocol"
  (the RHOAI 3.5 MaaS docs), and the example Gateway spec has exactly one
  listener — name `https`, `port: 443`, `protocol: HTTPS`, `tls.mode: Terminate`,
  certificate `router-certs-default` (the RHOAI 3.5 MaaS docs).
  No HTTP listener is documented anywhere in the MaaS docs.
- Backing Service: the OpenShift Gateway controller provisions a Service in
  `openshift-ingress`; the docs never name it — operators are told to discover it by label:
  `oc get svc -n <gateway-namespace> -l gateway.networking.k8s.io/gateway-name=<name>`
  (the RHOAI 3.5 MaaS docs, the manual-Route fallback in the
  multi-tenant procedure). Same mechanism for the default gateway
  (the RHOAI 3.5 MaaS docs reads the Gateway's listener hostname, not a
  service name).
- Policies: auth and rate limiting live at the gateway, not at the Route. In RHOAI 3.5 a
  single gateway-scoped AuthPolicy `maas-gateway-auth` per tenant gateway "aggregates
  authentication and authorization rules for all models served through that tenant"
  — API-key validation, OIDC verification, subscription checks, tenant isolation
  (the RHOAI 3.5 MaaS docs); per-model
  AuthPolicy and TokenRateLimitPolicy objects are created by the controller in each model
  namespace (the RHOAI 3.5 MaaS docs); missing quota/policy yields 429/403
  (the RHOAI 3.5 MaaS docs). The OpenShift Route is only the external entry —
  the cleanup table lists "HTTPRoute (internal API routing)" vs "Gateway and OpenShift Route
  (external access)" (the RHOAI 3.5 MaaS docs). **Inference
  (labeled):** because the AuthPolicy/TokenRateLimitPolicy attach to the gateway and
  HTTPRoute, any traffic that traverses the gateway Service — in-cluster or via the Route —
  passes the same Envoy/Authorino enforcement, so the API-key AuthPolicy and rate limits do
  apply to in-cluster callers. The docs never test this from in-cluster against the Service
  (their curl checks all use the route hostname, e.g.
  the RHOAI 3.5 MaaS docs), so confirm on a cluster before relying on it.
- Documented in-cluster URL: none. The Endpoints dialog exposes "The API endpoint URL for
  accessing the model through the MaaS gateway from outside the cluster"
  (the RHOAI 3.5 MaaS docs); all documented base URLs are
  `https://<maas-gateway-url>` route hostnames (the RHOAI 3.5 MaaS docs).
  A further wrinkle for any service-name endpoint: Gateway API routing matches the
  request host against the HTTPRoute's route hostname, so a request addressed to the Service
  FQDN instead of `maas.apps.example.com` would not select the MaaS route at all
  (standard Gateway API host-matching behavior; not MaaS-documented — verify on a cluster).

## Q2 — Variant c1: plain HTTP in-cluster

**Answer: the OpenShell side fully accepts it — a profile endpoint is scheme-less, plain
HTTP is auto-detected and relays through the same L7 path, and credentials are still
substituted (there is no https-only rule anywhere in the code). The blocker is on the MaaS
side: the documented gateway has no HTTP listener, and pod-to-pod plaintext is only
partially encryptable by OVN IPsec.**

- Profile endpoints carry no scheme: `host` + `port` + `protocol: rest`
  (`profiles.mdx`; the repo's own `maas-profile.yaml` endpoint block; the upstream
  custom-endpoint example declares `host`/`port: 11434`/`protocol: rest` at
  `inference.mdx` and drives it with
  `--env OPENAI_BASE_URL=http://host.openshell.internal:11434/v1` — `inference.mdx`).
  Host matching is by hostname, not scheme: a provider whose base-URL config names a host
  outside the profile's endpoint list is endpointless (`inference.mdx`;
  `provider.rs`), so an `http://` URL on an in-cluster service name binds exactly
  like `https://` on the route host.
- Credential injection has no TLS gate. Static credential substitution is an L7-HTTP-relay
  feature; only `tls: skip` and non-HTTP tunnels skip it (`profiles.mdx`); endpoints of
  credentialed profiles require L7 inspection and cannot use `tls: skip` unless
  `allow_uninspected_credentials: true` (`profiles.mdx`); token grants reject
  `tls: skip`/`protocol: sql` because those modes cannot inject the HTTP credential
  (`profiles.mdx`).
- Code confirms the plaintext path: the supervisor classifies the tunnel payload
  (`proxy.rs`, TLS detection `tls.rs`); a detected TLS payload is
  terminated and re-encrypted upstream (`proxy.rs`); a detected plaintext HTTP/1
  payload ("Plaintext HTTP detected", `proxy.rs`) goes through the *same*
  `prepare_http_relay` + `relay_http_stream` to the upstream dialed in the clear
  (`proxy.rs`). In cluster mode networking is always proxy mode — "In cluster mode
  we always run with proxy networking so all egress can be evaluated" (`policy.rs`)
  — so this relay always runs.
- No https-only rule on provider endpoints: greps for `http://`, `insecure`,
  `tls_required`, `allow_plaintext` across `crates/openshell-supervisor-network/src/` and
  provider code find only the *corporate upstream proxy* machinery
  (`upstream_proxy.rs`; `driver_utils.rs`) — the acknowledgement
  that Basic auth to an `http://` forward proxy is cleartext. That governs the operator's
  egress proxy, not provider endpoint schemes, and nothing in it forbids a plaintext
  provider endpoint.
- OVN-Kubernetes IPsec (OCP 4.22 "Network security", ch. 6): "All pod-to-pod
  network traffic between nodes on the OVN-Kubernetes cluster network is encrypted with
  IPsec in Transport mode. IPsec is disabled by default." Modes are Disabled (cluster
  default), External, and Full (§6.1). Encrypted flows under pod-to-pod IPsec: pods on
  *different nodes*, and host-network pod → cluster-network pod. **Not** encrypted:
  same-node pod traffic, host-network ↔ host-network, and **cluster-network pod →
  host-network pod** (§6.5.1). So c1's cleartext key is on the wire encrypted only if the
  cluster enables IPsec Full *and* both ends are cluster-network pods on different nodes —
  and if the MaaS gateway pods run host-network (as router-backed ingress pods commonly
  do; unverified), the supervisor→gateway flow falls in the explicitly-unencrypted set.
  IPsec Full is also a cluster-wide platform change with node reboots (ch. 6 note), not
  something this repo can assume.
- Verdict: **c1 is not viable as documented.** The MaaS gateway is documented HTTPS-only
  (the RHOAI 3.5 MaaS docs); a plaintext variant would require adding an HTTP
  listener to the MaaS gateway (a change to the documented MaaS prerequisite), DNS/host-header
  alignment to the route hostname (Q1), and acceptance of the IPsec caveats above. Bypassing
  the gateway to reach model services directly is out: it would skip the AuthPolicy and
  token-rate-limit enforcement that lives at the gateway (Q1).

## Q3 — Variant c3: the chart's proxy CA bundle

**Answer: the bundle is *not* proxy-only — the supervisor folds it into
`system_ca_bundle`, which builds the upstream root store, so it would also trust the MaaS
CA. But it is hard-gated: the driver rejects `proxy_ca_bundle` unless an `https_proxy`
(corporate forward proxy) is configured, and the installer's allow-list does not permit
`proxy.*`/`upstreamProxy.*` at all.**

- What the value actually is: in both charts the knob is `upstreamProxy.caBundle`
  (`helm-chart-0.1.3.tgz` values.yaml, comment at :97, `caBundle:` at :110;
  `helm-chart-0.1.7.tgz` values.yaml, comment at :165, `caBundle:` at :178). The
  legacy root-level `proxy.caBundle` spelling is still
  accepted and migrated by `_helpers.tpl`, which maps
  `legacyProxy.caBundle.configMapName` to driver config
  `proxy_ca_bundle = /etc/openshell-tls/proxy-ca/ca.crt` (`_helpers.tpl` in
  0.1.3; `_helpers.tpl` in 0.1.7).
- Trace of `system_ca_bundle` in `build_upstream_root_store` (`tls.rs`): the root
  store is Mozilla roots (`webpki_roots`, `tls.rs`) overlaid with `system_ca_bundle`
  (`tls.rs`). That parameter originates in `run.rs`: the supervisor reads the
  image's system bundle (`tls.rs`, paths at `tls.rs`), then — inside the
  `NetworkMode::Proxy` block (`run.rs`), which always applies in cluster mode
  (`policy.rs`) — appends the operator proxy CA bundle
  (`run.rs`, comment `run.rs`: the bundle "must be trusted for upstream
  re-encryption (build_upstream_client_config below) and by sandbox processes … not only
  for the TLS handshake with an https:// proxy listener") and the additional destination
  CA (`run.rs`, helper doc `run.rs`). The merged bundle is then passed to
  `build_upstream_client_config(&system_ca_bundle)` (`run.rs`), i.e. it becomes part of
  the upstream root store (`tls.rs`).
- The gate that kills standalone use: the Kubernetes driver validates the operator proxy
  settings through `validate_upstream_proxy_settings` (`config.rs`), which rejects
  a CA bundle without a proxy URL — "proxy_ca_bundle is set but no https_proxy is
  configured" (`driver_utils.rs`; rationale at `driver_utils.rs`: "A CA
  bundle only makes sense relative to a proxy boundary"; validator doc at
  `driver_utils.rs`). So `upstreamProxy.caBundle`
  cannot be used as a free-standing "trust the MaaS CA" knob; it exists for corporate
  forward proxies. (Footnote: in a deployment that *does* run an `https://` corporate
  proxy, adding the ingress-router CA to that ConfigMap would reach the upstream root
  store per the trace above — but the chart README says to "supply only the CA that signs
  your proxy's certificate, or that the proxy re-signs intercepted upstream certificates
  with" (`helm-chart-0.1.7.tgz` README table at values.yaml; same text at
  values.yaml in 0.1.3), so that is undocumented use, and the same entry warns that a
  full merged trust bundle (e.g. the OpenShift inject-trusted-cabundle ConfigMap) can
  exceed the sandbox boundary's control-frame budget. The CA reaches the supervisor
  through each sandbox's immutable bootstrap Secret, staged by the gateway — same README
  entry.)
- Installer: `EXTRA_VALUES` for the gateway allow-list is `COMMON_VALUES` +
  `server.{workspaceStorageClass,workspaceDefaultStorageSize,defaultRuntimeClassName,sandboxImagePullSecrets}`
  + `openshiftRoute.annotations` (`install.py`); `merge_values` rejects any other key
  with "Unsupported or installer-owned Helm value" (`install.py`). So neither
  `proxy.*` nor `upstreamProxy.*` can be set through the installer — the same gap as
  `supervisor.network.additionalCaConfigMapName` (README.md Q3).
- Verdict: **c3 does not work for this problem**: without a corporate proxy the value is
  refused (`driver_utils.rs`), and with or without one the installer blocks it
  (`install.py`). It only becomes relevant if a customer already runs an
  `https://` egress proxy — a different scenario than option c assumed.

## Q4 — Variant c2: in-cluster HTTPS + CA

**Same as option a — and in-cluster HTTPS does not dodge the CA, for two reasons.**

- The certificate the supervisor must trust is the same on every path: the gateway
  terminates TLS with `router-certs-default` (the RHOAI 3.5 MaaS docs)
  whether the connection arrives via the external Route or via the in-cluster Service. The
  cluster service CA appears only on Authorino's own listener (gateway-internal, service
  serving cert, the RHOAI 3.5 MaaS docs), never on the data path a
  supervisor dials. So the trust gap is identical to the external route, and the solution
  is the one already recorded in README.md Q3: chart 0.1.7
  `supervisor.network.additionalCaConfigMapName` (values.yaml) — installer-blocked
  (`install.py`) and absent from chart 0.1.3 (the RHOAI 3.6 pin).
- Extra wrinkle if the endpoint is the Service FQDN rather than the route host: the
  supervisor verifies the name it dialed against the presented certificate
  (`tls.rs` builds the `ServerName` from the dialed hostname; the upstream config
  uses rustls' default verification — the only custom/dangerous verifier in the file is
  test-only, `tls.rs`). `router-certs-default` carries the default ingress domain
  SANs, not a Service-FQDN SAN, so an HTTPS endpoint on
  `<gateway-svc>.openshift-ingress.svc` would fail hostname verification even with the CA
  installed (inference from cert content expectations; verify the SANs on a cluster). The only
  in-cluster-ish HTTPS form that verifies is dialing the route hostname — which is option
  a proper, with the pod→ingress-VIP path staying inside the cluster network anyway.

---

## Recommendation

**Keep the external-route endpoint; adopt none of c1/c2/c3 today.** The premise of option
c — that an in-cluster endpoint would be covered by the service CA the way an in-cluster
service normally is — does not hold for MaaS: the gateway terminates TLS with the default
ingress router certificate on every path (the RHOAI 3.5 MaaS docs), so
option c changes nothing about which CA the supervisor must trust, while every in-cluster
variant adds an undocumented requirement (c1: HTTP listener + host-header alignment; c2:
Service-FQDN SAN; c3: a corporate proxy).

Exact profile endpoint shape (unchanged from the existing `maas-profile.yaml`):

- endpoint: `host: maas.apps.example.com` (route-host stub, no scheme, no path),
  `port: 443`, `protocol: rest`, `enforcement: enforce`, rules for
  `/v1/models`, `/v1/chat/completions`, `/v1/completions`
- sandbox env: `OPENAI_BASE_URL=https://maas.apps.example.com/v1`
- trust: README.md Q3 — `supervisor.network.additionalCaConfigMapName` on chart 0.1.7
  (needs the installer `EXTRA_VALUES` change recorded in `installer/PROVENANCE.md`)
  or a publicly-trusted certificate on the default router; re-check chart 0.1.3 at RHOAI
  3.6 GA. If the customer's default router cert is publicly signed, no trust knob is
  needed at all — that is the cheapest variant and should be checked first.

NetworkPolicy implication: unchanged from README.md Q4 — supervisor pods
(`app.kubernetes.io/component: supervisor`) → TCP 443 to the MaaS route host + DNS 53 to
cluster DNS; workload pods need no MaaS egress. Only if a c1-style in-cluster endpoint were
ever adopted would the policy instead allow egress to the gateway Service (ClusterIP in
`openshift-ingress`, discovered by the label in Q1) on its service port — `openshift-ingress`
is off-limits to *modify* (observed in our testing (OpenShift 4.22, 2026-12)) but egress *to* it is a normal NetworkPolicy
destination.

## To test on a cluster

1. Record the actual exposure: `oc get gateway maas-default-gateway -n openshift-ingress -o
   yaml` (listeners — confirm HTTPS-only or find an HTTP listener),
   `oc get svc -n openshift-ingress -l gateway.networking.k8s.io/gateway-name=maas-default-gateway`
   (service name, type, ports), and whether the gateway pods are hostNetwork (decides the
   IPsec §6.5.1 classification for any future c1 attempt).
2. From a plain test pod (not OpenShell): curl the Service ClusterIP with `Host:`/SNI set to
   the route hostname, unauthenticated and with a valid `sk-oai-` key, and once past a
   subscription limit — this validates the Q1 inference that AuthPolicy/TokenRateLimitPolicy
   apply to in-cluster traffic (expect 401/403 vs 200 vs 429, matching
   the RHOAI 3.5 MaaS docs). Also try without the route-hostname
   Host header to confirm the Q1 host-matching wrinkle.
3. Inspect the served certificate chain and `router-certs-default` SANs (`openssl s_client`
   or the Secret) — settles both the README.md Q3 "which CA" inference and the Q4
   Service-FQDN hostname-verification claim.
4. Note the cluster's IPsec posture (`Network.operator.openshift.io` / NetworkType config)
   so any future plaintext discussion starts from the recorded mode.
5. Only if a customer explicitly wants the in-cluster experiment (disposable cluster): add
   an HTTP listener to a *test* gateway, point a `maas-openai` profile endpoint at
   `<gateway-svc>.openshift-ingress.svc` and run the provider validation flow with
   `OPENAI_BASE_URL=http://<gateway-svc>.openshift-ingress.svc:<port>/v1` — confirm the
   placeholder is substituted on the plaintext relay (OCSF HttpActivity allows, token not in
   sandbox), that the endpointless rule does not trip (endpoint host must equal the base-URL
   host exactly, `provider.rs`), and that AuthPolicy/rate limits still fire.

## Open issues

- The Q1 "policies apply in-cluster" statement is an architectural inference; cluster test 2
  above settles it with evidence.
- Whether the MaaS gateway infra pods run hostNetwork (affects the IPsec §6.5.1
  classification) is cluster-dependent and unverified.
- Unchanged from README.md Q3: installer gap for
  `supervisor.network.additionalCaConfigMapName`, chart 0.1.3 lacking the knob,
  and the signing CA of the default ingress certificate on the target cluster.
- Code statements here are read at ODH `v0.1.11-rhaiv.1` (c1f9051); the interim stack pins
  ODH images `v0.1.7-rhaiv.0`, which the local clone does not have. The
  proxy-CA-folds-into-upstream-roots behavior and the https_proxy gate are both present in
  the shipped chart documentation (`helm-chart-0.1.7.tgz` values.yaml), which
  corroborates the newer checkout, but re-confirm on the pinned images if
  c3 is ever revisited.
