# validate.py — OpenShell on OpenShift install validation

`validate.py` checks an installed OpenShell release on OpenShift from the
outside: cluster objects, sandbox pods, supervisor logs and a live sandbox
driven through the OpenShell CLI. It complements `installer/verify.py`
(which checks gateway authorization through the dashboard BFF and the
public Route, `repo/installer/verify.py`); it does not repeat those
checks.

Everything is Python 3.12 stdlib (`uv` script header like
`repo/installer/verify.py`); the only subprocesses are `kubectl` and the
OpenShell CLI. No token or credential value is ever read or printed:
Secret objects are only listed by name (never `get`-ed with their data),
and the in-sandbox key scan reports match counts only.

## Common flags (all subcommands)

| Flag | Meaning |
|---|---|
| `--namespace NAME` | install namespace (required) |
| `--context NAME` | kube context; defaults to the current kubeconfig context (same behaviour as `repo/installer/verify.py`) |
| `--kubeconfig PATH` | kubeconfig file passed to every `kubectl` call (header probes included); pin the target cluster instead of relying on the default `KUBECONFIG` — recommended in automation |
| `--kubectl-bin PATH` | kubectl binary (default `kubectl`) |
| `--openshell-bin PATH` | OpenShell CLI binary (default `openshell`) |
| `--gateway NAME` | OpenShell gateway name (default `$OPENSHELL_GATEWAY`, otherwise the CLI active gateway). Pin this to the install namespace because a CLI login switches the active gateway and could otherwise direct validation at another install. |

Exit codes: `0` all checks passed, `1` at least one FAIL (or fatal error,
printed as `Validation stopped: ...`), `2` a write subcommand was run
without `--yes`.

## Target header: know which cluster you are talking to

Before any check, every subcommand prints the cluster target and OpenShell
gateway selection:

```text
target: server=https://api.<cluster>.example.com:6443 context=<name> user=<whoami-user>
openshell gateway: <name>
```

- `server` comes from `kubectl config view --minify -o
  jsonpath={.clusters[0].cluster.server}` and `user` from `kubectl auth
  whoami -o jsonpath={.status.userInfo.username}`, both run with the same
  `--context`/`--kubeconfig` flags the checks use; if `auth whoami` is not
  supported by the kubectl/CLI pair, `user` falls back to `unknown`.
- If `kubectl auth whoami` fails with Unauthorized/401, the run stops
  before any check with
  `kubectl cannot authenticate to <server> (check --kubeconfig/--context;
  your default KUBECONFIG may point at another cluster)` and exit code 1,
  instead of running checks against an expired or wrong session.
- The header never contains tokens, certificates or kubeconfig content —
  only the server URL, context name and whoami username.

In automation, always pin the target explicitly:

```shell
validate.py status --kubeconfig "$LAB_KUBECONFIG" --context "$LAB_CONTEXT" -n openshell
```

A default `KUBECONFIG` pointing at another cluster (for example an expired
lab token from a previous session) otherwise absorbs the calls silently as
401s — that is what the header and `--kubeconfig` exist to prevent.

## Subcommands

### `status` (read-only)

Checks, in order:

1. Gateway StatefulSet `openshell` ready (`readyReplicas == spec.replicas`).
   Chart 0.1.7 installs the gateway as a **StatefulSet** (pod
   `openshell-0`), not a Deployment: live objects show
   `statefulset.apps/openshell 1/1` (observed in our testing
   (OpenShift 4.22, 2026-12)); the earlier offline-render claim
   (the rendered 0.1.7 chart) is what the first version of
   this check wrongly reused, and the live run failed with
   `deployments.apps "openshell" not found` (observed in our testing
   (OpenShift 4.22, 2026-12)).
2. Dashboard Deployment `openshell-dashboard` ready (same readyReplicas
   check; live `deployment.apps/openshell-dashboard 1/1`, observed in
   our testing (OpenShift 4.22, 2026-12)).
3. CRD `sandboxes.agents.x-k8s.io` serves `v1beta1`
   (`agents.x-k8s.io/v1beta1` Sandbox CRs; served-version check against
   `.spec.versions`).
4. With `--expect-additional-ca`: ConfigMap `openshell-ingress-ca` exists
   (created from `openshift-config-managed/default-ingress-cert`,
   observed in our testing (OpenShift 4.22, 2026-12);
   `docs/reference/security-review.md`). This
   check uses `-o jsonpath=` and does not parse JSON.
5. Scans the last `--log-lines` (default 500) lines of every supervisor
   pod log for `NET:FAIL`, reading the pod's `supervisor` container
   explicitly (`kubectl logs -c supervisor <pod>`; the supervisor pod is
   single-container, upstream
   `crates/openshell-driver-kubernetes/src/sandbox_runtime.rs:572,640`).
   Supervisor pods carry the labels
   `openshell.ai/managed-by=openshell`
   (https://github.com/opendatahub-io/openshell/blob/main/crates/openshell-core/src/driver_utils.rs;
   confirmed live by the `openshell-sandbox-ssh` NetworkPolicy selector,
   observed in our testing (OpenShift 4.22, 2026-12))
   and `openshell.ai/component=supervisor`
   (https://github.com/opendatahub-io/openshell/blob/main/crates/openshell-driver-kubernetes/src/sandbox_runtime.rs,
   selector also at
   https://github.com/opendatahub-io/openshell/blob/main/crates/openshell-driver-kubernetes/src/driver.rs).
    A CA or SSRF failure shows only as a bare `NET:FAIL [LOW]` line
   (observed in our testing (OpenShift 4.22, 2026-12)), so any hit is a
   FAIL and the matching lines
   are printed. The same scan counts `NET:REFUSE` and `DENIED` lines as
   **policy denials** and reports them as informational only, separately
   from the `NET:FAIL` FAIL signal: a denied egress connection logs
   `NET:REFUSE [MED] DENIED <host> [reason:policy_dns_ineligible]` or
   `NET:OPEN [MED] DENIED <binary>(0) -> <host>:443
   [reason:transparent_tcp_policy_denied]` — never `NET:FAIL` (observed
   in our testing (OpenShift 4.22, 2026-12), where every denial
   used those markers and there were zero `NET:FAIL` lines). At most five
   denial lines are printed, then the count.
6. Lists every Sandbox CR with its workload pod and that pod's
   `runtimeClassName`. The workload pod is named after the Sandbox CR
   (`Red Hat build of Agent Sandbox`, OSC 1.13 docs)
   with an owner-reference fallback (the pod is controlled by the created
   Sandbox UID,
   https://github.com/opendatahub-io/openshell/blob/main/crates/openshell-driver-kubernetes/src/driver.rs).
   With `--expect-runtime-class X` any other value (or a CR without a pod,
   which happens after a cluster park) is a FAIL. The runtime classes this
   repo ships are `openshell-kata` (`repo/kata/openshell-kata.yaml`) and
   `openshell-kata-remote` (`repo/kata/openshell-kata-remote.yaml`).

```shell
python validate.py status --namespace openshell --expect-additional-ca \
  --expect-runtime-class openshell-kata --log-lines 1000
```

Permissions: get deployments, get the CRD (cluster-scoped), get
configmaps, list pods, get pod logs, list Sandbox CRs.

### `lifecycle` (needs `--yes`)

Creates a throwaway sandbox through the CLI (`--sandbox-name`, default
`validate-o13`; names are limited to 19 characters, observed in our
testing (OpenShift 4.22, 2026-12)),
with `--detach` and a `sleep 900` main process
(upstream usage: `docs/how-it-works/sandboxes/overview.mdx:33` in
`upstream/openshell`), then:

1. polls `openshell sandbox get NAME --output json` until the phase is
   `Ready` (`docs/how-it-works/sandboxes/overview.mdx:1268`; JSON output:
   `docs/how-it-works/sandboxes/overview.mdx:750`), within `--timeout`
   seconds;
2. fetches the Sandbox CR **`<workspace>--<name>`** first: the driver names
   Sandbox CRs and their workload pods `<workspace>--<name>` (`--workspace`,
   default `default`; live: sandbox `b2probe` -> CR and pod
   `default--b2probe`, observed in our testing (OpenShift 4.22, 2026-12))
   and passes the CR UID to the pod lookup, which matches the pod by that
   name or by owner reference to the Sandbox UID. An earlier version
   passed the bare CLI name and never the UID, so the pod
   `default--validate-o13` was never found
   (observed in our testing (OpenShift 4.22, 2026-12));
3. checks the workload pod's `openshift.io/scc` annotation is
   `restricted-v2` (non-root enforcement; observed in our testing
   (OpenShift 4.22, 2026-12)) and that
   `securityContext.runAsNonRoot` is not false;
4. checks the driver-created workspace PVC **by name**:
   `workspace-<cr-name>` (live: `workspace-default--b2probe2`, Bound,
   labelled `agents.x-k8s.io/sandbox-name-hash=<hash>`,
   observed in our testing (OpenShift 4.22, 2026-12)) must exist and be
   `Bound`. The former `openshell.ai/sandbox-attachable=true` +
   `openshell.ai/sandbox-attachable-workspace=<workspace>` label grep never
   matched a live PVC (observed in our testing
   (OpenShift 4.22, 2026-12)).
   `--allow-no-pvc` downgrades a *missing* PVC to SKIP; a PVC that exists
   but is not `Bound` (e.g. `Pending`) stays a FAIL;
5. deletes the sandbox (`openshell sandbox delete NAME`,
   `docs/how-it-works/sandboxes/overview.mdx:1219`) and polls until the
   sandbox is gone.

Every lifecycle CLI call passes the workspace explicitly (global CLI flag
`--workspace <WS>`, default `default`, env `OPENSHELL_WORKSPACE`; verified
against the 0.1.7 `openshell --help` output). If the Sandbox CR cannot be
fetched (e.g. no RBAC to get sandboxes), the CR lookup is SKIP and the pod
is still matched by its `<workspace>--<name>` name.

```shell
python validate.py lifecycle --namespace openshell --yes \
  --sandbox-name validate-o13 --workspace default --timeout 300
```

Permissions: OpenShell CLI access to the gateway (sandbox create/get/
delete), list pods, get the Sandbox CR, get the workspace PVC by name.

### `egress` (needs `--yes`)

Uses an existing sandbox (`--sandbox`) and runs two one-shot commands
inside it with `openshell sandbox exec -n NAME --no-login-shell -- curl ...`
(exec usage: `docs/how-it-works/sandboxes/overview.mdx:326`, the
`--no-login-shell` pattern for scripted checks:
`docs/how-it-works/sandboxes/overview.mdx:381-384`; curl must be one of the
policy-allowed binaries, as in `repo/providers/maas-profile.yaml`).

- `--deny-url` (default `https://example.com`) must FAIL — a blocked
  connection is the expected outcome, because the workload pod gets
  deny-all egress while the supervisor is allow-all
  (observed in our testing (OpenShift 4.22, 2026-12)).
- `--allow-url` must return HTTP 2xx/3xx. The remote exit code is what the
  CLI returns (`docs/how-it-works/sandboxes/overview.mdx:348`).

If the sandbox image has no curl, both probes exit 127 and the subcommand
reports SKIP instead (see [the curl section](#sandbox-image-needs-curl-rc-127--skip)):
a missing binary is never counted as a successful deny (the live run
recorded exactly that false PASS, observed in our testing
(OpenShift 4.22, 2026-12)) and never as a
policy failure.

```shell
python validate.py egress --namespace openshell --yes --sandbox team-a \
  --deny-url https://example.com --allow-url https://internal.example/healthz
```

Permissions: OpenShell CLI access to the gateway (exec into the sandbox).

### `ca-trust` (needs `--yes`)

From an existing sandbox, requests `--url` (an HTTPS route signed by the
ingress CA) and reports success (HTTP 2xx/3xx) or the failure, plus any
`NET:FAIL` lines that appeared in supervisor logs during the request
(diffed against a snapshot taken before it). New `NET:FAIL` lines are a
FAIL: with `supervisor.network.additionalCaConfigMapName` configured
(copied by the driver into an immutable `openshell-additional-ca-<hash>`
ConfigMap,
https://github.com/opendatahub-io/openshell/blob/main/crates/openshell-driver-kubernetes/src/driver.rs)
the request should be trusted and silent. This was validated with the
`openshell-ingress-ca` ConfigMap in our testing (OpenShift 4.22,
2026-12); trust of a MaaS-served CA has not been separately proven.

New `NET:REFUSE`/`DENIED` lines after the request are egress-policy
denials and are reported as informational only, never folded into the
`NET:FAIL` diff (see the `status` scan above). When the sandbox image has
no curl (rc 127), the HTTPS check is SKIP with the `--from` hint and the
log diff is not run — no request was made, so it would prove nothing (live
false negative: observed in our testing (OpenShift 4.22, 2026-12)).

```shell
python validate.py ca-trust --namespace openshell --yes --sandbox team-a \
  --url https://maas.apps.example.com --log-lines 1000
```

Permissions: OpenShell CLI access (exec), get pod logs on supervisor pods.

### `maas` (needs `--yes`)

From an existing sandbox with the MaaS provider attached:

1. sends a minimal chat completion with `curl -d @-` reading the JSON body
   from stdin (`POST /v1/chat/completions`, body-based routing per
   `repo/providers/maas-profile.yaml`), with the bearer expanded inside
   the sandbox shell from the sandbox's own `$OPENAI_API_KEY`: the runtime
   injects a revisioned placeholder (`openshell:resolve:env:v<N>_...`) there
   and the unversioned form `openshell:resolve:env:OPENAI_API_KEY` is
   rejected by the supervisor with HTTP 500 `credential_unavailable` for
   endpoint-bound credentials (`repo/providers/README.md` Q2,
   `repo/providers/maas-profile.yaml`); `--placeholder` overrides the
   bearer when needed. The supervisor rewrites the placeholder gateway-side
   (observed in our testing (OpenShift 4.22, 2026-12)), so the real key
   never enters the sandbox and no
   placeholder or key value is ever printed. PASS requires exit 0, HTTP 2xx
   and a `choices` key in the response body (the body itself is never
   printed).
2. scans the sandbox environment (`printenv`) and files
   (`--scan-paths`, default `/etc /tmp /root /home /workspace`) for the
   MaaS key prefix `sk-oai-`
   (`repo/providers/maas-profile.yaml`). Any match is a FAIL and
   matched values are never printed — only the count.

If the sandbox image has no curl (rc 127), the chat completion is SKIP
with the `--from` hint; the key scan uses `/bin/sh`, not curl, and still
runs.

```shell
python validate.py maas --namespace openshell --yes --sandbox team-a \
  --maas-url https://maas.apps.example.com/v1/chat/completions \
  --model <served-model-id>
```

Permissions: OpenShell CLI access (exec), and the provider/subscription the
sandbox uses.

### `policy` (needs `--yes`)

For an existing Ready sandbox, reads `openshell policy get <sandbox> --full
-o json` and checks that the policy is `effective` and carries a
`filesystem_policy`. It reports `landlock.compatibility`: `hard_requirement`
is a PASS; `best_effort` (the 0.1.7 default) is INFO, or a FAIL with
`--require-hard-landlock`. It then runs one `sh` script in the sandbox
through `openshell sandbox exec` and checks:

- `Seccomp: 2` and `NoNewPrivs: 1` in `/proc/self/status`;
- a write to `--deny-write` (default `/var/tmp`) is denied. SKIP unless the
  directory is world-writable, because a DAC denial would not prove Landlock;
- listing `--deny-read` (default `/opt`) is denied. SKIP unless the directory
  is world-readable and searchable;
- a write to `--workdir` (default `/sandbox`) succeeds.

Each probe makes the real call (`access(2)` and `test -w` ignore Landlock).
The probe file is removed after the workdir write. No `sh` in the image
(rc 127) is a SKIP. Live on 0.1.7 (our testing, OpenShift 4.22, 2026-12): all
checks PASS on the default policy and on
`repo/network/openshell-policy-full-example.yaml` (with
`--deny-read /var/lib --require-hard-landlock`).

```shell
python validate.py policy --namespace openshell --yes --sandbox team-a \
  --require-hard-landlock
```

Permissions: OpenShell CLI access (policy read, exec).

### `leftovers` (read-only)

Lists, as `INFO` lines with `PRESENT`/`absent` state, the objects from the
teardown list (`docs/reference/security-review.md`) still present after
(un)install:

- hook objects `openshell-certgen` (serviceaccount, role, rolebinding;
  the rendered 0.1.7 chart),
- runtime key material: `openshell-server-tls`, `openshell-client-tls`,
  `openshell-jwt-keys`, the KEK
  `openshell-credential-storage-key-encryption-key`,
  `openshell-gateway-db`, `openshell-dashboard-oidc` (names only;
  `docs/reference/security-review.md`),
- Helm release records `sh.helm.release.v1.openshell.*` and
  `sh.helm.release.v1.openshell-dashboard.*`
  (`docs/reference/security-review.md`),
- installer objects `openshell-installer`, `openshell-oidc-ca`, and the
  additional-CA material `openshell-ingress-ca` plus every driver-created
  `openshell-additional-ca-<hash>` (observed in our testing
  (OpenShift 4.22, 2026-12),
  https://github.com/opendatahub-io/openshell/blob/main/crates/openshell-driver-kubernetes/src/driver.rs),
- driver-created runtime objects: NetworkPolicies
  `openshell-sandbox-workloads` / `openshell-sandbox-supervisors`
  (https://github.com/opendatahub-io/openshell/blob/main/crates/openshell-driver-kubernetes/src/sandbox_runtime.rs)
  and the per-sandbox `os-control-*`, `os-shared-control-*`,
  `os-boundary-*`, `os-supervisor-*`, `os-sandbox-*`, `os-pull-*` objects
  (https://github.com/opendatahub-io/openshell/blob/main/crates/openshell-driver-kubernetes/src/sandbox_runtime.rs),
  plus PVCs, Sandbox CRs and pods labelled
  `openshell.ai/managed-by=openshell`
  (https://github.com/opendatahub-io/openshell/blob/main/crates/openshell-core/src/driver_utils.rs),
- the cluster-scoped `openshell-node-reader-<namespace>` ClusterRole /
  ClusterRoleBinding (the rendered 0.1.7 chart).

This subcommand never fails; it is the input to the teardown decision.

```shell
python validate.py leftovers --namespace openshell
```

Permissions: list/get serviceaccounts, configmaps, services, PVCs,
networkpolicies, roles, rolebindings, Sandbox CRs and Secret *names* in the
namespace; get clusterroles/clusterrolebindings.

## Sandbox image needs curl (rc 127 → SKIP)

`egress`, `ca-trust` and `maas` exec `/usr/bin/curl` inside the sandbox
(`--curl-path`, default `/usr/bin/curl`). The sandbox image used in our
cluster testing (`odh-openshell-sandbox`, RHEL 9.8 minimal) ships
no curl, openssl or python, so every probe exited 127 with
`/usr/bin/curl: No such file or directory`
(observed in our testing (OpenShift 4.22, 2026-12)). The validator
treats rc 127 as **SKIP** with the message

```text
sandbox image has no curl; create the sandbox with --from <image with curl>
```

— a missing binary is neither a successful egress deny (the live run
recorded that false PASS for the deny check, observed in our testing
(OpenShift 4.22, 2026-12)) nor
a TLS/CA failure, and never a FAIL of the check itself.

Create the probe sandbox from an image that has curl, e.g. UBI 9:

```shell
openshell sandbox create --name probe \
  --from registry.access.redhat.com/ubi9/ubi@sha256:0101e9eef89921460f0a0d35d32eac85f4197b184b7bf110ef49692d48ca5b90 \
  --detach -- sleep 600
```

(`--from` accepts a container image reference or a rootfs tar archive,
per `openshell sandbox create --help`; the UBI 9 image ships
`/usr/bin/curl`. Remember to allow that curl path in the sandbox policy —
see the policy notes below.)

## Sandbox policy notes (live findings, 2026-12-08)

Learned while driving `ca-trust`/`egress` live (observed in our testing
(OpenShift 4.22, 2026-12)):

- **Exactly one YAML document, `version: 1`.** The policy parser rejects
  multiple YAML documents (`max_documents budget exceeded: observed 2 >
  limit 1`) — drop any leading `---` — and requires the top-level
  `version: 1` field (upstream `docs/how-it-works/policies/schema.mdx:28`).
- **Canonical binary paths.** The egress boundary attributes a connect to
  the opening binary's canonical path: `/usr/bin/bash`, not `/bin/bash`
  (on RHEL `/bin` is a symlink). With only `/bin/bash` listed, even
  policy-allowed endpoints were denied:
  `DENIED /usr/bin/bash(0) -> <host>:443 [reason:transparent_tcp_policy_denied]`
  (observed in our testing (OpenShift 4.22, 2026-12)).
- **Attach the policy at create time.** `openshell policy set` cannot
  replace a filesystem policy on a live sandbox ("filesystem policy cannot
  be removed on a live sandbox"); pass the file when creating:
  `openshell sandbox create --name NAME --policy <file> --detach -- <cmd>`
  (`repo/network/openshell-policy-example.yaml`). After a
  create-time policy, `policy set` works for later version updates
  (e.g. going from policy version 3 to 4). A `policy set` that only adds a
  filesystem path is reported `Loaded` but is not applied to new `exec`
  sessions; recreate the sandbox (observed in our testing, 2026-12-17).
- **Changing a rule's binaries takes two `policy update` calls.** A second
  `--add-endpoint` with the same `--rule-name` merges binaries into the rule.
  `--remove-rule R --add-endpoint ... --rule-name R` in one call leaves rule
  `R` deleted. Run `--remove-rule R`, then `--add-endpoint ... --rule-name R`;
  traffic for `R` is denied in between (observed in our testing, 2026-12-17).

## Subcommand CLI syntax verified against OpenShell CLI 0.1.7

Every OpenShell CLI invocation in `validate.py` was checked against the
real 0.1.7 `--help` output (run with `--help` only, never against a
gateway); the global `--workspace` flag used by the lifecycle calls
(row below) was verified the same way.

| Invocation in validate.py | 0.1.7 help excerpt relied on | Verdict |
|---|---|---|
| `--workspace <WS> sandbox …` (lifecycle create/get/delete) | `openshell --help`: `--workspace <WORKSPACE>` "Workspace scope for resource operations", `[env: OPENSHELL_WORKSPACE=]`, `[default: default]`; also shown in the `sandbox create/get/delete` help output | match |
| `sandbox get NAME --output json` | `openshell sandbox get --help`: `USAGE openshell sandbox get [OPTIONS] [NAME]`; `-o, --output <OUTPUT>` `[default: table] [possible values: table, yaml, json]`; `[NAME] Sandbox name (defaults to last-used sandbox)` | match |
| `sandbox create --name NAME --detach -- sleep 900` | `openshell sandbox create --help`: `USAGE openshell sandbox create [OPTIONS] [-- <COMMAND>...]`; `--name <NAME> Optional sandbox name (auto-generated when omitted)`; `--detach Start the canonical main process without attaching to it` | match |
| `sandbox delete NAME` | `openshell sandbox delete --help`: `USAGE openshell sandbox delete [OPTIONS] [NAME]...`; `[NAME]... Sandbox names` | match |
| `sandbox exec -n NAME --no-login-shell -- curl ...` | `openshell sandbox exec --help`: `USAGE openshell sandbox exec [OPTIONS] [SANDBOX] -- <COMMAND>...`; `-n, --name <NAME> Sandbox name; same as the positional argument`; `--no-login-shell Run the command without sourcing shell login/profile startup files. ... Use this for automation and managed checks that need predictable startup behavior`; `<COMMAND>... Command and arguments to execute, after --` | match |

`openshell logs` was also inspected (`openshell logs --help`:
`View sandbox logs`, `-n <N>` number of lines, `--source gateway|sandbox`)
and deliberately **not** used: it returns sandbox logs via the gateway,
while the `NET:FAIL` scan needs supervisor *pod* logs, which are read with
`kubectl logs -c supervisor <pod>` (container name from upstream
`crates/openshell-driver-kubernetes/src/sandbox_runtime.rs:572`).

## kubectl JSON contract

`kubectl`'s default output is the human table, which `json.loads` cannot
parse — our testing showed `Expecting value: line 1 column 1 (char 0)`
for every JSON check
(observed in our testing (OpenShift 4.22, 2026-12)). Accordingly:

- `kget_json()` always appends `-o json` and rejects non-`get` calls, so
  every check that goes through it (status workload/CRD, supervisor pod
  listing, lifecycle pod listing, leftovers namespace listings) requests
  JSON;
- the three `ktry` call sites whose output is parsed with `json.loads`
  request JSON too: the lifecycle workspace-PVC get
  (`get pvc workspace-<cr-name> -o json`, fetched by name), the
  leftovers Sandbox CR listing
  (`get sandboxes.agents.x-k8s.io -o json`) and the leftovers
  managed-pods listing (`get pods -l openshell.ai/managed-by=openshell
  -o json`); the lifecycle Sandbox CR fetch
  (`get sandboxes.agents.x-k8s.io <workspace>--<name> -o json`) goes
  through `kget_json` and always requests JSON;
- the `--expect-additional-ca` check keeps `-o jsonpath=`
  (`get configmap openshell-ingress-ca -o
  jsonpath={.metadata.name}`) — it is not JSON-parsed;
- leftover `kubectl logs` calls and the `clusterrole,clusterrolebinding`
  presence probe stay text/return-code based by design.

Unit tests now assert `-o json` on the argv of every JSON-parsed `get`
(`test_status_get_calls_request_json_output`, plus PVC/CR/pod-listing
assertions in the lifecycle and leftovers tests), so a regression back to
table output fails the suite.

## Defects found and fixed during cluster testing

Five validator defects surfaced during our cluster testing
(observed in our testing (OpenShift 4.22, 2026-12)), all fixed:

1. **Pod-name mismatch (`lifecycle`)** — Sandbox CRs and pods are named
   `<workspace>--<name>`; the check now fetches the Sandbox CR
   `<workspace>--<name>` first and finds the pod by that name or by owner
   reference to the Sandbox CR UID. New `--workspace` flag (default
   `default`), passed through to every sandbox CLI call.
2. **PVC-label mismatch (`lifecycle`)** — the driver creates PVC
   `workspace-<cr-name>` labelled
   `agents.x-k8s.io/sandbox-name-hash=<hash>` only; the check now gets
   that PVC by name and requires phase `Bound` instead of grepping for
   `openshell.ai/sandbox-attachable*` labels that never exist on live
   PVCs.
3. **rc 127 false results (`egress`, `ca-trust`, `maas`)** — a sandbox
   image without curl made the deny check falsely PASS and the
   allow/HTTPS checks falsely FAIL; all three now SKIP with the
   `--from` hint above, and rc 127 is never counted as a successful deny.
4. **Log markers** — `NET:REFUSE` and `DENIED` lines are counted as
   policy denials (informational, capped printout), separately from the
   `NET:FAIL` failure signal.
5. **Policy documentation** — the policy notes section above records the
   one-document/`version: 1`, canonical-binary-path and
   create-time-attach requirements seen live.

## Tests

`test_validate.py` runs offline: every subprocess call is mocked at
`subprocess.run`, and `time.monotonic`/`time.sleep` are faked, so no
cluster, CLI or network is touched. Run it from this directory:

```shell
python -m unittest -v
```

or in the project test image:

```shell
cd repo
podman run --rm -e PYTHONDONTWRITEBYTECODE=1 -v "$PWD/validate:/src:Z" -w /src \
  localhost/openshell-installer-test python -m unittest -v
```

## Notes and limits

- The `status` and `ca-trust` log scan reads pod logs; if the operator
  running the checks lacks pods/log permission the check is SKIP, not FAIL
  (least-privilege runs are the point of the exercise; the SKIP
  behaviour was observed in our testing (OpenShift 4.22, 2026-12)).
- `sandbox get --output json` phase detection accepts `phase`/`state` at
  the top level or under `status`; the documented phases are at
  `docs/how-it-works/sandboxes/overview.mdx:1265-1277`.
- CLI connectivity to the gateway follows the upstream docs (gateway
  endpoint env var and mTLS bundle location; observed in our testing
  (OpenShift 4.22, 2026-12)).
- The MaaS URL default is the repo's stub host
  (`repo/providers/maas-profile.yaml`); pass the real route with
  `--maas-url` and the served model with `--model`.
- The `leftovers` teardown-list scan is informational and never fails. On
  the live 0.1.7 install (observed in our testing
  (OpenShift 4.22, 2026-12))
  the runtime secrets present were `openshell-client-tls`,
  `openshell-jwt-keys`,
  `openshell-credential-storage-key-encryption-key` and
  `openshell-dashboard-oidc`; `openshell-server-tls` and
  `openshell-gateway-db` were not in the namespace (the gateway stores its
  data on the StatefulSet PVC `openshell-data-openshell-0`), so those two
  names report `absent` there.
