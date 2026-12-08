# Images and charts to mirror (OpenShell on OpenShift, 4.22)

Everything the install pulls from the internet, with digests. Digests were
resolved on 2026-12-07 (`skopeo inspect --no-tags` for tags that needed
resolving; the rest are pinned by digest in the source file and were verified
against the registry). `file:line` references are relative to
`src/odh-openshell/deploy/rhoai/` unless marked otherwise.

## 1. OpenShell install images (`additionalImages` in imageset-config.yaml)

| Image (repository) | Tag | Digest (sha256) | Source registry | Red Hat? | Needed for | Referenced at |
|---|---|---|---|---|---|---|
| opendatahub/odh-openshell-gateway | v0.1.7-rhaiv.0 | `sha256:8f7f886d53ad7d7a8338c4892662f160314f274d26fd7fddfe998a931535403f` | quay.io | no | interim | config-examples/config.example-odh-postgresql-keycloak.json:15 |
| opendatahub/odh-openshell-supervisor | v0.1.7-rhaiv.0 | `sha256:ad503ffb861a658243405957c2d629d06dae505f3370e43ac35176125d8a1326` | quay.io | no | interim | config.example-odh-postgresql-keycloak.json:20 |
| opendatahub/odh-openshell-sandbox | v0.1.7-rhaiv.0 | `sha256:8e63d230ea4950d9b0be9e173b400c9b11f9a898bea16bc1085c52a041601e7c` | quay.io | no | interim | config.example-odh-postgresql-keycloak.json:25 (same image again at :29 as `sandbox`) |
| opendatahub/odh-openshell-dashboard | (digest-pinned, ODH build tagged by commit) | `sha256:cfb3b592c5909c7c1a5d5622f98a20bf8c503554d53b3441abb189140254450b` | quay.io | no | interim | config.example-odh-postgresql-keycloak.json:41 (digest in file; verified linux/amd64) |
| hi/postgresql (PostgreSQL 18.4) | (digest-pinned) | `sha256:67599d73c3dae0e8685c2f9ba31c11028477816bbc254cf862543cfb11c2dc3f` | registry.access.redhat.com | yes | interim + RHOAI 3.6 (documented dev database) | README.md:174 |
| rhoai/odh-openshell-gateway-rhel9 | (digest-pinned, from release) | `sha256:047f6737c921fc5f8c38140af9dd052d9c494c295eca52f91bd7f5c2cba0f079` | registry.redhat.io | yes | RHOAI 3.6 (commented in config) | config.example-rhoai-3.6-postgresql-keycloak.json:15 |
| rhoai/odh-openshell-supervisor-rhel9 | (digest-pinned) | `sha256:74730d0078db3eb39ba7b88e027100d49fa09018a8c048b85e07dcdde8cb579e` | registry.redhat.io | yes | RHOAI 3.6 | config.example-rhoai-3.6-postgresql-keycloak.json:20 |
| rhoai/odh-openshell-sandbox-rhel9 | (digest-pinned) | `sha256:f3edb7c938d7fdacc05ae40dd83656d6b737304aa3c29a55157bfad5719d8595` | registry.redhat.io | yes | RHOAI 3.6 | config.example-rhoai-3.6-postgresql-keycloak.json:25 (again at :29) |
| rhoai/odh-openshell-dashboard-rhel9 | (digest-pinned) | `sha256:b1c4ae0e112ae974a7e61f62c7a5f6ed806585dec584e5289157d3c10ac12aa7` | registry.redhat.io | yes | RHOAI 3.6 | config.example-rhoai-3.6-postgresql-keycloak.json:41 |
| hi/oauth2-proxy (oauth2-proxy 7.15.6) | (digest-pinned; repo has no version tags) | `sha256:fa4516e1c5bf6be0a7fc5291adc536e867951deee3449422a8bcfdef173c8edf` | registry.access.redhat.com | yes | RHOAI 3.6 | config.example-rhoai-3.6-postgresql-keycloak.json:46 |

The four `rhoai/odh-openshell-*-rhel9` images are relatedImages of
`rhods-operator.3.6.0` (config-examples/README.md:159), so they also arrive
automatically when the customer mirrors the full RHOAI 3.6 operator; the
commented entries only matter for an OpenShell install without the full RHOAI
operator.

## 2. Charts (OCI artifacts, copied by mirror-charts.sh)

oc-mirror v2 cannot mirror them: the `mirror.openshift.io/v2alpha1`
ImageSetConfiguration has no `helm:` section (oc-mirror v2 rejects the field
as unknown during config validation).

| Chart | Version | OCI digest (sha256) | Source registry | Red Hat? | Needed for | Referenced at |
|---|---|---|---|---|---|---|
| ghcr.io/nvidia/openshell/helm-chart | 0.1.7 | `sha256:3e5998c749390a6be3a4f553e52e488b6f692e19be7b8bf681a26285d1e18901` | ghcr.io | no | interim | config.example-odh-postgresql-keycloak.json:4-5 |
| ghcr.io/nvidia/openshell/helm-chart | 0.1.3 | `sha256:44ec11bbf264fde0b65c804c856113a4dd322731a8b3803315724357855a434b` | ghcr.io | no | RHOAI 3.6 | config.example-rhoai-3.6-postgresql-keycloak.json:4-5 |
| quay.io/ai-openshell/charts/console | 0.1.5 | `sha256:846dcc5faf4845629e594785f3fe1b7b1242f20a88bd080d41efcc7668eba63e` | quay.io | no | both | config.example-odh-postgresql-keycloak.json:34-35 and config.example-rhoai-3.6-postgresql-keycloak.json:34-35 |

Digests are the OCI manifest digests (`helm pull` output, cross-checked with
`skopeo inspect --raw | sha256sum`). The pulled `.tgz` files (in `repo/out/charts/`,
git-ignored) hash to `5ce3e63648d1a80f96f748063e44444069667ae9049457b8aded35cdb2a6171a`
(0.1.7), `5a82e27d6cf4089fa16d96c87d9fc0fe62f65fa05341465bc749ba5ab91abb33` (0.1.3),
`a58aaecb5cd811e27be583b691fc550e4bffef99f42b7d08b176b71aa60725e6` (console 0.1.5)
- tgz hashes are layer contents, not the registry digest.

### Chart default images (`helm show values` on the pulled .tgz) - must be overridden or mirrored

| Chart | Default image | Tag source | Covered by |
|---|---|---|---|
| helm-chart 0.1.7 | `ghcr.io/nvidia/openshell/gateway` | tag defaults to appVersion 0.1.7 | installer config `gateway.images.gateway` (digest) |
| helm-chart 0.1.7 | `ghcr.io/nvidia/openshell/sandbox` | 0.1.7 | `gateway.images.sandboxRuntime`/`sandbox` (digest) |
| helm-chart 0.1.7 | `ghcr.io/nvidia/openshell/supervisor` | 0.1.7 | `gateway.images.supervisor` (digest) |
| helm-chart 0.1.7 | `nvcr.io/nvidia/base/ubuntu` (default sandbox `--from` image) | tag 24.04 | NOT digest-pinnable as shipped: override the sandbox image values to a digest-pinned mirror copy, or mirror it - flag for O5/O7 |
| helm-chart 0.1.3 | same four with appVersion 0.1.3 | as above | as above |
| console 0.1.5 | `quay.io/ai-openshell/console` | tag defaults to appVersion 0.1.5 | installer config `dashboard.images.dashboard` (digest) |
| console 0.1.5 | `docker.io/oauth2-proxy/oauth2-proxy` | tag v7.15.2 | NOT rewritable by IDMS (tag): RHOAI config overrides it with `hi/oauth2-proxy` by digest; the interim ODH config does not - gap flagged below |

## 3. Operator images (mirrored automatically by the `operators:` block)

The operators block of `imageset-config.yaml` mirrors the catalog, the
selected bundles, and every bundle relatedImage, so none of these are listed
in `additionalImages`. All are Red Hat images from `registry.redhat.io`;
digests below are from the rendered v4.22 catalog (`olm.bundle` relatedImages,
`/tmp/o1-index.json`), which matches what the oc-mirror dry run resolved
(29 images, `repo/mirror/dry-run.txt`).

Catalog: `registry.redhat.io/redhat/redhat-operator-index:v4.22`
@ `sha256:59d3c5cccd651235b044c7ab3d92fcca8ba5290c094d8ebe7c4fdadf3b811d9f`.

### sandboxed-containers-operator.v1.13.1 (channel `stable`; Kata + kata-remote peer pods)

| Related image name | Digest (sha256) |
|---|---|
| (bundle) osc-operator-bundle | `sha256:d6d6e5b7696bfe764abfa1ed2d9229597ae1d1c52c19aa015fd325d028684d2e` |
| (operator) osc-rhel9-operator | `sha256:5805a0ec3fce8903af6ff43457072aecd38ef67e19c1719c049244bcbf32a3f5` |
| caa (cloud API adaptor) osc-cloud-api-adaptor-rhel9 | `sha256:7523fc2133233196f8fcbbe7c96d44c24ec4d3d60b40a0c306da4240e5997e4c` |
| peerpods-webhook osc-cloud-api-adaptor-webhook-rhel9 | `sha256:ca897a4689f3ac66fa2e4ce440e3f080ae283565ed52d9082f9b5194bf36c4d9` |
| podvm-oci (peer-pod VM image) osc-dm-verity-image | `sha256:cd0bbdc464dfe0060b33a07474f30ed093a6efc839ba910a44915ef9f55b195b` |
| podvm-builder osc-podvm-builder-rhel9 | `sha256:a4f12990522eb37056afe0329cec4c42edcdd1d569fb54a497d5727424d78d91` |
| podvm-payload osc-podvm-payload-rhel9 | `sha256:8c13e3816ae9e11b0029920d22c5f312b856c5f43fc927b937934c93aaaa6780` |
| kata-monitor osc-monitor-rhel9 | `sha256:7b9adb111b0277f41222b409fc8815b2d075ce945401741ea6e0670dfa8ec5a1` |
| must-gather osc-must-gather-rhel9 | `sha256:1c37ef009bf983e9b74b240844332d16f09bf3b9d6685883df1ac7c5262a40a1` |
| storage-helper osc-storage-helper | `sha256:c65fb8f12888705d4989d6b8f0e4e3f144224b43f72b609d5f496e77b3b73917` |

Peer pods (kata-remote) note: the peer-pod VM image (`podvm-oci`,
osc-dm-verity-image), the `podvm-builder` and the `podvm-payload` are all in
the bundle's relatedImages above, so mirroring the operator covers them. On
AWS-style peer-pod installs the cloud-api-adaptor (`caa`) and webhook images
are the active components; on bare metal (`kata`) they are present but unused.
Per-user custom peer-pod VM images built FROM `podvm-builder` are not covered
- mirror them separately and reference by digest (installer README,
"Disconnected clusters").

### sandboxed-containers-operator.v1.13.0 (also in the pinned 1.13.x range)

| Related image name | Digest (sha256) |
|---|---|
| (bundle) osc-operator-bundle | `sha256:5481302afde8a317f70036258612aebb6222fb9d6f5aa398126d3d247dd34d62` |
| (operator) osc-rhel9-operator | `sha256:d57199ede3a56a51393caf5df72a96a9896c296e4d71f4ee1c86ec7e69bc3123` |
| caa osc-cloud-api-adaptor-rhel9 | `sha256:07c42ec5b059d3af7face3bd7306e7a71322d6f00240be82285bb303f30c13b1` |
| peerpods-webhook osc-cloud-api-adaptor-webhook-rhel9 | `sha256:706295cfa2ae389edcebb5de9494c929f4da1e06f9e44a0d266cba94ab0f1a0f` |
| podvm-oci osc-dm-verity-image | `sha256:00c40a8dc40702a2016c3c43fa843b96b7979c756637a8760901871a3b12369d` |
| podvm-builder osc-podvm-builder-rhel9 | `sha256:e2068d1f0aade0aaaa5689cc118be2a3619a32523629e259f97f84776422c16f` |
| podvm-payload osc-podvm-payload-rhel9 | `sha256:1b4762b4b8aa28a8ce4de28f64a72aafc0f0c75a5ccec805177ec840593ccc64` |
| kata-monitor osc-monitor-rhel9 | `sha256:2a69854ef50aec3cb1e7ee1e7de9bc698c6c2f52fd87c57e57c5a4c3198904a5` |
| must-gather osc-must-gather-rhel9 | `sha256:6463e9ffad314cff44652b2be8d93aba8bd6cd14b2ae1b312ea2c86137a6da20` |
| storage-helper osc-storage-helper | `sha256:aaa17f717c5da54eaadc2f4c5a9ba98ee4e7879b963675601d2f78abcd733489` |

### agent-sandbox-operator.v0.9.0 (channel `preview-0.9`)

| Related image name | Digest (sha256) |
|---|---|
| (bundle) agent-sandbox-operator-bundle | `sha256:01f8fbf2cda6e5cbac5c53f9037a8142a1139000f947627404d4c95ee2a2fe2d` |
| (operator) agent-sandbox-rhel9-operator | `sha256:554102df4c721bd27be7129c910c206ed1329be14df68906a588959b0e7d9309` |
| agent-sandbox-router | `sha256:d7d745b9ad8143282a1356d13a9b351faf6aa1955ee6b02f100fc282dbbd91d3` |

## 4. Disconnected-readiness CI check (upstream repo)

`src/odh-openshell/.github/workflows/disconnected-readiness.yml`
("Disconnected Readiness") runs on PRs to main/master. Its single job is an
external reusable workflow call, not a local check:

- called workflow:
  `opendatahub-io/disconnected-readiness-scorer/.github/workflows/disconnected-readiness-check.yml@v1`
- inputs: `rules: ""` (empty = the scorer's default ruleset)

So upstream scores a PR's disconnected-readiness against its mirror
declared somewhere the scorer can read (not fetched, per task instructions);
it does not validate our `imageset-config.yaml`. O8's equivalent check here
is the oc-mirror dry run in `dry-run.txt`.

## 5. Known gaps / open items

- Interim oauth2-proxy: the console chart's default
  `docker.io/oauth2-proxy/oauth2-proxy:v7.15.2` is tag-pinned and the interim
  ODH example config does not override `dashboard.images.authProxy`, so an
  interim disconnected install would pull that tag un-rewritten. Recommend
  setting `authProxy` to the `hi/oauth2-proxy` digest from section 1 in the
  interim config too (and uncommenting that image in imageset-config.yaml
  until the RHOAI 3.6 switch) - decision for O5/O7.
- Default sandbox image `nvcr.io/nvidia/base/ubuntu:24.04` (tag): same
  treatment - override or mirror by digest before the first
  `openshell sandbox create --from` on the disconnected cluster.
