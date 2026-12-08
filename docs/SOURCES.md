# Sources behind the citations in this repository

Files in this repository cite `file:line` locations in source checkouts, text extracts of
Red Hat documentation, and internal research notes. This page explains what those names
refer to. Line numbers refer to the versions listed here.

## Source checkouts

| Name used in citations | What it is |
|---|---|
| `upstream/openshell` | [NVIDIA/OpenShell](https://github.com/NVIDIA/OpenShell) at commit `aa521db43e11a65d370ebc4f974b72834ab5643b` (2026-12-07) |
| `src/odh-openshell` | [opendatahub-io/openshell](https://github.com/opendatahub-io/openshell) at commit `c1f9051ee4cd026dde789db72a2da843db7f58f9` (2026-12-07); `installer/` is vendored from its `deploy/rhoai/` (see `installer/PROVENANCE.md`) |
| `src/agent-ops` | [opendatahub-io/agent-ops](https://github.com/opendatahub-io/agent-ops) at commit `c8c4712252b48f4b975e73cc9980fb895f67d047` |
| `out/charts/*.tgz`, `helm-chart/templates/...` | The pinned Helm charts: gateway chart `oci://ghcr.io/nvidia/openshell/helm-chart` 0.1.7 and 0.1.3, console chart `oci://quay.io/ai-openshell/charts/console` 0.1.5 (pull with `mirror/mirror-charts.sh`) |

## Red Hat documentation extracts

`docs-*.txt` names are plain-text extracts of these Red Hat documents, taken on
2026-12-07 and 2026-12-08. Read the published versions on docs.redhat.com.

| Extract | Document |
|---|---|
| `docs-osc113-bare-metal.txt` | Deploying OpenShift sandboxed containers on bare-metal servers (OpenShift sandboxed containers 1.13) |
| `docs-osc113-aws-peer-pods.txt` | Deploying OpenShift sandboxed containers on AWS (OpenShift sandboxed containers 1.13) |
| `docs-osc113-agent-sandbox.txt` | Deploying Red Hat build of Agent Sandbox (OpenShift sandboxed containers 1.13) |
| `docs-fips-osc-1-13-release-notes.txt` | Release notes (OpenShift sandboxed containers 1.13) |
| `docs-maas-govern-llm-access.txt` | Govern LLM access with Models-as-a-Service (Red Hat OpenShift AI Self-Managed 3.5) |
| `docs-egressfirewall-422.txt` | Configuring an egress firewall for a project (OpenShift Container Platform 4.22) |
| `docs-fips-ocp-4-22-installation-overview.txt` | Installation overview (OpenShift Container Platform 4.22) |
| `docs-rhbk-server-admin-guide-26-6.txt` | Server Administration Guide (Red Hat build of Keycloak 26.6) |
| `docs-rhbk-operator-guide.txt` | Operator Guide (Red Hat build of Keycloak 26.6) |
| `docs-fips-rhbk-26-6-securing.txt` | Securing Applications and Services Guide (Red Hat build of Keycloak 26.6) |
| `docs-fips-rhel-9-security-hardening.txt` | Security hardening (Red Hat Enterprise Linux 9) |
| `docs-fips-red-hat-hardened-images-overview.txt` | Red Hat Hardened Images for enterprise compliance (Red Hat Hardened Images) |

## Internal notes that aren't published

- `FINDINGS.md` and the `O*-report.md` / `*-TASK.md` files are the research log and work notes this repository was
  built from. They contain environment details and aren't published; citations to them record where a fact came from.
- `tests/results/` holds the outputs of offline and live test runs, including test-cluster details. It is excluded
  by `.gitignore`. The test-cluster results are summarized in the docs (`docs/runbook-connected.md`,
  `docs/security-review.md`).
