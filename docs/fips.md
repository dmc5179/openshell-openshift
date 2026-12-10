# FIPS statement for OpenShell on OpenShift (draft)

Status: draft, 2026-12-07. Task O11. Method: document read (Red Hat docs from the
local mirror, saved under `docs-fips/` in the workspace root) plus file-level
inspection of the shipped images (`skopeo inspect` for metadata;
`podman create` + `podman cp` to copy `/etc/os-release` and the binaries out;
`readelf -d` and `strings` run on the *copied files* on the host — the binaries
were never executed, and there was no cluster access). Additions dated
2026-12-10 come from read-only probes (oc exec cat/version/list/show and
outbound `openssl s_client`) against a shared OpenShift 4.22 test cluster
installed with `fips: true`, recorded under `tests/results/live-blockB2/`
(§3, §4); no cluster object was read beyond the pods probed, and no writes
were made.

This document states facts with citations. It does **not** claim FIPS
compliance for OpenShell, OpenShift, or any component; where Red Hat's own
statements end, it says "unknown".

## 1. Summary table

| Component | What Red Hat states | Evidence | Our statement (draft) | Observed live (2026-12-10) |
|---|---|---|---|---|
| OpenShift 4.22 nodes (RHCOS/RHEL) | OpenShift Container Platform is designed for FIPS; core components use RHEL cryptographic libraries "submitted to NIST for FIPS 140-2/140-3 Validation" (x86_64, ppc64le, s390x). FIPS must be on from install: `fips: true` in install-config.yaml; "you cannot enable FIPS after you deploy a cluster". Caveat: "TLS FIPS support is not complete but is planned for future OpenShift Container Platform releases." | `docs-fips-ocp-4-22-installation-overview.txt:757-764`, `docs-fips-ocp-4-22-installation-overview.txt:798-812`, `docs-fips-ocp-4-22-installation-overview.txt:827` | FIPS validated per Red Hat for the operating-system/platform crypto on the nodes, on a cluster installed with `fips: true`. The TLS caveat is Red Hat's own; scope unknown to us. | Node kernel FIPS on: `/proc/sys/crypto/fips_enabled` = 1 on the worker hosting the test pods — one kernel fact viewed from four containers (`B-kernel-fips.txt:17-31`). |
| OpenShift router (Ingress, default certificate, edge-terminated Routes) | Same platform statement as the nodes: platform components "call RHEL and RHCOS cryptographic libraries" in FIPS mode; OCP 4.22 adds that "TLS FIPS support is not complete but is planned". | `docs-fips-ocp-4-22-installation-overview.txt:801`, `docs-fips-ocp-4-22-installation-overview.txt:810` | Covered by the platform statement above; Red Hat's own TLS caveat applies. | Router TLS limited to AES-GCM + P-256: `TLS_AES_128_GCM_SHA256` (TLS 1.3) and `ECDHE-RSA-AES128-GCM-SHA256` (TLS 1.2) with group `prime256v1`; ChaCha20, `X25519MLKEM768` and non-ECDHE CBC all refused with alert 40 (`B-tls-probes.txt:132-133, 150-151, 165, 176, 186, 197`) — consistent with FIPS-mode RHEL OpenSSL (Claude's reading, `FINDINGS.md` §22; no verdict drawn from TLS alone). |
| OpenShift Sandboxed Containers (OSC) 1.13 Kata guest | "OpenShift sandboxed containers can be used on FIPS-enabled clusters"; "components, virtual machines (VMs), and VM images are adapted to comply with FIPS". Note: applies **only** to the `kata` runtime class; the peer-pod class `kata-remote` is "not yet fully supported and has not been tested for FIPS compliance". | `docs-fips-osc-1-13-release-notes.txt:31-36` | Kata: FIPS supported per Red Hat. Kata-remote (peer pods, e.g. cloud installs): not claimed by Red Hat. | — (no Kata pod in the live FIPS probes). |
| Agent Sandbox controller (`agent-sandbox-rhel9-operator` 0.9.0) | No FIPS statement found in the sources we checked (OSC docs cover Kata, not the Agent Sandbox operator). | — | Unknown. | — |
| OpenShell gateway (interim ODH image `opendatahub/odh-openshell-gateway` v0.1.7-rhaiv.0) | Red Hat builds it (Konflux, UBI9 toolchain, `ubi-minimal-pqc` base) but publishes no FIPS statement for it. Upstream OpenShell explicitly disclaims deployment FIPS compliance (see §2). Binary inspection: statically linked **aws-lc-rs 0.44.0 + rustls**, no OpenSSL linkage, no FIPS-validated module involved (§2). | `Dockerfile.konflux.gateway:23`, `Dockerfile.konflux.gateway:105-107`, `CRYPTO.md:3-8` | Runs on a FIPS cluster; its own crypto (TLS, hashing, AEAD, signing) is **not** FIPS validated. | Kernel FIPS on in the gateway container (`B-kernel-fips.txt:25-27`); the image's `/etc/crypto-policies/config` reads `FIPS` at run time, but the binary uses no system OpenSSL (`B-userspace.txt:47-57`). Its own TLS negotiates ChaCha20-Poly1305 (TLS 1.3 and 1.2) and the hybrid group `X25519MLKEM768`, and refuses non-ECDHE CBC (`B-tls-probes.txt:23-24, 63-64, 84, 103, 119`) — not restricted to FIPS algorithms, as stated. |
| OpenShell supervisor (interim ODH image) | Same build chain and same disclaimers as the gateway; binary inspection shows the same static aws-lc-rs stack (§2). | `Dockerfile.konflux.supervisor:31`, `Dockerfile.konflux.supervisor:109`, `Cargo.toml:17` | Runs on a FIPS cluster; its own crypto is **not** FIPS validated. | Kernel FIPS on in the supervisor container (`B-kernel-fips.txt:21-23`); its TLS was not probed. |
| OpenShell sandbox runtime (binary copied into agent workloads) | Same workspace crypto selection; built fully static (`-C target-feature=+crt-static`), so it carries its crypto inside the binary — no chance of picking up a FIPS-validated system library from the workload image at runtime. | `Dockerfile.konflux.sandbox:11`, `Dockerfile.konflux.sandbox:106`, `Cargo.toml:17` | Runs on a FIPS cluster; its own crypto is **not** FIPS validated. | The lt13 sandbox workload (UBI 9.9 image) shows the RHEL OpenSSL FIPS provider active and crypto policy `FIPS` (`B-userspace.txt:27-36`), with kernel FIPS on (`B-kernel-fips.txt:17-19`); the static runtime binary's own crypto is unaffected by either. |
| oauth2-proxy (`hi/oauth2-proxy`, Red Hat Hardened Images) | The Red Hat Hardened Images catalog lets you "filter the tags to display only Federal Information Processing Standard (FIPS) variants" — FIPS variants exist as a catalog concept. | `docs-fips-red-hat-hardened-images-overview.txt:79` | FIPS variants are offered in the Hardened Images catalog; whether the digest we pin (`repo/mirror/images.md:22`) is a FIPS variant is **unverified** — check the catalog (images.redhat.com) before claiming it. | Crypto state not readable by exec: the container is a scratch-style image with no shell or file utilities (`B-userspace.txt:81-95`). |
| PostgreSQL (`hi/postgresql`, Red Hat Hardened Images) | Same Hardened Images catalog statement as oauth2-proxy. | `docs-fips-red-hat-hardened-images-overview.txt:79` | Same as oauth2-proxy: FIPS variants exist; our pinned digest's variant unverified. | — (not probed live). |
| Keycloak (Red Hat build of Keycloak 26.x) | "Red Hat build of Keycloak uses Bouncy Castle (BC) FIPS libraries to provide FIPS 140-2. BC is indeed a certified FIPS 140-3 implementation, but also needs a certified stack (Operative system and Java VM)." (Conformance table, "Security Requirements for Cryptographic Modules (FIPS 140-2)": Supported / Certified.) | `docs-fips-rhbk-26-6-securing.txt:3480-3483` | FIPS supported per Red Hat **when the RHBK server is run in its FIPS configuration** (BC-FIPS provider on a certified OS/JVM stack). Running it as an ordinary non-FIPS container on our cluster is not itself a FIPS deployment of Keycloak. | — (not probed live for FIPS). |

Notes on the table: "FIPS validated per Red Hat" reflects Red Hat's statements
about module validation (RHEL core crypto components) — it is not our
assertion. Where no Red Hat statement exists, the entry is "unknown" rather
than inferred. Live-evidence citations (`B-kernel-fips.txt`, `B-userspace.txt`,
`B-tls-probes.txt`) refer to files in `tests/results/live-blockB2/`, collected
2026-12-10 on a shared OpenShift 4.22 test cluster installed with `fips: true`
(read-only `oc exec` and outbound `openssl s_client`; summary in
`tests/results/live-blockB2/SUMMARY-B.md`, byte-complete probe output in
`tests/results/live-blockB2/B-tls-raw.txt`). "Observed live" cells record
measured values; where an interpretation goes beyond the measurement it is
labelled as Claude's reading (`FINDINGS.md` §22, workspace root).

## 2. OpenShell crypto: what each binary uses

### Upstream statement

`crates/openshell-crypto/CRYPTO.md` (workspace `upstream/openshell`),
lines 3-8:

> OpenShell routes first-party security-sensitive cryptography through
> `openshell-crypto`. The workspace selects AWS-LC as the production backend.
> The opt-in `openssl` feature supplies a system-OpenSSL backend for explicit
> context selection. Neither backend asserts deployment FIPS compliance, and strict
> posture requests fail closed. Application startup, dependency-owned transports,
> and downstream packaging/qualification remain separate OpenSSL integration work.

Further upstream evidence:

- A production OpenSSL/FIPS profile would require dynamic linking to the system
  OpenSSL with recorded provenance, provider-policy and host-operating-mode
  evidence, and TLS policy validation (including the TLS 1.2 Extended Master
  Secret requirement) — `CRYPTO.md:148-155`. None of that exists in the
  shipped images.
- The FIPS variant of AWS-LC (`aws-lc-fips-sys`) is not in the resolved build
  graph: `deny.toml:99-105` restricts it to its provider wrapper and notes the
  wrapper "is intentionally unused in the current resolved graph" (to revisit
  "if the FIPS dependency is enabled").
- Enabling the opt-in `openssl` backend "is not a FIPS build or compliance
  claim", and its `rustls-openssl` dependency is used "without its `fips`,
  vendored or prefer-post-quantum features" — `crates/openshell-crypto/README.md:12-14`
  and `crates/openshell-crypto/README.md:106`.
- The library's capability struct reports `FipsState::NotVerified` for both the
  aws-lc and openssl backends, and `verify_posture()` **fails closed** if a
  caller demands FIPS (`crates/openshell-crypto/src/lib.rs:46,154-157`).

### Build-level evidence (ODH fork, `src/odh-openshell`)

- The workspace selects the AWS-LC backend for every consumer crate:
  `Cargo.toml:17` (`openshell-crypto = { ... features = ["aws-lc"] }`).
- `crates/openshell-crypto/Cargo.toml:16-17`: `default = ["aws-lc"]`; the
  `openssl` feature is opt-in and not enabled anywhere in the fork's build
  (`grep -rn 'features.*openssl' crates/*/Cargo.toml deploy/docker/` finds none).
- TLS is rustls: `Cargo.toml:43-44` (rustls 0.23 with `tls12`), plus
  `Cargo.toml:116` (reqwest rustls), `Cargo.toml:123` (tokio-tungstenite
  rustls), `Cargo.toml:134-135` (`aws-lc-rs = "1.16"`, `spiffe` with
  `jwt-verify-aws-lc-rs`). The gateway pins the backend again:
  `crates/openshell-gateway/Cargo.toml:82`.
- Konflux builds use Red Hat's `rust-builder-image/rust-rhel9:1.99.0` builder
  (`Dockerfile.konflux.gateway:23`, `Dockerfile.konflux.supervisor:31`) and
  `ubi9/ubi-minimal-pqc:9.9` runtime images whose `DEFAULT:PQ` crypto policy is
  asserted at build time (`Dockerfile.konflux.gateway:105-107`).
  `DEFAULT:PQ` is the post-quantum policy, **not** the FIPS policy.
- The sandbox runtime is compiled fully static against glibc
  (`-C target-feature=+crt-static`, `Dockerfile.konflux.sandbox:106`).

### Binary inspection (interim ODH images, files copied out, never executed)

Images by digest from `repo/mirror/images.md:13-15`. Copied with
`podman create` + `podman cp`, inspected on the host with `readelf -d` and
`strings`, containers removed afterwards.

| Image (digest prefix) | `readelf -d \| grep NEEDED` | Crypto strings | Conclusion |
|---|---|---|---|
| gateway `8f7f88…` | `libstdc++.so.6`, `libgcc_s.so.1`, `libm.so.6`, `libc.so.6`, `ld-linux-x86-64.so.2` — **no `libcrypto.so`, no `libssl.so`** | `aws_lc_0_44_0_*` symbols; rustls provider `<aws-lc>`; algorithm names SHA-256, AES-256-GCM, ECDSA-P256/384/521, Ed25519, RSA, ChaCha20 (`CRYPTO_chacha_20`); **no** `FIPS_mode` / `aws_lc_fips_*` symbols | aws-lc-rs 0.44.0 (non-FIPS build) statically linked behind rustls; no system OpenSSL |
| supervisor `ad503f…` | `libgcc_s.so.1`, `libm.so.6`, `libc.so.6`, `ld-linux-x86-64.so.2` — no libcrypto/libssl | `aws_lc_0_44_0_*` symbols; no `FIPS_mode` / `aws_lc_fips_*` | same |
| sandbox `8e63d2…` | no dynamic section at all (fully static binary) | `aws_lc_0_44_0_*` symbols | same; crypto travels inside the binary into every agent workload |

Both gateway and supervisor images ship `/etc/crypto-policies/config` =
`DEFAULT:PQ` and RHEL 9.8 userland (`/etc/os-release`: `Red Hat Enterprise
Linux 9.8 (Plow)`).

Two things the strings *do not* mean:

- The binary contains AWS-SDK endpoint strings such as
  "FIPS is enabled but this partition does not support FIPS" and
  `s3-fips.dualstack…` — these are AWS partition hostname selection code for
  FIPS endpoints of AWS services (upstream
  `crates/openshell-supervisor-network/src/sigv4.rs:39,63,67`), not a FIPS
  operating mode of the binary.
- `DEFAULT:PQ` in the image means post-quantum algorithms are preferred; it is
  not a FIPS-mode indicator in either direction.

### Conclusion for §2

Every shipped OpenShell binary (gateway, supervisor, sandbox runtime) embeds
the **non-FIPS aws-lc-rs** build compiled from crates.io source at image build
time. aws-lc-rs is not one of the RHEL core crypto components, so Red Hat's
FIPS 140-2/140-3 module validation does not cover it. The OCP statement that
platform components "are written in Go … call RHEL and RHCOS cryptographic
libraries" in FIPS mode (`docs-fips-ocp-4-22-installation-overview.txt:801`)
does not apply to these Rust binaries. The RHOAI 3.6 images
(`rhoai/odh-openshell-*-rhel9`) are not published yet — the digests listed in
`repo/mirror/images.md:18-21` are not pullable from `registry.redhat.io`
(`skopeo inspect` returns "unauthorized" even with the standard pull secret,
as of 2026-12-07), so they could not be inspected; whether Red Hat's RHOAI
builds change the crypto backend is an open question (§5).

## 3. What we claim and what we don't

Final wording (Claude, 2026-12-07). This repository states only what it has
evidence for and cites Red Hat's own statements; it does not speak for Red Hat.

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

Live evidence (2026-12-10). The section 4 probes were run read-only against a
shared OpenShift 4.22 test cluster installed with `fips: true`
(`tests/results/live-blockB2/SUMMARY-B.md`). They confirmed the statement
above at every layer where Red Hat's FIPS statements apply: the node kernel
and every probed container read `fips_enabled` = 1
(`B-kernel-fips.txt:17-31`), the UBI 9.9 sandbox userland runs the RHEL
OpenSSL FIPS provider with crypto policy `FIPS` (`B-userspace.txt:27-36`), and
the OpenShift router negotiates only AES-GCM with P-256, refusing ChaCha20,
ML-KEM and non-ECDHE CBC (`B-tls-probes.txt:132-133, 165, 176, 186, 197`). The
gateway's own TLS does not restrict itself — rustls/aws-lc does not read
`fips_enabled` — negotiating ChaCha20-Poly1305 on TLS 1.3 and 1.2 and the
hybrid group `X25519MLKEM768` (`B-tls-probes.txt:23-24, 63-64, 84, 103, 119`).
The claim boundary is unchanged: the cluster and router layers behave as FIPS,
and the OpenShell components remain outside FIPS coverage (Claude's reading,
`FINDINGS.md` §22).

Explicitly **not** claimed:

- No statement that the OpenShell gateway, supervisor, or sandbox runtime is
  "FIPS compliant", "FIPS validated", or "FIPS 140-2/140-3 certified". None of
  these is true today on the evidence available.
- No statement that running any container on a FIPS cluster makes that
  container FIPS-compliant.
- No compliance claim for the overall solution; module validation is Red
  Hat's/NIST's to assert, not the deployment's.
- No claim for `kata-remote`/peer pods (Red Hat: not yet tested for FIPS).
- No claim about the RHOAI 3.6 builds until they are published and inspected.

## 4. How to check on a FIPS cluster (O16)

Run these during O16 on the real cluster. Expected results assume the cluster
was installed with `fips: true`. Probes 1, 2 and 4 were executed read-only on
2026-12-10 against a shared OpenShift 4.22 test cluster installed with
`fips: true`; their observed results are in the §1 table, under step 2, and in
the step 4 table below. Live-evidence citations (`B-*`) refer to
`tests/results/live-blockB2/`.

1. **Nodes are in FIPS mode.** The kernel command line carries `fips=1`, set
   at install time (it cannot be enabled after deployment,
   `docs-fips-ocp-4-22-installation-overview.txt:764,827`):

   ```
   oc debug node/<node> -- chroot /host sh -c 'cat /proc/cmdline | grep -o fips=1; cat /proc/sys/crypto/fips_enabled'
   ```

   `/proc/sys/crypto/fips_enabled` containing `1` is what switches RHEL core
   cryptographic components to FIPS-approved algorithms
   (`docs-fips-rhel-9-security-hardening.txt:361`).

2. **Inside a sandbox pod.** `oc exec <sandbox-pod> -- cat /proc/sys/crypto/fips_enabled`.
   For a regular (non-Kata) pod this reads the host kernel state. On RHEL 9,
   container FIPS mode is inherited from the host kernel — `fips-mode-setup`
   does not work in containers and must not be used to check them
   (`docs-fips-rhel-9-security-hardening.txt:422-429`). For a Kata pod the pod's
   `/proc` is the pod VM's kernel, so this same command shows whether the Kata
   guest booted in FIPS mode.

   Observed live (2026-12-10): `fips_enabled` = 1 for the sandbox workload
   (lt13, UBI 9.9 image), the supervisor, the gateway and the dashboard
   containers — four vantage points on the same host kernel
   (`B-kernel-fips.txt:17-31`). Userspace reads on the same pods
   (`B-userspace.txt`): the UBI 9.9 sandbox shows OpenSSL 3.5.9 with the
   "Red Hat Enterprise Linux 9 - OpenSSL FIPS Provider" active and
   `update-crypto-policies --show` = `FIPS` (`B-userspace.txt:15-36`). The
   gateway image's `/etc/crypto-policies/config` reads `FIPS` at run time
   (`B-userspace.txt:56-57`) — differing from the build-time `DEFAULT:PQ`
   recorded in §2 — but the gateway ships no `openssl` or
   `update-crypto-policies` binary and does not use system OpenSSL, so that
   file does not change its TLS. The dashboard image is Alpine 3.20 (no
   crypto-policies machinery, `B-userspace.txt:62-78`) and the oauth2-proxy
   image is a scratch-style image with no shell or file utilities, so their
   crypto state cannot be read by exec (`B-userspace.txt:81-95`).

3. **The Kata guest.** `oc exec` into a pod using the `kata` RuntimeClass and
   read `/proc/sys/crypto/fips_enabled`; `1` there means the pod VM kernel came
   up in FIPS mode (OSC 1.13 claims FIPS support for the `kata` class,
   `docs-fips-osc-1-13-release-notes.txt:33-36`). Cross-check on the node:
   `ls /proc/$(pgrep -f qemu)/root/proc` is *not* available unprivileged — the
   pod exec path is the supported check.

4. **TLS handshake against the gateway route.** From outside:

   ```
   openssl s_client -connect <gateway-route-host>:443 -servername <gateway-route-host> -tls1_3 </dev/null
   openssl s_client -connect <gateway-route-host>:443 -servername <gateway-route-host> -tls1_2 </dev/null
   ```

   Read the negotiated `Cipher` and `Server Temp Key`/groups lines. (Note:
   OpenSSL 3.5 — the version used for the live probes, 3.5.9 — does not print
   the legacy `Server Temp Key` line; it prints `Negotiated TLS1.3 group: …`
   for TLS 1.3 and `Peer Temp Key: …` for TLS 1.2, `B-tls-probes.txt:9-10`.)
   What would
   show **non-FIPS crypto in use** at the OpenShell layer:

   - A `TLS_CHACHA20_POLY1305_SHA256` (or any ChaCha20-Poly1305) negotiated
     ciphersuite — ChaCha20 is not an approved FIPS algorithm, so negotiating
     it proves the peer is not restricting itself to FIPS algorithms. The
     gateway binary contains ChaCha20 code (`CRYPTO_chacha_20` symbol) and the
     rustls `tls12` feature set, so both TLS 1.2 CBC/ChaCha suites and TLS 1.3
     ChaCha are in its offer space.
   - A post-quantum group (e.g. `X25519MLKEM768`) in `Server Temp Key` — the
     image ships the `DEFAULT:PQ` crypto policy and ML-KEM is in the binary
     (`ML_DSA_44/65/87` strings); PQ KEMs are not part of the current FIPS
     validation scope.
   - Successful `-tls1_2` with a non-approved CBC suite. With rustls+aws-lc
     there is no automatic switch to a FIPS policy: the gateway does not read
     `fips_enabled`, and a strict requirement fails closed upstream
     (`CRYPTO.md:6-7`) — so a FIPS cluster does **not** change the gateway's
     offer, which is exactly what these probes are for.

   Note the gateway's own gRPC/TLS is the right target; the Route is terminated
   by the OpenShift router, so also check what the router negotiates to
   distinguish cluster-level (RHEL) TLS from OpenShell-level TLS. Red Hat
   itself notes OCP 4.22 TLS FIPS support is incomplete
   (`docs-fips-ocp-4-22-installation-overview.txt:810`).

   Observed live (2026-12-10, external probes to `<gateway-route-host>` — the
   gateway's passthrough Route, i.e. the gateway's own TLS — and to an
   edge/Redirect dashboard route on the same cluster, i.e. OpenShift router
   TLS; the console route matched the router column in every probe). Raw
   output: `tests/results/live-blockB2/B-tls-raw.txt`; extracts with the
   commands printed verbatim: `B-tls-probes.txt`.

   | Probe | Gateway (own TLS, passthrough Route) | Router (edge-terminated Route) |
   |---|---|---|
   | `-tls1_3` (default offer) | TLSv1.3, `TLS_AES_256_GCM_SHA384`, group `X25519MLKEM768` (`B-tls-probes.txt:23-24`) | TLSv1.3, `TLS_AES_128_GCM_SHA256`, group `ECDH prime256v1` (`B-tls-probes.txt:132-133`) |
   | `-tls1_2` (default offer) | TLSv1.2, `ECDHE-ECDSA-AES256-GCM-SHA384`, peer temp key `X25519, 253 bits` (`B-tls-probes.txt:43-44`) | TLSv1.2, `ECDHE-RSA-AES128-GCM-SHA256`, peer temp key `ECDH prime256v1` (`B-tls-probes.txt:150-151`) |
   | `-tls1_3 -ciphersuites TLS_CHACHA20_POLY1305_SHA256` | Negotiated `TLS_CHACHA20_POLY1305_SHA256`, group `X25519MLKEM768` (`B-tls-probes.txt:63-64`) | Handshake failure, TLS alert 40 (`B-tls-probes.txt:165`) |
   | `-tls1_2 -cipher 'ECDHE-RSA-CHACHA20-POLY1305:ECDHE-ECDSA-CHACHA20-POLY1305'` | Negotiated `ECDHE-ECDSA-CHACHA20-POLY1305`, peer temp key `X25519` (`B-tls-probes.txt:83-84`) | Handshake failure, TLS alert 40 (`B-tls-probes.txt:176`) |
   | `-tls1_3 -groups X25519MLKEM768` | Negotiated, group `X25519MLKEM768` (`B-tls-probes.txt:103-104`) | Handshake failure, TLS alert 40 (`B-tls-probes.txt:186`) |
   | `-tls1_2 -cipher AES128-SHA` (non-ECDHE CBC) | Handshake failure, TLS alert 40 (`B-tls-probes.txt:119`) | Handshake failure, TLS alert 40 (`B-tls-probes.txt:197`) |

   Reading: the gateway negotiates ChaCha20-Poly1305 on both TLS versions and
   the hybrid group `X25519MLKEM768`, refusing only non-ECDHE CBC — a
   `fips: true` cluster does not change the gateway's offer, exactly as
   predicted above. The router behaves like FIPS-mode RHEL OpenSSL (AES-GCM
   with P-256 only; ChaCha20, ML-KEM and CBC refused) — that interpretation is
   Claude's reading (`FINDINGS.md` §22); no FIPS verdict is drawn from TLS
   negotiation alone. Certificate verification failures in the raw output
   (rc 21/20 for the gateway's `CN=openshell-server` cert, rc 19 for the
   router's cluster CA) are expected when the cluster CA is not in the probing
   host's trust store and do not affect the negotiated values
   (`SUMMARY-B.md:40-45`).

5. **Runtime plumbing.** Confirm the sandbox runtime is CRI-O/Kata as expected
   — OCP tells you to use CRI-O so containers know the host uses FIPS modules
   (`docs-fips-ocp-4-22-installation-overview.txt:821-822`).

6. **Record results** in the O16 report per probe: node cmdline, `fips_enabled`
   on node / in pod / in Kata guest, negotiated ciphers and groups for gateway
   and router, and the `hi/oauth2-proxy` / `hi/postgresql` variant check from
   images.redhat.com.

## 5. Open questions for Red Hat

1. Will the RHOAI 3.6 builds (`rhoai/odh-openshell-gateway/supervisor/sandbox-rhel9`,
   not published on `registry.redhat.io` as of 2026-12-07) use a FIPS-validated
   crypto backend — e.g. system OpenSSL in FIPS mode per the upstream
   `CRYPTO.md` "OpenSSL and FIPS follow-up" profile — or the same statically
   linked non-FIPS aws-lc-rs as the interim ODH builds?
2. Is statically linked aws-lc-rs (compiled from crates.io into a Red Hat
   Konflux-built image) covered by any Red Hat FIPS validation, or does Red
   Hat's validation scope remain the RHEL core crypto components only?
3. Is there a FIPS-oriented counterpart to the `ubi-minimal-pqc` base image /
   `DEFAULT:PQ` crypto policy intended for FIPS-mode deployments (e.g. a UBI
   minimal image with the FIPS policy preselected), and should OpenShell
   builds use it?
4. Are the pinned `hi/oauth2-proxy` and `hi/postgresql` digests in
   `repo/mirror/images.md` the Hardened Images **FIPS variants**, or must the
   digests be re-pinned to FIPS-variant tags for FIPS deployments?
5. When will `kata-remote` (peer pods) gain OSC FIPS support
   (`docs-fips-osc-1-13-release-notes.txt:35-36` says not yet tested)? Cloud
   installs in our design default to `kata-remote`.
6. Is there a FIPS statement for the Agent Sandbox operator
   (`agent-sandbox-rhel9-operator` 0.9.0)? None was found in our sources.
7. OCP 4.22 states "TLS FIPS support is not complete but is planned"
   (`docs-fips-ocp-4-22-installation-overview.txt:810`). What exactly is
   incomplete — router/Haproxy TLS, ingress TLS, or platform Go clients — and
   does it affect route-terminated TLS to the OpenShell gateway on a FIPS
   cluster?
8. Will the RHOAI-built gateway offer a FIPS-restricted TLS configuration (no
   ChaCha20, no ML-KEM hybrid) on FIPS clusters? As of 2026-12-10 the interim
   ODH gateway does not: ChaCha20-Poly1305 (TLS 1.3 and 1.2) and the
   `X25519MLKEM768` hybrid group all negotiate on a shared OpenShift 4.22
   cluster installed with `fips: true` (§4), so a FIPS-restricted mode would
   be new behavior in the RHOAI builds.

### Source files

- Local Red Hat doc extracts (workspace root, `docs-fips/`):
  `docs-fips-ocp-4-22-installation-overview.txt`,
  `docs-fips-osc-1-13-release-notes.txt`,
  `docs-fips-rhel-9-security-hardening.txt`,
  `docs-fips-rhbk-26-6-securing.txt`,
  `docs-fips-red-hat-hardened-images-overview.txt`
  (fetched 2026-12-07 from the local documentation mirror; line numbers refer
  to the tag-stripped text files).
- Upstream OpenShell checkout: `upstream/openshell`
  (`crates/openshell-crypto/CRYPTO.md`, `crates/openshell-crypto/README.md`,
  `deny.toml`, `crates/openshell-crypto/src/lib.rs`).
- ODH fork: `src/odh-openshell` (`Cargo.toml`,
  `crates/openshell-crypto/Cargo.toml`, `crates/openshell-gateway/Cargo.toml`,
  `deploy/docker/Dockerfile.konflux.*`).
- Image binary inspection: files copied out of
  `quay.io/opendatahub/odh-openshell-{gateway,supervisor,sandbox}` (interim
  ODH images, digests in `repo/mirror/images.md:13-15`).
- Live-cluster probes (2026-12-10, shared OpenShift 4.22 test cluster
  installed with `fips: true`; read-only `oc exec` and outbound
  `openssl s_client`): `tests/results/live-blockB2/SUMMARY-B.md`,
  `B-kernel-fips.txt`, `B-userspace.txt`, `B-tls-probes.txt` (extracts) and
  `B-tls-raw.txt` (byte-complete probe output). Claude's reading is recorded
  in the workspace-root `FINDINGS.md` §22, "2B L-T17" bullet
  (`FINDINGS.md:643-657`).
