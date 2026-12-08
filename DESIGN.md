# Design: OpenShell on OpenShift with Red Hat Agent Sandbox and Kata

Status: O3 draft, 2026-12-07. Not a git repository yet (created only on Dan's go, task O18).
Research behind this design: `../O1-report.md` (agent-ops, Agent Sandbox API check) and
`../O2-report.md` (opendatahub-io/openshell `deploy/rhoai` installer).

## Goal and scope

Install OpenShell (agent policy: egress, syscalls, credentials, model access) on OpenShift 4.22, using
Red Hat components wherever they exist:

| Layer | Component | Source | Support today |
|---|---|---|---|
| Isolation | Kata (`kata` bare metal, `kata-remote` peer pods) | OpenShift sandboxed containers operator 1.13 | GA |
| Lifecycle | Red Hat build of Agent Sandbox 0.9.0 (`agents.x-k8s.io/v1beta1`) | `agent-sandbox-operator`, channel `preview-0.9`, ns `agent-sandbox-system` | Technology Preview |
| Policy | OpenShell gateway, supervisor, sandbox runtime | RHOAI 3.6 GA images `registry.redhat.io/rhoai/odh-openshell-*-rhel9` (not published yet); interim: ODH `quay.io/opendatahub/odh-openshell-*` | RHOAI 3.5: Developer Preview; 3.6: unknown |
| Install | `install.py` from opendatahub-io/openshell `deploy/rhoai` | vendored, Apache-2.0 | Ships with RHOAI 3.6 GA |
| Charts | gateway `oci://ghcr.io/nvidia/openshell/helm-chart`, console `oci://quay.io/ai-openshell/charts/console` | mirrored | Upstream (templates only) |
| Identity | Keycloak (Red Hat build of Keycloak) OIDC | existing customer Keycloak | Supported product |
| Models | MaaS (OpenAI-compatible) via an OpenShell provider profile | RHOAI MaaS | per RHOAI |

In scope: day-0 operators, OpenShell install, Kata selection, Keycloak clients, MaaS provider, network
policy, air-gap mirroring, FIPS statement, validation, runbook.
Out of scope: building our own OpenShell images, modifying the charts, the RHOAI dashboard agent view,
Kagenti, GPU runtimes.

## Version matrix

| Item | Interim (now) | Target (RHOAI 3.6 GA) |
|---|---|---|
| OpenShift | 4.22 (4.19+ needed for Landlock) | 4.22 |
| OSC | 1.13.x (channel resolved in O6) | same |
| Agent Sandbox | 0.9.0, `preview-0.9` | same or newer |
| Gateway chart | 0.1.7 | 0.1.3 (per RHOAI 3.6 config example) |
| Console chart | 0.1.5 | 0.1.5 |
| OpenShell images | ODH `v0.1.7-rhaiv.0`, pinned by digest (O5) | RHOAI 3.6 digests from `rhods-operator.3.6.0` CSV |

The interim to target switch (O17) is a reinstall, not an upgrade: the installer supports re-runs only
for installations made with the RHOAI 3.6 GA version or later (`deploy/rhoai/README.md:11-12`), and the
chart version goes down (0.1.7 to 0.1.3).

## Layout

| Path | Contents | Task |
|---|---|---|
| `DESIGN.md` | This file | O3 |
| `README.md`, `docs/` | Runbook (connected and air-gapped), troubleshooting, FIPS statement | O11, O15 |
| `installer/` | Vendored `install.py`, `verify.py`, tests, `PROVENANCE.md` (source commit, sha256, local changes) | O4 |
| `config/` | `interim-odh.json`, `rhoai-3.6.json` (installer configs), values overlays | O5, O7 |
| `operators/sandboxed-containers/` | Namespace, OperatorGroup, Subscription, KataConfig | O6 |
| `operators/agent-sandbox/` | Namespace, OperatorGroup, Subscription | O6 |
| `kata/` | RuntimeClass labelling, `defaultRuntimeClassName` overlay, kata vs kata-remote notes | O7 |
| `keycloak/` | Realm and client definitions (no secrets), CA notes | O9 |
| `providers/` | MaaS provider profile and token handling | O10 |
| `network/` | NetworkPolicies for sandbox namespaces | O12 |
| `mirror/` | `imageset-config.yaml`, chart mirroring script, IDMS, offline installer-host bundle | O8 |
| `tests/` | `validate.sh` (extends verify.py), saved results | O13 |
| `out/` | Build outputs (git-ignored) | — |

## Decisions

1. **Red Hat first.** Every component comes from a Red Hat operator or registry when one exists. The
   only non-Red Hat artifacts are the two Helm charts and, until RHOAI 3.6 GA, the ODH images. Each one
   is listed in the README's "Not from Red Hat" table.
2. **Use the installer; don't fork it.** Vendor `install.py` and `verify.py` unmodified when possible.
   Local changes are listed in `installer/PROVENANCE.md` so we can resync with upstream.
3. **Pin by digest.** All images by digest (image mirror rules only rewrite digest pulls); charts by
   version plus the digest of the OCI artifact.
4. **Documented operator installs only.** Install sandboxed containers and Agent Sandbox through OLM
   Subscriptions from the Red Hat catalog; don't edit operator-owned objects.
5. **Restricted security posture.** OpenShell 0.1.x runs under `restricted-v2`; no privileged SCC, no
   host mounts. Leave out agent-ops' legacy `kata-nftables-patch-job.yaml` (a privileged DaemonSet, only
   needed for 0.0.116).
6. **One Kata RuntimeClass per gateway**, set with `defaultRuntimeClassName`; the RuntimeClass carries
   `openshell.ai/sandbox-attachable=true`. Bare metal uses `kata`, cloud uses `kata-remote`.
7. **No secrets in files.** Credentials only in Kubernetes Secrets or local `secrets/` (git-ignored,
   mode 600). No cluster hostnames or customer names in committed files.
8. **Air-gap rule.** The cluster never reaches the internet. The installer host can be offline too:
   Python dependencies, the CLI and the charts are bundled on the connected side.
9. **No FIPS claim beyond what Red Hat states.** Document what is and isn't FIPS-validated (upstream
   OpenShell disclaims FIPS compliance) and how to check on a FIPS cluster.
10. **Don't use the shared demo cluster** for installs. Agent Sandbox there belongs to another team,
    and there's no Kata. Cluster tests (O16) need a separate OpenShift 4.22 cluster and Dan's approval.

## Open questions (owner task)

- Which sandboxed containers channel delivers 1.13.x on the v4.22 catalog? (O6)
- Does the generic `openai` provider type work against MaaS, or is `rhoai-openai` needed? (O10)
- Do we need the console (dashboard) release? The installer installs it unconditionally
  (`deploy/rhoai/install.py:1390`). (O5)
- What does the external `disconnected-readiness-scorer` check? (O8)
- OpenShell support level in RHOAI 3.6, and whether the charts move to a Red Hat location. (watch)
