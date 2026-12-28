# OpenShell version applicability ledger

Use this ledger before copying a value, workaround, or security setting between releases. `Live-tested` means the named evidence records a run. `Repo-read` means source or chart inspection only. Everything else is `UNVERIFIED`.

Sources: this repo (paths as given); upstream OpenShell at https://github.com/opendatahub-io/openshell (tags as given);
the Red Hat CAI Field Manual for Agent Security at https://github.com/rh-aiservices-bu/CAI-Field-Manual-Agent-Security
(commit 458705d; its sandbox chapters were tested on 0.0.116).

## Release ledger

| Release | Chart registry/location | Value-schema notes that matter here | SCC needed | Private-CA support | Known issues that apply | What this repo live-tested |
| --- | --- | --- | --- | --- | --- | --- |
| 0.0.116 | `oci://ghcr.io/nvidia/openshell/helm-chart`; the field manual also vendors the chart. [CAI Field Manual charts/vendor/DIGEST:1-6] | Old image keys; client-side render may need `agentSandbox.preflight.enabled: false`. [CAI Field Manual content/agent-security/openshell-newer.md:31-39] [CAI Field Manual docs/upstream-issues/openshell-agent-sandbox-preflight-client-render.md:8-24] | `privileged`; do not copy its privileged patch job to 0.1.x. [agent-ops manifests/kata-nftables-patch-job.yaml, written for 0.0.116] | No additional destination CA setting; relay workaround only. [CAI Field Manual docs/upstream-issues/openshell-egress-proxy-custom-ca.md:3-22] | All 0.0.116 rows in the issue matrix below. | None in this repo. The field manual, not this repo, validated 0.0.116. [CAI Field Manual content/agent-security/openshell-newer.md:17-25] |
| 0.1.3 | `oci://ghcr.io/nvidia/openshell/helm-chart`; this repo pins it for the RHOAI 3.6 config. [config/rhoai-3.6.json:3-6] | `server.defaultRuntimeClassName` exists. No `supervisor.network.additionalCaConfigMapName`; sandbox tolerations are `UNVERIFIED`. [kata/README.md:52-57] [config/README.md:143-146] | `restricted-v2`; no extra SCC. This is a design/source conclusion, not a live 0.1.3 result here. [docs/reference/design.md:72-76] | No supported additional destination CA value. [config/README.md:143-146] | The 0.1.10 broker panic does not apply. Other issue dispositions are `UNVERIFIED`. [upstream commit 724f0a02c, first in v0.1.11] | None recorded. The config and installer were validated offline only. [config/README.md:3-10] |
| 0.1.7 | `oci://ghcr.io/nvidia/openshell/helm-chart`; ODH images are separately digest-pinned. [config/interim-odh.json:3-6] [config/README.md:7-10] | Supports `server.defaultRuntimeClassName` and `supervisor.network.additionalCaConfigMapName`. It has no sandbox-pod toleration value; put the toleration in RuntimeClass scheduling. [installer/install.py:54-57] [docs/runbook-kata-aws.md §8] | `restricted-v2`; no extra SCC, live-tested. [docs/reference/live-test-results.md:39-46] | Supported and live-tested end to end. The ConfigMap must contain `ca.crt`. [docs/reference/live-test-results.md:44-44] [docs/reference/live-test-results.md:202-207] | Supervisor allow-all egress NetworkPolicy behavior applies. The 0.1.10 broker panic does not. [upstream commit 724f0a02c; upstream v0.1.7 isolation.rs:182-199] | Install, preflight, lifecycle, policy/egress, private CA, upgrade, MaaS, and Kata lifecycle. [docs/reference/live-test-results.md:37-49] [docs/runbook-kata-aws.md, Live test results] |
| 0.1.10 | Use `oci://quay.io/ai-openshell/charts/openshell`; GHCR stops at `0.1.10-pre.3`. [chart registries, checked 2026-12] | Additional CA is accepted by the repo installer because it is 0.1.7+. Other schema details, including sandbox tolerations, are `UNVERIFIED`. [installer/install.py:54-57] [installer/install.py:385-390] | `restricted-v2` worked without an extra SCC in a recorded external test. [another team's live test, OpenShift 4.22 FIPS, 2026-12] | Chart support follows the 0.1.7+ value gate; a 0.1.10 CA live result is `UNVERIFIED`. [installer/install.py:54-57] | **Egress broker panic on RHCOS 5.14: applies. Do not pin 0.1.10.** [upstream commit 724f0a02c, first in v0.1.11] | `UNVERIFIED`; no live test appears in the named evidence. |
| 0.1.11, `0.1.11-rhaiv.1`, `0.1.11-pre.3` | `oci://quay.io/ai-openshell/charts/openshell`. [upstream v0.1.11-rhaiv.1 docs/upgrade/registry-move.mdx:14-26] | Repo-read: `supervisor.network.additionalCaConfigMapName` and `server.defaultRuntimeClassName` exist. Top-level `tolerations` controls the gateway pod; a sandbox toleration key is `UNVERIFIED`. [upstream v0.1.11-rhaiv.1 deploy/helm/openshell/values.yaml:160-162] [upstream v0.1.11-rhaiv.1 deploy/helm/openshell/values.yaml:419-423] [upstream v0.1.11-rhaiv.1 deploy/helm/openshell/values.yaml:534-539] | `restricted-v2`; no privileged SCC. Source-read at `0.1.11-rhaiv.1`; recorded external live test covered 0.1.11. [upstream v0.1.11-rhaiv.1 docs/kubernetes/openshift.mdx:10-18] [another team's live test, OpenShift 4.22 FIPS, 2026-12] | Supported in source; recorded external 0.1.11 test passed and required sandbox recreation after CA changes. [upstream v0.1.11-rhaiv.1 docs/how-it-works/gateways/configuration.mdx:248-265] [another team's live test, OpenShift 4.22 FIPS, 2026-12] | The 0.1.10 broker panic is fixed. Other dispositions are `UNVERIFIED`. [upstream commit 724f0a02c, first in v0.1.11] | None by this repo. The 0.1.11 result above came from another recorded deployment; the field manual's `0.1.11-pre.3` notes are repo-read only. [another team's live test, OpenShift 4.22 FIPS, 2026-12] [CAI Field Manual content/agent-security/openshell-newer.md:21-25] |

## Known upstream issues by release

`Fixed` means evidence names the fix or demonstrates the replacement feature. `Unknown` means do not assume either direction.

| Upstream issue | 0.0.116 | 0.1.3 | 0.1.7 | 0.1.10 | 0.1.11 variants |
| --- | --- | --- | --- | --- | --- |
| Client-only Helm render fails Agent Sandbox preflight. [CAI Field Manual docs/upstream-issues/openshell-agent-sandbox-preflight-client-render.md:1-24] | Applies | Unknown | Unknown | Unknown | Unknown |
| Supervisor cannot trust a private destination CA. [CAI Field Manual docs/upstream-issues/openshell-egress-proxy-custom-ca.md:1-22] | Applies | Applies [config/README.md:143-146]; confirmed on the RHOAI 3.6.0 GA build, workaround below (live, 2026-12-23) | Fixed [docs/reference/live-test-results.md:41-44] | Fixed in chart; live result `UNVERIFIED` [installer/install.py:54-57] | Fixed [another team's live test, OpenShift 4.22 FIPS, 2026-12] |
| Legacy `openai` provider injects no credential. [CAI Field Manual docs/upstream-issues/openshell-legacy-provider-no-credential.md:1-26] | Applies | Unknown | Unknown | Unknown | Unknown |
| Reusing a policy rule name merges binaries. [CAI Field Manual docs/upstream-issues/openshell-policy-update-merges-rule.md:1-28] | Applies | Applies (RHOAI 3.6.0 GA build; our live test, 2026-12-17) | Applies (our live test, 2026-12-17); remove plus add in one `policy update` call deletes the rule, use two calls [docs/bring-your-own-agent.md §2] | Unknown | Unknown |
| Broker-only subject token cannot refresh through an mTLS-only gateway. [CAI Field Manual docs/upstream-issues/openshell-subject-token-refresh-mtls-gateway.md:1-12] | Applies | Unknown | Unknown | Unknown | Unknown |
| Revoked role remains usable until exchanged-token cache expiry. [CAI Field Manual docs/upstream-issues/openshell-token-grant-cache-revocation-lag.md:1-12] | Applies | Unknown | Unknown | Unknown | Unknown |
| Token-grant scope cannot vary by MCP tool call. [CAI Field Manual docs/upstream-issues/openshell-token-grant-per-tool-scope.md:1-12] | Applies | Unknown | Unknown | Unknown | Unknown |
| RHCOS 5.14 egress broker panic introduced in 0.1.10. [upstream commit 724f0a02c, first in v0.1.11] | Does not apply | Does not apply | Does not apply | Applies | Fixed |
| Driver NetworkPolicy permits all supervisor egress. [upstream v0.1.7 crates/openshell-driver-kubernetes/src/isolation.rs:182-199] | Unknown | Unknown | Applies | Unknown | Unknown |

## Before upgrading

1. Pin and mirror the exact chart and image versions. Re-check every config and values overlay against the target chart; 0.1.x changed image and gateway configuration keys. [docs/reference/design.md:68-69] [CAI Field Manual content/agent-security/openshell-newer.md:31-39]
2. Run the installer check and preflight, then run `50-validate.sh --smoke`. The recorded end-to-end sequence exercised install, login, provider setup, lifecycle, and teardown. [docs/reference/live-test-results.md:212-220]
3. Re-run policy deny/allow, private-CA HTTPS, and create → Ready → delete lifecycle checks. [docs/reference/live-test-results.md:41-44]
4. Re-check CA rotation behavior. Restart or redeploy the gateway and recreate affected sandboxes after changing the bundle. [upstream v0.1.11-rhaiv.1 docs/how-it-works/gateways/configuration.mdx:248-265]
5. Re-check SCC annotations and confirm no privileged binding or legacy privileged patch remains on 0.1.x. [docs/reference/design.md:72-74]
6. Re-sync each copied RuntimeClass `handler`, `overhead`, and `scheduling` from the operator-created class after the sandboxed-containers operator changes. [kata/README.md:136-145]
7. Stop and recreate long-running sandboxes when the target release requires new supervisor or sandbox-runtime images; an upgrade does not replace those images in running sandboxes. [CAI Field Manual content/agent-security/openshell-newer.md:31-39]

## RHOAI 3.6.0 GA build (live, 2026-12-17)

The RHOAI 3.6.0 images (`registry.redhat.io/rhoai/odh-openshell-*-rhel9:v3.6.0`, digests in [config/rhoai-3.6.json](../../config/rhoai-3.6.json)) are built from `red-hat-data-services/openshell` commit `480b6c7d`, which is `v0.1.3-rhaiv.1` plus 187 commits. The Helm chart directory is unchanged from `v0.1.3-rhaiv.1`, so the 0.1.3 chart applies, with no supervisor private-CA value. The gateway and the `odh-openshell-cli-rhel9` CLI report version `0.0.0`.

On OpenShift 4.22 with `IMAGE_SET=rhoai-3.6` and SQLite, in a throwaway namespace: install, OIDC CLI login, `validate.py status` and `lifecycle` passed. `validate.py policy` passed on the default policy and on [the full example policy](../../network/openshell-policy-full-example.yaml) with `hard_requirement`: seccomp mode 2, `no_new_privs`, Landlock denials, workdir writes. Workload pods ran under `restricted-v2`. Rule-name merging behaved as in 0.1.7. Private-CA egress was not tested because the chart lacks the value.


## RHOAI 3.6.0 GA: private-CA endpoints (live, 2026-12-23)

**Problem.** On the 3.6.0 GA build (chart 0.1.3) a sandbox can't call an HTTPS endpoint whose certificate chains to a
private or non-commercial CA, for example MaaS behind the cluster's self-signed ingress certificate. Each sandbox has a
separate supervisor pod (label `openshell.ai/boundary-role: supervisor`) running the supervisor image
(`crates/openshell-driver-kubernetes/src/sandbox_runtime.rs:418-420` at v0.1.3). It does the upstream TLS and trusts
only the bundled Mozilla roots plus the first system bundle in its own image
(`crates/openshell-supervisor-network/src/l7/tls.rs:24-30,450-460`). `SSL_CERT_FILE` is ignored, `proxy_ca_bundle`
applies only with an upstream proxy, and 0.1.3 has no supervisor CA value. Seen live as `ssl_verify=19` from the
supervisor pod and a failed chat call. Product request: [RHAIRFE-4150](https://redhat.atlassian.net/browse/RHAIRFE-4150).

**Why the cluster CA bundle can't be used directly.** OpenShift's trusted-CA injection
(`config.openshift.io/inject-trusted-cabundle: "true"`) and RHOAI's `odh-trusted-ca-bundle` write key `ca-bundle.crt`;
upstream 0.1.7+ `supervisor.network.additionalCaConfigMapName` reads key `ca.crt`, and 0.1.3 can't mount a ConfigMap
into the supervisor at all. The default self-signed ingress CA is not in the injected bundle unless an administrator
adds it to the Proxy `trustedCA` (`user-ca-bundle`), a cluster-wide change.

**Workaround (verified on the 3.6.0 GA build).** Build a derived supervisor image that adds the CA to its trust store,
push it where the cluster can pull it, and point the gateway at it with only `supervisor.image.*` changed:

```bash
podman build -f workarounds/supervisor-private-ca/Containerfile \
  --build-arg BASE=registry.redhat.io/rhoai/odh-openshell-supervisor-rhel9@sha256:<GA digest> \
  -t <registry>/<ns>/openshell-supervisor-private-ca:3.6.0 <dir containing ca.crt>
helm upgrade openshell oci://ghcr.io/nvidia/openshell/helm-chart --version 0.1.3 -n <gateway-ns> --reuse-values \
  --set supervisor.image.registry=<registry> \
  --set supervisor.image.repository=<ns>/openshell-supervisor-private-ca \
  --set supervisor.image.digest=<pushed digest>
```

Run a server dry-run first: the only manifest changes should be `supervisor_image` in the gateway config and its
`checksum/gateway-config` annotation (the gateway pod restarts once). New sandboxes then pick up the derived image.
Results with it: MaaS chat call through the supervisor HTTP 200, credential placeholder injection and credential
isolation unchanged, OpenClaw policy and lifecycle checks and a workbench-to-sandbox flow all passed.

Limits: it's a custom image of a Red Hat component (support impact), it must be rebuilt for every CA rotation and
every supervisor image update, and it doesn't follow the cluster's trust configuration. `helm rollback` restores the GA
image.

## RHOAI 3.6.0 GA: cross-repo live findings (2026-12-28)

These findings were live-tested with the RHOAI 3.6 GA OpenShell chart 0.1.3 on OpenShift/AWS. They affect client
or workload design around the platform rather than the platform installer itself.

| Finding | Symptom | Cause | Workaround or disposition | Source |
| --- | --- | --- | --- | --- |
| In-cluster ingress-router path resets direct connections | A workbench TCP connection to `router-internal-default.openshift-ingress.svc:443` opens, but the router resets the TLS ClientHello; OpenShell gRPC and the Keycloak token exchange fail on that path. | `router-default` runs with `ROUTER_USE_PROXY_PROTOCOL=true` behind an AWS Classic Load Balancer and expects a PROXY protocol header before TLS. A direct Service client sends TLS first. | Use NetworkPolicy `ipBlock` entries for the external load balancer's current IP addresses; this is fragile and becomes stale when those addresses change. A direct gateway-Service path is a design option, but needs gateway ingress policy, Keycloak reachability, and correct TLS authority handling; it is `UNVERIFIED`. Check the router setting before selecting either path. | Workbench repo `docs/live-results-2026-12-23.md:53-75` and `docs/manifests.md:28-64`. |
| Python venv under `/opt` is unreadable in the default sandbox policy | A `ubi9/python-312` workload reaches `/opt/app-root/bin/python3` but exits during `init_import_site` with `PermissionError`. | The default OpenShell sandbox filesystem policy does not allow reads under `/opt`, where the image's Python venv is installed. | Use a purpose-approved image whose interpreter and standard library are under allowed paths. The digest-pinned `ubi9/ubi` template with system `/usr/bin/python3` passed. Do not broaden filesystem access without security review. | Workbench repo `docs/client-library.md:66-80` and `docs/live-results-2026-12-23.md:82-91`. |
| OpenClaw trusted-proxy UI is incompatible with `openshell forward` | Keycloak and oauth2-proxy authenticate the owner, but OpenClaw rejects the proxied UI with HTTP 403 `proxy_attribution_required`. | `openshell forward` delivers the connection to the sandbox from loopback. oauth2-proxy then connects to loopback OpenClaw, and this pinned OpenClaw version cannot establish the trusted-proxy attribution it requires for the request. | Closed as not viable on this version. Keep the opt-in code disabled and use embedded `openclaw agent --local`; do not expose the raw UI port as a bypass. | Agent repo `docs/openclaw-ui-proxy.md:286-318`. |
