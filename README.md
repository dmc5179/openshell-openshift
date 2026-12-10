# OpenShell on OpenShift (Kata + Agent Sandbox)

This repository packages a **Red Hat-first** deployment of OpenShell — agent policy
(enforced egress, syscall, credential and model-access control for AI agent sandboxes) —
on OpenShift Container Platform 4.22, using Red Hat components wherever they exist:

- **OpenShift sandboxed containers (OSC) 1.13** delivers the Kata isolation runtime
  (`kata` on bare metal, `kata-remote` peer pods in the cloud) — GA.
- **Red Hat build of Agent Sandbox 0.9** (`agents.x-k8s.io/v1beta1`, channel `preview-0.9`)
  provides the Sandbox lifecycle — Technology Preview.
- **OpenShell** itself (gateway, supervisor, sandbox runtime) comes from the
  ODH/RHOAI installer (`deploy/rhoai/install.py`, vendored under `installer/`).
  OpenShell is Developer Preview in RHOAI 3.5; this repo uses the upstream-built ODH
  images (`quay.io/opendatahub/odh-openshell-*`) until the RHOAI 3.6 images
  (`registry.redhat.io/rhoai/odh-openshell-*-rhel9`) publish (DESIGN.md:16, DESIGN.md:36).

Decisions and the full version table are in `DESIGN.md:12-40`.

## Support status per component

| Component | What we pin | Source | Support status today |
|---|---|---|---|
| OpenShift sandboxed containers | 1.13.x, channel `stable`, CSV 1.13.1 | Red Hat operator catalog (operators/README.md:14) | GA |
| Red Hat build of Agent Sandbox | 0.9.0, channel `preview-0.9` | Red Hat operator catalog (operators/README.md:15) | Technology Preview (DESIGN.md:15) |
| OpenShell gateway/supervisor/sandbox — interim | ODH images `v0.1.7-rhaiv.0` + gateway chart 0.1.7, digest-pinned | `quay.io/opendatahub` (mirror/images.md:13-15) | Not a Red Hat support channel: Developer Preview in RHOAI 3.5; upstream ODH images until RHOAI 3.6 publishes (DESIGN.md:16) |
| OpenShell — target | RHOAI 3.6 images + gateway chart 0.1.3 | `registry.redhat.io/rhoai` (DESIGN.md:36) | Not yet published; interim→target switch is a reinstall, not an upgrade (config/README.md:87-96) |
| Installer `install.py` | vendored, unmodified + one listed local change | opendatahub-io/openshell `deploy/rhoai` (installer/PROVENANCE.md:7-11) | Ships with RHOAI 3.6 GA (DESIGN.md:17) |
| Helm charts (gateway, console) | 0.1.7 / 0.1.5 | `oci://ghcr.io/nvidia/openshell/helm-chart`, `oci://quay.io/ai-openshell/charts/console` (DESIGN.md:18) | Upstream; templates only |
| Keycloak | Red Hat build of Keycloak 26.x, customer instance | keycloak/README.md:3-4 | Supported product |
| MaaS (models) | OpenAI-compatible provider profile | providers/README.md:1-7 | Supportability per RHOAI |

## Not from Red Hat

Kept as short as possible per DESIGN.md decision 1 (DESIGN.md:62-64); each entry is
tracked in the tables above and in `mirror/images.md`:

- The two upstream Helm charts (gateway, console) — chart templates only.
- The ODH OpenShell images used until the RHOAI 3.6 images publish.
- The OpenShell CLI binary, built upstream and bundled offline for air-gapped hosts
  (mirror/installer-host-bundle.md:87-96).

## Layering: who enforces what

Three independent layers, each covering what the others cannot (network/README.md:19-59):

1. **OpenShell policy** — per-sandbox L7 allowlist (paths, per-binary rules) enforced by
   the supervisor's egress broker; the only layer that understands request content
   (network/README.md:22-28). This is the OpenShell component.
2. **Agent Sandbox lifecycle** — the `agents.x-k8s.io/v1beta1` Sandbox CRs the OpenShell
   driver creates; the Red Hat build of Agent Sandbox controller reconciles them
   (operators/README.md:112-123).
3. **Kata isolation** — the pod-VM boundary under the `kata`/`kata-remote` RuntimeClass
   the sandbox pod runs on (kata/README.md:96-105); only workload pods get the VM
   boundary, the supervisor and gateway keep running under runc (kata/README.md:170-179).

Network controls split the same way: OpenShell policy (layer 1), NetworkPolicy for
ingress, EgressFirewall as the namespace backstop (network/README.md:29-36).

## Directory map

| Path | Contents |
|---|---|
| `DESIGN.md` | Decisions and version table |
| `installer/` | Vendored `install.py` + `verify.py`, provenance, config examples (installer/UPSTREAM-README.md:1-16, installer/PROVENANCE.md:1-11) |
| `operators/` | OSC + Agent Sandbox namespaces, OperatorGroups, Subscriptions, KataConfigs (operators/README.md:24-50) |
| `kata/` | Our RuntimeClass manifests and the kata/kata-remote decision record (kata/README.md:23-29) |
| `keycloak/` | Realm import CR and idempotent client configuration script (keycloak/README.md:6-11) |
| `providers/` | MaaS provider profile and token handling (providers/README.md:9-15) |
| `network/` | EgressFirewall, gateway-ingress NetworkPolicy, OpenShell policy example (network/README.md:7-14) |
| `config/` | Installer configs (interim ODH / RHOAI 3.6), values overlays, ingress-CA helper (config/README.md:3-16) |
| `mirror/` | ImageSetConfiguration, IDMS, chart mirroring, installer-host bundle (mirror/imageset-config.yaml:1-18) |
| `validate/` | `validate.py` post-install checks (validate/README.md:1-14) |
| `docs/` | This README's companions: FIPS statement, security review, runbooks, teardown |

## FIPS statement (summary)

This deployment can be installed on a cluster installed in FIPS mode, but the OpenShell
components themselves are outside FIPS coverage — the exact wording below is copied from
`docs/fips.md` section 3 (docs/fips.md:128-146), which holds the full statement, the
binary-level evidence and the checks to run on a FIPS cluster (docs/fips.md:160-231):

> This deployment can be installed on an OpenShift Container Platform 4.22
> cluster that was installed in FIPS mode (`fips: true`). On such a cluster,
> Red Hat documents FIPS support for the node operating system and platform
> cryptography, and for OpenShift sandboxed containers with the `kata` runtime
> class (not `kata-remote`). The OpenShell gateway, supervisor and sandbox
> runtime carry their own statically linked rustls/AWS-LC cryptography, which
> is not a FIPS-validated module; upstream OpenShell states that it does not
> assert deployment FIPS compliance. This repository therefore makes no FIPS
> claim for the OpenShell components, and the overall deployment should not be
> described as FIPS compliant. Red Hat build of Keycloak documents FIPS support
> when run in its FIPS configuration. Red Hat Hardened Images offer FIPS
> variants; this repository has not yet confirmed that the pinned oauth2-proxy
> and PostgreSQL digests are FIPS variants. Customers with FIPS requirements
> should assess the OpenShell components as outside FIPS coverage.

## Runbooks

- **Connected install:** `docs/runbook-connected.md` — operators, Kata, OIDC, network,
  ingress CA, installer, MaaS, validation, day-2.
- **Air-gapped install (delta):** `docs/runbook-airgapped.md` — mirroring, IDMS,
  installer-host bundle; not yet exercised live.
- **Teardown:** `docs/teardown.md` — full removal including the objects `helm uninstall`
  leaves behind.
- **Live test results:** `docs/live-test-results.md` — what was verified on a shared
  OpenShift 4.22 test cluster and what was not.
- Companion references: `docs/fips.md`, `docs/security-review.md` (SR-01..SR-19, teardown
  list at docs/security-review.md:172-198).

## Authoring note

All procedures were written offline against the repo's own files; every step cites its
source as `file:line`. The live cluster blocks (air-gap test L-T24 among them) are tracked
in `../FINDINGS.md` sections 10-15.

## License and sources

Apache License 2.0 (`LICENSE`). `installer/` is vendored from opendatahub-io/openshell under its own Apache-2.0
license (`installer/LICENSE`, `installer/PROVENANCE.md`). [`docs/SOURCES.md`](docs/SOURCES.md) explains the source
checkouts, documentation extracts and internal notes that the `file:line` citations refer to.
