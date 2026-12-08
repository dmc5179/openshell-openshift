# Runbook — air-gapped install of OpenShell on OpenShift (delta from connected)

This file is the **delta** from `docs/runbook-connected.md`; perform every step there too,
with the substitutions below. The cluster never reaches the internet, and the installer
host can be offline as well: Python dependencies, the CLI and the charts are bundled on
the connected side (DESIGN.md:78-79).

**Testing status: UNTESTED.** No air-gapped install has been run live; the air-gap live
test is L-T24 and has not been executed (`../O15-TASK.md:47`; live work so far covered
only read-only and connected-side checks, `../FINDINGS.md` section 12). Every command
below mirrors a repo script's documented behavior; treat deviations as findings for L-T24.

---

## A1. Mirror the images (oc-mirror v2)

On a connected mirror host, run oc-mirror with the repo's ImageSetConfiguration, then
apply the generated cluster resources:

```shell
oc-mirror --v2 --config mirror/imageset-config.yaml \
  file:///var/oc-mirror/workspace docker://<mirror-host>:<port>
```

Source: mirror/imageset-config.yaml:16-18. The set covers the OSC and Agent Sandbox
operator packages from the v4.22 Red Hat catalog (mirror/imageset-config.yaml:39-50), the
pinned OpenShell and oauth2-proxy images, and any additional sandbox workload images.
Note the scope boundary: **oc-mirror v2 cannot mirror Helm charts** — its config API has
no `helm:` section (rejected as unknown) — charts are copied separately in A2
(mirror/imageset-config.yaml:4-8).

**Check (untested):** the dry-run mapping under `mirror/dry-run.txt:1-2` records the
expected destination layout (oc-mirror 4.22 plugin); verify the pushed repositories match
before applying the IDMS.

## A2. Mirror the Helm charts

```shell
MIRROR=<mirror-host>:<port> AUTHFILE=/path/to/pull-secret ./mirror/mirror-charts.sh
```

Copies `helm-chart 0.1.7`, `helm-chart 0.1.3` and `console 0.1.5` to
`${MIRROR}/openshell-charts/` with `skopeo copy --all` and verifies each copy against the
digest recorded at pull time (mirror/mirror-charts.sh:22-24, mirror/mirror-charts.sh:36-40;
digests in mirror/images.md).

**Check (untested):** `skopeo inspect --raw oci://<mirror>/openshell-charts/helm-chart`
matches the recorded digest (mirror/mirror-charts.sh:10-13).

## A3. Apply the IDMS and wait for rollout

```shell
oc apply -f mirror/idms.yaml
```

Every entry sets `mirrorSourcePolicy: NeverContactSource` — after the first successful
mirror the cluster must never try the internet for these repositories
(mirror/idms.yaml:11-15, e.g. mirror/idms.yaml:30). The cluster pull secret must contain
mirror credentials, and the Machine Config Pool rollout must finish before the installer
runs (mirror/idms.yaml:17-19; installer/UPSTREAM-README.md:654-656).

**Check:** `oc get mcp` shows `UPDATED=True` for every pool
(installer/UPSTREAM-README.md:656; mirror/installer-host-bundle.md:139-140).

## A4. Prepare the offline installer host

Build the installer-host bundle on the connected side and ship it with the offline host:

```shell
./mirror/make-installer-host-bundle.sh ./installer-host-bundle
# with tool copies (helm/oc/oc-mirror) and the pinned OpenShell CLI:
HELM_BIN=./helm OC_BIN=./oc OCMIRROR_BIN=./oc-mirror \
  OPENSHELL_CLI_BIN=/usr/local/bin/openshell \
  ./mirror/make-installer-host-bundle.sh ./installer-host-bundle
```

Sources: mirror/installer-host-bundle.md:21-66 (wheels, SHA256SUMS), :55-66 (tool copies),
:87-110 (CLI pinned at v0.1.7, built on the connected host only). On the offline host:
`sha256sum --check SHA256SUMS`, then install PyYAML offline (`pip install --no-index
--find-links ./wheels` or `uv pip install --offline --no-index --find-links ./wheels`) and
run the installer from the bundle (mirror/installer-host-bundle.md:112-131).

**Check (untested):** the SHA256SUMS check passes and `install.py --config config.json
--check` renders from the mirrored chart references (mirror/installer-host-bundle.md:114-131).

## A5. Point the installer at the mirror

- **Chart references (required for real installs):** set `gateway.chart` and
  `dashboard.chart` in the private config copy to the mirrored OCI URLs
  (`oci://<mirror>/openshell-charts/helm-chart`, `oci://<mirror>/openshell-charts/console`);
  run `helm registry login <mirror>` first if the mirror requires auth — helm stores
  registry credentials per machine, so the copying machine's login does not apply
  (mirror/installer-host-bundle.md:133-137; installer/UPSTREAM-README.md:667-686).
- **Chart directory flags (offline `--check` only):** `--gateway-chart-directory` and
  `--dashboard-chart-directory` let `--check` render from unpacked local charts; the
  installer refuses them for a real install ("Local source charts are only supported with
  --check; install versioned OCI artifacts") (installer/install.py:1488-1496,
  installer/install.py:1507-1511). Unpack from `out/charts/*.tgz` for the check.
- **Digest pinning (requirement, SR-06):** every image must be pinned by digest — IDMS
  rules rewrite digest references only, and a tag-only image is either not rewritten on a
  disconnected cluster (fails closed) or, on a connected install, pulls a mutable tag
  (docs/security-review.md:147; config/README.md:18-31; installer/UPSTREAM-README.md:612-614).
  The checked-in configs already pin everything by digest (config/README.md:41-45); confirm
  preflight prints no unpinned-image warning (docs/security-review.md:250-251).

**Check (untested for the mirrored path):** `--preflight` passes against the offline
cluster with the mirror charts and pinning intact (docs/security-review.md:250-251).

## A6. CLI hygiene: no pipe-to-shell

Do **not** use the post-install `curl … | sh` CLI instruction the installer prints — it
executes whatever GitHub serves at that moment and is a supply-chain risk (SR-13,
docs/security-review.md:154). Use the pinned CLI binary from the offline bundle instead
(`cli/openshell`, checksum recorded in SHA256SUMS; mirror/installer-host-bundle.md:87-110);
it never fetches anything itself (mirror/installer-host-bundle.md:108-110). The CLI
connects via the gateway endpoint env var and the mTLS bundle copied from the
`openshell-client-tls` secret (installer/UPSTREAM-README.md:396-407, FINDINGS.md:274-275).

**Check (untested):** the bundle's `cli/openshell` registers the gateway and
`openshell status` succeeds offline.

## A7. Operators on the air-gapped cluster

The mirrored catalog already contains the two operator packages (A1); install them from
the mirrored catalog with the same Subscription manifests as in the connected runbook
(step 1 of `docs/runbook-connected.md`) — for Agent Sandbox use "All namespaces on the
cluster" with `agent-sandbox-system` as the installed namespace, per the disconnected OLM
guidance the installer README cites (installer/UPSTREAM-README.md:658-665;
mirror/imageset-config.yaml:39-50).

**Check (untested):** both CSVs reach `Succeeded` from the mirrored catalog
(operators/README.md:71-77).

## A8. Untested items (explicit list)

- oc-mirror v2 push and the resulting IDMS path layout against a real mirror registry
  (dry-run evidence only, `mirror/dry-run.txt`).
- `mirror-charts.sh` push/pull round-trip against a real mirror (digest verification
  logic reviewed, not executed; mirror/mirror-charts.sh:10-13).
- The installer-host bundle on a real offline host, including the offline `uv`/venv path
  and the `helm registry login <mirror>` step (mirror/installer-host-bundle.md:112-139).
- The OpenShell CLI from the offline bundle registering against an air-gapped gateway
  (mirror/installer-host-bundle.md:108-110).
- All of the above are the L-T24 scope (`../O15-TASK.md:47`); record results under
  `tests/results/` when run.
