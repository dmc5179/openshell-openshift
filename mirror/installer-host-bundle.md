# Installer-host bundle (RHOAI 3.6, air-gapped)

The bundle contains the files needed to run the vendored OpenShell installer
from an offline host. Image mirroring remains a separate oc-mirror v2 step;
never use oc-mirror v1.

| Content | Bundle path |
|---|---|
| Installer snapshot `3b1c291d` | `installer/` |
| PyYAML 6.0.3 CPython 3.12 wheel(s) | `wheels/` |
| Gateway chart 0.1.3 and console chart 0.1.5 | `charts/` |
| RHOAI 3.6 linux/amd64 OpenShell CLI | `cli/openshell` |
| Optional `helm`, `oc`, and oc-mirror v2 | `tools/` |
| Integrity manifest | `SHA256SUMS` |

The resynced `install.py` imports `agent_telemetry.py` from the same
directory. The builder copies both, plus `verify.py`, provenance, and the
upstream README. Do not copy `install.py` alone.

## Build with previously curated local artifacts

This path performs no downloads:

```shell
PYYAML_WHEEL_DIR=/path/to/wheels \
GATEWAY_CHART_ARCHIVE=/path/to/helm-chart-0.1.3.tgz \
DASHBOARD_CHART_ARCHIVE=/path/to/console-0.1.5.tgz \
OPENSHELL_CLI_BIN=/path/to/openshell \
  ./mirror/make-installer-host-bundle.sh ./installer-host-bundle
```

`OPENSHELL_CLI_BIN` is required. The other three local-input variables are
optional: without a wheel directory, the script performs hash-locked,
anonymous downloads from public PyPI; without a chart archive, it performs an
anonymous public `helm pull`. It never downloads the CLI or reads a registry
auth file. Optional tool copies can be added with `HELM_BIN`, `OC_BIN`, and
`OCMIRROR_BIN`.

The builder refuses a nonempty destination to prevent stale files from
surviving a refresh. It verifies curated inputs before copying them and then
creates and checks `SHA256SUMS`.

## Pinned artifact hashes

| Artifact | SHA-256 |
|---|---|
| `pyyaml-6.0.3-cp312-cp312-manylinux2014_x86_64.manylinux_2_17_x86_64.manylinux_2_28_x86_64.whl` | `ba1cc08a7ccde2d2ec775841541641e4548226580ab850948cbfda66a1befcdc` |
| PyYAML 6.0.3 CPython 3.12 aarch64 wheel | `9149cad251584d5fb4981be1ecde53a1ca46c891a79788c0df828d2f166bda28` |
| `helm-chart-0.1.3.tgz` | `5a82e27d6cf4089fa16d96c87d9fc0fe62f65fa05341465bc749ba5ab91abb33` |
| `console-0.1.5.tgz` | `a58aaecb5cd811e27be583b691fc550e4bffef99f42b7d08b176b71aa60725e6` |
| RHOAI 3.6 linux/amd64 `openshell` | `d4ca4f01c47b1bd448c45ec39887dd3ddaff0e480c6ec58c35745d55df79d400` |

The chart hashes are hashes of the `.tgz` archives. The CLI is
`/usr/local/bin/openshell` from the digest-pinned
`odh-openshell-cli-rhel9:v3.6.0` image listed in `images.md`.

RHAI-156851 causes this GA CLI to print `openshell 0.0.0`. Do not reject it
based on `--version`; the builder verifies the expected linux/amd64 SHA-256
and records the copied binary again in `SHA256SUMS`.

## Tools from Red Hat media

On a connected preparation host, obtain OpenShift 4.22 `oc` and the
oc-mirror v2 plugin from the entitled Red Hat downloads or approved mirrored
RHEL media. Obtain Helm 3.14 or later from the corresponding Red Hat media.
Pass their local paths to the builder if the offline installer host does not
already provide them. The script does not fetch these tools.

## Offline host

Verify the transferred bundle before use:

```shell
sha256sum --check SHA256SUMS

python3.12 -m venv .venv
.venv/bin/pip install --no-index --find-links ./wheels \
  --require-hashes -r requirements-pyyaml.txt

.venv/bin/python installer/install.py --config config.json ...
```

Keep `config.json`, the database URI file, and OIDC client secret outside the
public repository. For a real install, point the config at the chart copies in
the mirror registry and authenticate Helm to that registry if required. The
local chart archives support transport and offline `--check`; the installer
requires versioned OCI chart references for a real installation.
