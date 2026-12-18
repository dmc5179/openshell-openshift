# OpenShell on OpenShift

Deploy [OpenShell](https://github.com/opendatahub-io/openshell) on OpenShift Container Platform 4.22, using Red Hat
components wherever they exist. OpenShell runs AI agents in sandboxes and controls what they can reach: egress by
host, path and binary; syscalls; and credentials and model access, which go through the gateway so the agent never sees
the keys.

**Start here:** [PREREQUISITES.md](PREREQUISITES.md) → [DEPLOY.md](DEPLOY.md).
One `cluster.env` file and a handful of numbered scripts take a prepared cluster to a working gateway, dashboard and
first sandbox in about 30 minutes.

## What you get

| Piece | What it does | Comes from |
|---|---|---|
| OpenShell gateway, supervisor, sandbox runtime | Policy enforcement, credential brokering, sandbox lifecycle API | ODH images today; RHOAI 3.6 images when published |
| OpenShell dashboard | Web UI behind Keycloak sign-in | ODH image + Red Hat Hardened Images oauth2-proxy |
| Red Hat build of Agent Sandbox | Runs the `Sandbox` resources OpenShell creates | Red Hat operator (Technology Preview) |
| OpenShift sandboxed containers (optional) | Kata VM isolation for each sandbox | Red Hat operator (GA) |
| Red Hat build of Keycloak | Sign-in for the CLI and dashboard | Your Keycloak instance |
| OpenShift AI MaaS (optional) | Models for the agents, through the gateway | Red Hat OpenShift AI 3.5+ |

The installer (`installer/`) is vendored, unmodified, from opendatahub-io/openshell `deploy/rhoai`; see
[installer/PROVENANCE.md](installer/PROVENANCE.md).

## Support status

OpenShell is **Developer Preview** in Red Hat OpenShift AI 3.5. The images this repo uses come from the Open Data Hub
community build until the RHOAI 3.6 images publish, so treat this as a preview deployment, not a supported product.
Agent Sandbox is Technology Preview. OpenShift sandboxed containers and Red Hat build of Keycloak are supported
products. Moving from the interim images to RHOAI 3.6 is a reinstall, not an upgrade.

## How the layers fit

1. **OpenShell policy:** each sandbox gets an allowlist enforced by its supervisor. It's the only layer that
   understands request content.
2. **Kubernetes network controls:** a NetworkPolicy for ingress, and an EgressFirewall as a namespace-wide backstop.
3. **Kata (optional):** each sandbox workload runs in its own lightweight VM. The gateway and supervisor stay on the
   normal runtime.

## FIPS in one paragraph

You can install this on a cluster in FIPS mode. The OpenShift platform and OpenShift sandboxed containers (`kata`)
document FIPS support, but the OpenShell components use their own non-validated cryptography (rustls/AWS-LC), and
upstream OpenShell makes no FIPS claim. **Don't describe the deployment as FIPS compliant.**
[docs/fips.md](docs/fips.md) has the full statement and the checks to run.

## Repository map

| Path | What's there |
|---|---|
| `PREREQUISITES.md`, `DEPLOY.md`, `cluster.env.example`, `scripts/` | The quick path: what you need, then the scripted deploy |
| `docs/runbook-connected.md` | The same deploy done by hand, plus day-2 operations (rotation, upgrades, restarts) |
| `docs/runbook-airgapped.md`, `mirror/` | Disconnected clusters: mirroring, IDMS, offline installer bundle |
| `docs/runbook-kata-aws.md`, `kata/` | Kata isolation, including AWS without bare metal |
| `gitops/` | Draft OpenShift GitOps Applications and base Kustomize resources |
| `docs/gitops.md` | Draft GitOps ordering, secrets, first-sync procedure and live-test checklist |
| `docs/teardown.md` | Complete removal, including what `helm uninstall` leaves behind |
| `docs/decommission-workload.md` | Retire one workload (sandboxes, providers, profiles) and keep the gateway (draft) |
| `docs/bring-your-own-agent.md`, `network/openshell-policy-full-example.yaml` | Run your own agent image with a least-privilege policy (draft) |
| `docs/reference/openshell-version-issues.md` | Which settings, workarounds and known bugs apply to which OpenShell release |
| `docs/fips.md` | FIPS statement and evidence |
| `keycloak/`, `providers/`, `network/`, `config/` | The pieces the scripts use: Keycloak clients, MaaS provider, network policies, installer configs |
| `operators/` | Manifests for installing the operators, if your cluster doesn't have them yet |
| `validate/` | `validate.py`: post-install checks and leftover detection |
| `docs/reference/` | Design decisions, security review, live test results and sources, for readers who want the evidence |

## License

Apache License 2.0 ([LICENSE](LICENSE)). `installer/` keeps its upstream Apache-2.0 license
([installer/LICENSE](installer/LICENSE)).
