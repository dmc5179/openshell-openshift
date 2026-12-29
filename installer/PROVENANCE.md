# PROVENANCE — vendored RHOAI installer

Vendored per docs/reference/design.md decisions 2 (use the installer, don't fork it) and 7 (no secrets in files).
Files are byte-identical copies of the upstream source; any future local change must be listed in
"Local changes" below.

- **Source repo:** https://github.com/opendatahub-io/openshell
- **Commit:** `3b1c291d54a91ed1a7af5a9fc30fe3422261ce06` (2026-12-22)
- **Source path:** `deploy/rhoai/` (LICENSE from repo root)
- **Date copied:** 2026-12-28
- **License:** Apache-2.0 (see `LICENSE`)

This is the installer snapshot named by the RHOAI 3.6 restricted-network documentation,
"Prepare OpenShell artifacts for a restricted network."

## Copied files (sha256)

| sha256 | file |
|---|---|
| `902c1da2b103e927b7317e67c2a53b83f7c225b83b28aa558d39d0bca6c5c730` | install.py |
| `a2e9ee07eba621f7e18da009ebb5acbd5a37d6a366edeae93af21748e4d31930` | verify.py |
| `1cf0ebca05b8bdcdd6867bcc616fb16fbcb138b3058e23f3fc6794ffc0c5a20f` | test_install.py |
| `5f8119e45b6d4d7fdaafb193edda8362369cdf5cdb00faedfdff20a70f9f714c` | test_verify.py |
| `7cdfe4f194f9f2019ab29a965f5248487549ca6d2c806a02a11e0d83e8fe2539` | agent_telemetry.py |
| `85f7d2430ce01b77e069464ffa68063f7a2abdade52bfe7f7b7ff161bfe98ab9` | keycloak-dev-guide.md |
| `7de77936a6af6bf57b0df6177144ff97dadb6bf43859bcedf6c5bcdde47f3f9a` | keycloak-dev-guide-create-openshell-clients.sh |
| `d3d7bced5c5c67a674cf3b074c2d9eb720ff6f62fd281c76010a39128b91f8c7` | UPSTREAM-README.md |
| `d07c0367e2861e7fe70fa1b679f879f4fa2f9138ade4457d44ecf8b2e135bb45` | LICENSE |
| `d4572c64a1ae84e9b4fb34163146bf26cb3d2f855f70469e726fa66354a46a3f` | config-examples/config.example-odh-postgresql-keycloak.json |
| `b02e94ecc111e5175899a78758382870f5db9a4b17bed627c820239d44027856` | config-examples/config.example-odh-sqlite.json |
| `7ea09dc29ac0bf792ead9c6fe652b6fa3bf6d5177c683a40be9bfaa0a90a97aa` | config-examples/config.example-odh-sqlite-keycloak.json |
| `045e975405210e376cb92963079b09e789ed8d2cdfa757ad63b418c436c8ef46` | config-examples/config.example-rhoai-3.6-postgresql.json |
| `c51b4a23ab68f16ec46f5a6e05a04d2ed8335af6c2ea52487f5c9c45699ce2fe` | config-examples/config.example-rhoai-3.6-postgresql-keycloak.json |
| `82e044f5172d068d3d1fa80be8ce97fe2cada624bdde8a4060bb88eb0b41d267` | config-examples/config.example-sqlite.json |
| `02e5eaea1e8b285f0c742bb06450224198c94d734e1f2acf7e7fb5b18fcf6129` | config-examples/dashboard-values.example.yaml |
| `bd8920a7296557345a4a2adfc1484496c274d885989ce0c49a5c4ca0b3ec124e` | config-examples/gateway-values.example.yaml |
| `2508fbd7c524e4e69ed16c038a889d61f39f91f71fb11894a0acc0cd467a5055` | config-examples/README.md |

Notes on names and layout:

- Upstream `deploy/rhoai/README.md` is copied as `UPSTREAM-README.md` so it does not collide with the
  repo-level README.
- `config-examples/README.md` was copied with its upstream name; it documents the config examples and
  is referenced from `UPSTREAM-README.md`.
- The tests locate their targets relative to their own file (`Path(__file__).with_name("install.py")`
  in `test_install.py`, `Path(__file__).with_name("verify.py")` in `test_verify.py`, and
  `Path(__file__).with_name("config-examples")` in `test_install.py`), so the directory layout
  of the source path is preserved exactly and no test file needed modification.

## Local changes

Everything else is byte-identical to upstream `3b1c291d54a91ed1a7af5a9fc30fe3422261ce06`
(verified with `cmp`).
Local changes are listed per "How to resync" item 7:

| sha256 | file | Change and reason |
|---|---|---|
| `902c1da2b103e927b7317e67c2a53b83f7c225b83b28aa558d39d0bca6c5c730` | install.py | Allowed and validated `supervisor.network.additionalCaConfigMapName` in `EXTRA_VALUES["gateway"]` (ConfigMap-name check; rejected on gateway charts older than 0.1.7, which silently ignore the value). Reason: option a — supervisors must trust the OpenShift ingress CA when calling MaaS over HTTPS; observed in our testing (OpenShift 4.22, 2026-12). Upstream hash: `fbc40071cfbbe7789ab78590dc25e793ab2344aa4bbfe9aa6738ed1ab6696b91`. |
| `1cf0ebca05b8bdcdd6867bcc616fb16fbcb138b3058e23f3fc6794ffc0c5a20f` | test_install.py | Tests for the new allowlist entry: accepted on chart 0.1.7+, rejected below it (error names 0.1.7), invalid names rejected, other `supervisor.*` keys still rejected. Same reason as install.py. Upstream hash: `de2ec23f067621802d5519f206fa8064fdd64d8079b1e673260eca1802e0611b`. |
| `902c1da2b103e927b7317e67c2a53b83f7c225b83b28aa558d39d0bca6c5c730` | install.py | Installer hardening (2026-12-08, from the security review): (AR-02) `cluster_checks()` (runs from `preflight()` in both `--preflight` and install mode) does a read-only `kubectl get configmap <name> -n <ns>` when `supervisor.network.additionalCaConfigMapName` is set and fails with a pointer to `config/ingress-ca-configmap.sh` when it is missing — the chart mounts it as a non-optional volume, so a missing ConfigMap bricks the gateway Deployment; existence only, no data read. (AR-05) chart-directory mode (`--gateway-chart-directory`/`--dashboard-chart-directory`) now parses `Chart.yaml`'s `version` and requires equality with the config's chart version, so a stale chart directory can no longer silently drop values the configured release supports. (SR-08) every config-relative path (`values_files`, `database.uri_file`, `oidc.client_secret_file`, `oidc.ca_file`) goes through a new `contained_path()` helper that rejects absolute paths and paths resolving outside the config file's directory (`Path.resolve()` + `is_relative_to`), so a third-party config file cannot make the installer read arbitrary local files. (SR-13) the post-install "next steps" no longer print `curl … install.sh | OPENSHELL_VERSION=… sh`; they pin the CLI version (`v<gateway version>`) and point to the offline bundle (`mirror/installer-host-bundle.md`, `cli/`) or the release page with SHA-256 verification, keeping `CLI_INSTALL_URL` only as a documented connected-host fallback run from a saved, checksum-verified file — never piped to a shell. Upstream hash: `fbc40071cfbbe7789ab78590dc25e793ab2344aa4bbfe9aa6738ed1ab6696b91`. |
| `1cf0ebca05b8bdcdd6867bcc616fb16fbcb138b3058e23f3fc6794ffc0c5a20f` | test_install.py | Installer hardening tests (same reason as the install.py row above): missing additional-CA ConfigMap fails `preflight()` read-only / present ConfigMap passes; `Chart.yaml` version mismatch fails chart-directory mode; absolute and `../` escape paths rejected for every config-relative key (`gateway`/`dashboard` `values_files`, `database.uri_file`, `oidc.client_secret_file`, `oidc.ca_file`) plus a positive `config/values/`-style subdirectory case; next-steps text has no `| sh` and pins the CLI. Test fixtures use config-relative `client.txt`, and chart-directory fixtures declare the new upstream configured versions instead of `0.0.0`; the mismatch assertion now derives the expected `0.1.6-rhaiv.3` gateway version from the new upstream fixture. Upstream hash: `de2ec23f067621802d5519f206fa8064fdd64d8079b1e673260eca1802e0611b`. |


Trade-off noted (2026-12-08): the AR-05 check rejects chart directories that declare version `0.0.0`, which is what upstream source-tree charts carry. Upstream supports rendering from those (its original comment: "Source charts carry 0.0.0"). This repo only renders from pinned chart archives (`out/charts/*.tgz`, unpacked), so it isn't affected. If you resync to use source charts, revisit this check.

## Test run

- **Date:** 2026-12-07
- **Environment:** container `openshell-installer-test`, built from `installer/Containerfile.test`
  (`registry.access.redhat.com/ubi9/python-312` + `PyYAML==6.0.3`; network used only for that build).
- **Command:**
  `podman run --rm --network=none -v .../repo/installer:/w:ro,Z openshell-installer-test python -m unittest -v test_install test_verify`
  (run from the repo root with the source mount read-only; no host kubeconfig or credentials mounted).
- **Result:** `Ran 119 tests in 0.588s` — **OK** (0 failures, 0 errors, 0 skipped).
- **Failures:** none — observed in our testing (OpenShift 4.22, 2026-12).
- The read-only mount worked as-is; the tests write only to their own temp dirs, so no rerun with a
  writable copy was needed. One expected stderr warning appears during
  `test_adopt_existing_flag_is_forwarded_to_preflight` ("dashboard chart 0.1.7 did not render
  USER_ROLE='openshell-user'") — that is the installer's own warning under test, not a failure.
- **2026-12-08 (after the local change above):** same container image, same command plus the new
  overlay tests — `Ran 123 tests in 0.600s` — **OK** (0 failures, 0 errors, 0 skipped).
  Observed in our testing (OpenShift 4.22, 2026-12).
- **2026-12-28 (resync to `3b1c291d54a91ed1a7af5a9fc30fe3422261ce06`):** rebuilt
  `openshell-installer-test` from `installer/Containerfile.test`, then ran the same command with
  `KUBECONFIG` unset and `--network=none`; the read-only mount included the newly vendored
  `agent_telemetry.py`. Result: `Ran 191 tests in 0.765s` — **OK** (0 failures, 0 errors, 0
  skipped). Network was allowed only while building the image; no registry credentials or auth
  files were read or mounted.

## How to resync

1. Fetch/clone a newer checkout of https://github.com/opendatahub-io/openshell (e.g. into `../src/`
   alongside the current one) and note the new commit hash and committer date.
2. Diff the trees before copying anything, so changes are reviewed rather than blindly merged:
   `diff -ru --exclude=config-examples <upstream-checkout>/deploy/rhoai repo/installer`
   where `<upstream-checkout>` is the fresh clone of
   https://github.com/opendatahub-io/openshell from step 1
   (ignore the README rename: upstream `README.md` vs local `UPSTREAM-README.md`).
3. Re-copy changed files with `cp`, keeping the `UPSTREAM-README.md` name for upstream `README.md`.
4. If the tests gained new relative-path targets (anything under `Path(__file__).with_name(...)`),
   copy those too; the layout must keep `install.py`, `verify.py`, the test files and
   `config-examples/` as siblings.
5. Recompute hashes and update the table: `sha256sum install.py verify.py test_install.py test_verify.py ...`.
6. Re-run the offline test build/run below and refresh the "Test run" section.
7. List every intentional local change (expected: none) in "Local changes" with a one-line reason.
