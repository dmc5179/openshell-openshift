# Installer-host bundle (air-gapped install host)

How to prepare an offline host that runs the OpenShell installer
(`install.py` from `deploy/rhoai`, vendored under `installer/`).
Everything the host needs is either in this bundle, already in the mirror
registry (images via `imageset-config.yaml`, charts via `mirror-charts.sh`),
or fetched from Red Hat's download mirrors on a connected machine first.

The host never needs the internet. It needs:

| What | Where from | Bundled here? |
|---|---|---|
| CPython 3.12 | RHEL AppStream (`dnf install python3.12`) or a copied uv-managed Python | no |
| PyYAML 6.0.3 | wheels in this bundle | yes (`wheels/`) |
| `helm` (>= 3.14, OCI support) | Red Hat mirrors (below) | optional (`tools/`) |
| `oc` | Red Hat mirrors (below) | optional (`tools/`) |
| `oc-mirror` v2 plugin | Red Hat mirrors (below) | optional (`tools/`) |
| OpenShell CLI `v0.1.7` | pinned upstream installer on a connected host (below) | optional (`cli/`) |
| installer config + client secret + DB URI | prepared locally, per the installer README | no (never commit secrets) |

## 1. Build the bundle (connected side)

```shell
./make-installer-host-bundle.sh ./installer-host-bundle
```

The script downloads the wheels with `pip download --require-hashes -r
requirements-pyyaml.txt` (hash-pinned requirement shown below), so a
compromised PyPI mirror or CDN on the curation host cannot substitute a
backdoored wheel and get it checksum-anchored into the bundle (security
review SR-12). The digests are pinned inside the script and were measured at
curation time (2026-12-07, `--python-version 3.12`):

- `pyyaml-6.0.3-cp312-cp312-manylinux2014_x86_64.manylinux_2_17_x86_64.manylinux_2_28_x86_64.whl`
  sha256 `ba1cc08a7ccde2d2ec775841541641e4548226580ab850948cbfda66a1befcdc`
- `pyyaml-6.0.3-cp312-cp312-manylinux2014_aarch64.manylinux_2_17_aarch64.manylinux_2_28_aarch64.whl`
  sha256 `9149cad251584d5fb4981be1ecde53a1ca46c891a79788c0df828d2f166bda28`

(`--only-binary=:all:` so the offline host never needs a compiler; both
architectures so one bundle serves x86_64 and arm64 installer hosts. The pin
is the installer's own: `deploy/rhoai/install.py:6`,
`# dependencies = ["PyYAML==6.0.3"]`.) The script refuses to run if the
digests in it are placeholders or empty — re-measure on a trusted host and
update both the script and this file if the PyYAML pin ever moves. It also
writes `SHA256SUMS`, which the offline host should verify before use:

```shell
sha256sum --check SHA256SUMS
```

`SHA256SUMS` is still recorded after the download (it covers the whole
bundle, including the optional tool copies), so it is an integrity manifest,
not a trust anchor; the wheels' trust anchor is the pinned digests above,
enforced by `--require-hashes` at download time and available again at
install time via `requirements-pyyaml.txt`:

```shell
.venv/bin/pip install --no-index --find-links ./wheels \
  --require-hashes -r requirements-pyyaml.txt
```

To also include tool copies, pass their paths:

```shell
HELM_BIN=./helm OC_BIN=./oc OCMIRROR_BIN=./oc-mirror \
  OPENSHELL_CLI_BIN=/usr/local/bin/openshell \
  ./make-installer-host-bundle.sh ./installer-host-bundle
```

Copy the vendored installer (`installer/install.py`, `installer/verify.py`,
plus your `config.json`, client-secret file and DB-URI file) into the bundle
by hand; secrets stay out of this repository (docs/reference/design.md decision 7).

## 2. helm, oc, oc-mirror from the Red Hat mirrors (document only)

Not downloaded by the script. On a connected machine, fetch:

- `oc` and the `oc-mirror` plugin v2 for RHEL: from
  [https://console.redhat.com/openshift/downloads](https://console.redhat.com/openshift/downloads)
  (customer entitlement; `oc-mirror` is also shipped as an RPM in the
  RHEL 9 repos for 4.17+ plugins), or
  [https://mirror.openshift.com/pub/openshift-v4/clients/ocp/](https://mirror.openshift.com/pub/openshift-v4/clients/ocp/)
  for the lab/connected stand-in. Use the 4.22 builds so the v2 plugin
  matches the cluster release.
- `helm` 3.x: [https://mirror.openshift.com/pub/openshift-v4/clients/helm/](https://mirror.openshift.com/pub/openshift-v4/clients/helm/)
  (same location Red Hat's own disconnected docs point at), or the `helm`
  RPM from the customer's subscribed RHEL media.

Copy the binaries into `tools/` (or anywhere on `PATH`) and verify the
`oc-mirror` version matches what the dry run used:
`oc-mirror version` → 4.22 plugin. Air-gap rule: the installer host runs
`oc-mirror` only against the mirror registry, never the internet.

## 3. OpenShell CLI (document only, not downloaded here)

The CLI is installed by the pinned upstream script from agent-ops,
[`scripts/install-openshell-cli.sh`](https://github.com/opendatahub-io/agent-ops/blob/main/scripts/install-openshell-cli.sh), which pins:

- `OPENSHELL_VERSION="v0.1.7"`
- `INSTALLER_COMMIT="5d25211b25a8fc887e8d5c606d57d6ab22f1d76c"`
- installer URL `https://raw.githubusercontent.com/NVIDIA/OpenShell/<commit>/install.sh`,
  with a SHA-256 pin of that installer

The install path needs internet, so run it on the
connected build host only, then copy the resulting `openshell` binary into
the bundle:

```shell
# connected host:
./install-openshell-cli.sh        # verifies the pinned installer checksum
OPENSHELL_CLI_BIN="$(command -v openshell)" \
  ./make-installer-host-bundle.sh ./installer-host-bundle
```

The offline host then uses `cli/openshell` against the gateway service
route; it never fetches anything itself. Record the binary's checksum in the
bundle's `SHA256SUMS` (the script does this for you when copying).

## 4. On the offline installer host

```shell
sha256sum --check SHA256SUMS

# Python 3.12 + PyYAML 6.0.3 from the bundle, two equivalent options:

# (a) plain python3.12 with the wheel (hash-pinned, see requirements-pyyaml.txt):
python3.12 -m venv .venv
.venv/bin/pip install --no-index --find-links ./wheels \
  --require-hashes -r requirements-pyyaml.txt
.venv/bin/python install.py --config config.json ...

# (b) uv, fully offline (needs a local CPython 3.12; on RHEL the AppStream
#     python3.12 package provides it, or copy a uv-managed Python by running
#     `uv python install 3.12` on the connected side and copying
#     `uv python dir`):
uv venv --python 3.12 .venv
uv pip install --offline --no-index --find-links ./wheels PyYAML==6.0.3
.venv/bin/python install.py --config config.json ...
```

Charts are pulled by the installer from the mirror registry
(`gateway.chart: oci://<mirror>/openshell-charts/helm-chart`,
`dashboard.chart: oci://<mirror>/openshell-charts/console`, as pushed by
`mirror-charts.sh`); run `helm registry login <mirror>` first if
the mirror requires auth (installer README, "OpenShell Charts").

Finally, wait for the IDMS to roll out (`oc get mcp` → `UPDATED=True` for
every pool) before running the installer.
