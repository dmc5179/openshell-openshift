# Bring your own agent image

> **Live-tested on OpenShell 0.1.7 (December 2026)** for the policy load,
> Landlock, exec, CA and provider behaviour marked **Observed**. Other
> statements are tagged as read from source or docs.
> Upstream source citations refer to https://github.com/opendatahub-io/openshell at tag v0.1.11-rhaiv.1;
> "our live tests" are the 0.1.7 runs summarized in [live test results](reference/live-test-results.md).

Use this guide to run a CLI agent image in an OpenShell 0.1.7 sandbox with a
small filesystem and network boundary.

## 1. Build the image for an arbitrary UID

OpenShell 0.1.7 workload pods ran under `restricted-v2`, with `runAsNonRoot`
and no RuntimeClass. Do not require a privileged SCC or a fixed UID.
**Observed:** `docs/reference/live-test-results.md:39-43` and
our live tests.

Install the agent and shared runtime files under `/usr/local`. Make them
world-readable and executable, but not writable. Keep the agent's home, cache,
configuration, and durable state under `/sandbox`. Use `/tmp` only for
temporary files. The example policy reads `/usr`, `/lib`, `/etc`, and `/app`
and writes `/sandbox` and `/tmp`. **Doc/source-read:**
the default and network baseline make `/usr`, `/lib`, `/etc`, and `/app`
readable and `/tmp` writable
(`upstream v0.1.11-rhaiv.1 docs/how-it-works/policies/default-policy.mdx:24-38` and
`upstream v0.1.11-rhaiv.1 docs/how-it-works/policies/default-policy.mdx:58-75`);
the source example adds writable `/sandbox`
(`upstream v0.1.11-rhaiv.1 examples/transparent-tcp-redis/policy.yaml:6-11`).

Set `HOME=/sandbox`. Ensure the entry point can start with any non-root UID and
does not need to modify `/usr/local`, `/etc/passwd`, or another image layer.
**Doc/source-read:** OpenShift supplies a namespace-range UID
(our live tests); the OpenShell process schema rejects UID 0
(`upstream v0.1.11-rhaiv.1 docs/how-it-works/policies/schema.mdx:90-100`).

Every executable the agent runs must sit under a `read_only` path in the
policy. Landlock denies exec outside those paths even when the file mode allows
it and `ls -l` still works: an agent binary under `/opt` failed with
`Permission denied` under the default policy. Install under `/usr/local`, or add
the exact directory (for example `/opt/<agent>`, not `/opt`) to `read_only` when
you create the sandbox. **Observed:** our live tests.

Include at least one TLS client such as curl, OpenSSL, or Python if you want the
repository validator's CA-trust, egress, and model-service probes. A missing
client returns 127 and those probes report `SKIP`. **Observed:**
our live tests.

## 2. Prepare one complete policy

Start from `../network/openshell-policy-full-example.yaml`. Keep one YAML
document, omit a leading `---`, and set `version: 1`. **Observed:**
our live tests.

The example includes filesystem, Landlock, process, and network sections. On
0.1.7 it loads at create time as written. **Observed:** our live tests.

- `landlock.compatibility: hard_requirement` is accepted. Use it: the default
  `best_effort` starts the sandbox without Landlock on a kernel that lacks it.
- A `read_only` path that does not exist in the image (such as `/app` on UBI)
  does not block startup.
- `process: {}` is accepted but not stored; `policy get --full` shows no
  `process` key.
- The supervisor stores a second revision that appends its baseline
  (`/var/log` read-only). `policy list` shows revision 1 as your file and
  revision 2 as loaded.

Field definitions: `upstream v0.1.11-rhaiv.1 docs/how-it-works/policies/schema.mdx:18-105`.

Attach the policy when you create the sandbox. `policy set` can update live
network policy, but it cannot replace the static filesystem or process policy
of a running sandbox. Recreate the sandbox for those changes. On 0.1.7 a
`policy set` that adds a filesystem path reports the new version as `Loaded`,
yet new `sandbox exec` sessions still get the old Landlock rules. Do not take
`Loaded` as proof for filesystem changes. **Observed:** our live tests and
`docs/reference/live-test-results.md:59-67`; **doc/source-read:** startup versus
live fields are listed at
`upstream v0.1.11-rhaiv.1 docs/how-it-works/policies/schema.mdx:26-37`.

To change the binaries of an existing network rule, use two `policy update`
calls: `--remove-rule <name>`, then `--add-endpoint ... --rule-name <name>`
with the new `--binary` list. Calling `--add-endpoint` again with the same rule
name merges binaries into the rule; it never removes one. Putting
`--remove-rule` and `--add-endpoint` for the same name in one call leaves the
rule deleted. Between the two calls, traffic for that rule is denied (fail
closed). **Observed:** our live tests.

## 3. Identify every network-opening executable

Network permission is per binary. List the canonical real path of the process
that opens the socket, not merely the command typed. For example, use
`/usr/bin/bash`, not `/bin/bash`, and list a versioned Python interpreter such
as `/usr/bin/python3.12` instead of its symlink. Account for interpreters and
child helper processes that open connections. **Observed:**
our live tests; **doc/source-read:**
`upstream v0.1.11-rhaiv.1 docs/how-it-works/policies/network-rules.mdx:57-74`.

During an actual call, use a second `openshell sandbox exec` session to inspect
the process and connections:

```sh
ls -l /proc/<pid>/exe
ss -tnp
readlink -f /proc/<pid>/exe
```

A launcher script counts as its interpreter, and `exec` replaces it: a
`/usr/local/bin/<agent>` bash wrapper that ends in
`exec /opt/<agent>/<binary>` needs the `/opt/<agent>/<binary>` path in
`binaries` and its directory in `read_only`. Read the wrapper before writing
the rule. **Observed:** our live tests.

Then narrow `binaries` to the paths you observed. The policy schema matches the
real executable, including an interpreter for scripts. **Doc/source-read:**
`upstream v0.1.11-rhaiv.1 docs/how-it-works/policies/schema.mdx:525-535`.

## 4. Allow only the required destination

Replace `api.example.com` and the example binary paths. Keep port 443,
`protocol: rest`, and `enforcement: enforce` for an HTTPS model API. Replace
`access: read-write` with explicit method and path rules when possible.
**Doc/source-read:** endpoint and inspection fields are defined at
`upstream v0.1.11-rhaiv.1 docs/how-it-works/policies/schema.mdx:127-167`.

Add `allowed_ips` when the host resolves to private addresses. Policy denial
normally logs `NET:REFUSE` and `DENIED`. A bare `NET:FAIL` usually points to a
CA failure or the SSRF guard rejecting a private address. **Observed:**
our live tests, and
`docs/reference/live-test-results.md:73-75`.

DNS and egress are transparent through the supervisor at `127.0.0.53`. The
child does not receive `HTTP_PROXY`, `HTTPS_PROXY`, `NO_PROXY`, `ALL_PROXY`,
`grpc_proxy`, or `NODE_USE_ENV_PROXY`. Do not make the agent depend on an
explicit proxy. **Observed:** our live tests; **source-read:**
`upstream v0.1.11-rhaiv.1 crates/openshell-sandbox/src/process.rs:133-167`.

## 5. Make the TLS client trust the supervisor

For `protocol: rest`, the supervisor terminates TLS and presents its sandbox
CA. OpenShell points `SSL_CERT_FILE`, `CURL_CA_BUNDLE`,
`REQUESTS_CA_BUNDLE`, and `GIT_SSL_CAINFO` at
`/run/openshell-supervisor-ca/material/ca-bundle.crt`, and
`NODE_EXTRA_CA_CERTS` at `/run/openshell-supervisor-ca/material/ca.crt`.
**Observed:** our live tests.

Configure the client to honor those variables. Clients that pin or bundle a
different CA store, including Python certifi, Java truststores, and Go binaries
with embedded root pools, fail TLS. **Observed/source-read:**
`docs/reference/live-test-results.md:65-67` and our live tests.

The TLS mediator advertises only HTTP/1.1 on both legs. HTTP/2-only and gRPC
clients cannot use a `rest` rule. **Source-read:**
`upstream v0.1.11-rhaiv.1 crates/openshell-supervisor-network/src/l7/tls.rs:224-233`
and
`upstream v0.1.11-rhaiv.1 crates/openshell-supervisor-network/src/l7/tls.rs:284-292`.

## 6. Attach credentials without putting real keys in the image

Prefer an OpenShell provider. The sandbox receives a placeholder; the
supervisor injects the real credential only for allowed egress. The client must
send the placeholder value verbatim. **Observed:** our live tests;
**source-read:** `../providers/maas-profile.yaml:37-48` and
`../providers/configure-maas-provider.sh:243-250`.

Use the examples under `../providers/` to define and register a provider. Do
not bake a key into the image or policy. **Doc/source-read:**
`../providers/configure-maas-provider.sh:228-241`.

## 7. Create and test the sandbox

Keep the sandbox name at 19 characters or fewer. Create it with the image,
policy, and optional provider:

```sh
openshell sandbox create \
  --name <name> \
  --from <image> \
  --provider <provider> \
  --policy network/openshell-policy-full-example.yaml
```

Omit `--provider` when the endpoint needs no credential. The 0.1.7 CLI help
accepts `--from`, repeatable `--provider`, and `--policy`; the name limit was
also found during testing. **Observed/source-read:** our live tests and
`openshell sandbox create --help` (CLI 0.1.7).

Check the result with the repository validator. It reports the effective
policy and Landlock mode, then probes seccomp, `no_new_privs`, a denied write,
a denied directory listing and a workdir write inside the sandbox:

```sh
python3 validate/validate.py policy --namespace <namespace> \
  --sandbox <name> --require-hard-landlock --yes
```

Pass `--deny-read <dir>` to probe a world-readable directory your policy does
not list. **Observed:** our live tests.

Run the agent and all network checks with `openshell sandbox exec`. A raw
`oc exec` enters a different context without the provider placeholder or
working sandbox DNS/egress. **Observed:**
`docs/reference/live-test-results.md:158-163` and our live tests.

## 8. Decide whether the gateway uses Kata

Kata is optional and gateway-wide in 0.1.7. Configure
`server.defaultRuntimeClassName` through `../config/values/kata.yaml`; 0.1.7
does not offer a per-sandbox `runtimeClassName`. See `../kata/aws-nested/` for
the nested-virtualization deployment. **Observed:** our live tests;
**doc/source-read:** `../config/values/kata.yaml:1-24`.
