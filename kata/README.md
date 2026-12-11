# Kata integration for OpenShell sandboxes (OSC 1.13 + Agent Sandbox 0.9)

How OpenShell sandboxes run on the Kata runtime delivered by OpenShift
sandboxed containers (OSC) 1.13, and the manifests/values that wire it up.
Companion files: `openshell-kata.yaml` (bare metal), `openshell-kata-remote.yaml`
(cloud peer pods), `../config/values/kata.yaml` and `../config/values/kata-remote.yaml`
(installer values overlays). DESIGN decisions 4, 5 and 6 apply.

Sources (short name used in citations below -> full path):

- `install.py` -> `repo/installer/install.py` (vendored, unmodified)
- `driver.rs`, `config.rs`, `sandbox_runtime.rs`, `warm_pool.rs`, `resource_admission.rs`
  -> upstream OpenShell `crates/openshell-driver-kubernetes/src/`
  (`upstream/openshell`); `core-resource_admission.rs`
  -> `crates/openshell-core/src/resource_admission.rs`
- `openshell-with-osc.md` -> `../src/agent-ops/guides/openshell-with-osc.md`
- `docs-osc113-bare-metal.txt`, `docs-osc113-aws-peer-pods.txt`,
  `docs-osc113-agent-sandbox.txt` -> OSC 1.13 docs copies in the repo parent
- chart files -> `repo/out/charts/helm-chart-0.1.7.tgz` and
  `helm-chart-0.1.3.tgz` (`tar -xzOf <chart>.tgz helm-chart/...`)
- CRD -> `../bundle/manifests/agents.x-k8s.io_sandboxes.yaml`

## Recommendation (Q2 in one line)

Create our own RuntimeClass (`openshell-kata` / `openshell-kata-remote`) with the
same `handler`, `overhead` and `scheduling` as the operator-created class, carry
the approval label from creation, and point `server.defaultRuntimeClassName` at
it. Do not label the operator-owned `kata`/`kata-remote` objects.

---

## Q1. Does a gateway-set `defaultRuntimeClassName` RuntimeClass need the
`openshell.ai/sandbox-attachable=true` label?

**Yes - with the default admission settings the fixed label is required; the
`-workspace` label is not.** The label check is not tied to `driver_config`;
it fires for every RuntimeClass that appears in the rendered sandbox pod
template, whichever configuration source set it.

Code path:

1. The installer merges `values_files` overlays into the gateway values and
   rejects any key outside its allowlist (`install.py:99-113`,
   `install.py:325-340`). `server.defaultRuntimeClassName` is allowlisted
   (`install.py:73-96`, key at `install.py:80`).
2. The chart maps `server.defaultRuntimeClassName` into the Kubernetes driver
   config as `default_runtime_class_name` (helm-chart-0.1.7
   `templates/_helpers.tpl:694`; same mapping in helm-chart-0.1.3 at
   `templates/_helpers.tpl:543`; value documented at helm-chart-0.1.7
   `values.yaml:467-472`).
3. The driver resolves the sandbox pod's runtime class in precedence order:
   caller template `runtime_class_name`, then `driver_config.pod.runtime_class_name`,
   then the gateway default `params.default_runtime_class_name`, and inserts
   `runtimeClassName` into the pod spec (`driver.rs:8367-8380`; the gateway
   default is threaded in at `driver.rs:2265`/`driver.rs:2770` and
   `warm_pool.rs:183`). Callers cannot reach the first two sources unless the
   operator enabled `allow_driver_config`, which is disabled by default and
   rejected with "caller driver config is disabled" otherwise
   (`core-resource_admission.rs:110-117`; chart defaults in helm-chart-0.1.7
   `values.yaml:502-509`: `allowDriverConfig: false`,
   `resourceAdmission.enabled: true`).
4. Sandbox creation always runs resource admission on the rendered Sandbox CR
   pod template (`driver.rs:2718-2719` -> `driver.rs:2247-2275`, which admits
   `rendered["spec"]["podTemplate"]["spec"]`). The inventory reads
   `spec.runtimeClassName` and treats it as a shared, cluster-scoped reference -
   regardless of which source set it (`resource_admission.rs:88-93`).
5. Shared references must match every *fixed* required label; `${workspace}`
   labels are skipped for shared scope (`core-resource_admission.rs:176-190`,
   `core-resource_admission.rs:204-222`). The default policy is
   `openshell.ai/sandbox-attachable: "true"` plus the `${workspace}` label
   (`core-resource_admission.rs:19-28`), so a RuntimeClass needs only the fixed
   `sandbox-attachable=true` label. An unlabelled RuntimeClass is denied with
   "external resource not admitted by required labels"
   (`resource_admission.rs:415-455`, test).
6. Upstream docs agree: "RuntimeClasses and PriorityClasses are shared operator
   infrastructure. They must match every fixed required label, but `${workspace}`
   entries do not apply to them" (configuration.mdx:1501-1503), and the operator
   must label the referenced resource before use (configuration.mdx:1479-1490).
   `upgrade/0-1-0.mdx:61` states the same for the caller path.
7. Operationally confirmed: the agent-ops guide applies exactly this label
   before setting `server.defaultRuntimeClassName` via Helm
   (`openshell-with-osc.md:47-68`, `openshell-with-osc.md:90`), and its
   troubleshooting entry maps "external resource not admitted by required
   labels" to the RuntimeClass approval label (`openshell-with-osc.md:205`).

Consequences for this repo: our RuntimeClass manifests set
`openshell.ai/sandbox-attachable: "true"` at creation. Removing the label (or
disabling `server.drivers.kubernetes.resourceAdmission.enabled`) is not
something we do; disabling admission globally would weaken the sandbox approval
model for PVCs too. The label approves the class for every OpenShell gateway on
the cluster using the default admission policy (`openshell-with-osc.md:76-78`).

## Q2. Who creates and owns `kata`/`kata-remote`, and should we label it or
create our own class?

**Ownership:** the OSC operator creates the RuntimeClass when the KataConfig CR
is reconciled - "You must create the KataConfig custom resource (CR) to install
kata-remote as a runtime class on your worker nodes"
(`docs-osc113-aws-peer-pods.txt:934`; the verification output shows `kata`
appearing right after the bare-metal KataConfig install,
`docs-osc113-bare-metal.txt:971-979`, and `kata-remote` after the peer-pods
install, `docs-osc113-aws-peer-pods.txt:988-999`). KataConfig is "a custom
resource used to configure and launch OpenShift sandboxed containers"
(`docs-osc113-agent-sandbox.txt:829`), and the kata runtime is "installed by the
OpenShift sandboxed containers Operator" (`docs-osc113-agent-sandbox.txt:823`).

**Option (a) - labelling the operator's RuntimeClass - is what agent-ops does
(`openshell-with-osc.md:47-68`), but we should not copy it:**

- DESIGN decision 4: install operators through OLM and "don't edit
  operator-owned objects". A label on `kata`/`kata-remote` is an edit of an
  operator-owned cluster-scoped object.
- The object can be recreated without our involvement: peer-pods image updates
  go through KataConfig delete + re-create (`docs-osc113-aws-peer-pods.txt:1419`),
  and a KataConfig deletion reboots nodes and rebuilds the runtime payload
  (`docs-osc113-aws-peer-pods.txt:1504`). A recreated class loses the label, and
  sandbox creation then fails closed with "external resource not admitted by
  required labels" (Q1) until someone re-labels by hand.
- agent-ops itself treats the label as fragile: it records an ownership
  annotation, refuses on conflicting labels, and removes both on cleanup
  (`openshell-with-osc.md:49-78`, `openshell-with-osc.md:226-244`).

**Option (b) - our own RuntimeClass (`openshell-kata`, `openshell-kata-remote`)
with the same `handler`, `overhead` and `scheduling` as the operator's - is
recommended:**

- The object is ours: the approval label is in the same manifest (git-tracked,
  idempotent under re-apply), survives operator upgrades and KataConfig
  recreation, and removing OpenShell is a plain `oc delete runtimeclass`.
- RuntimeClass is ordinary cluster-scoped configuration that admins create and
  modify per the OSC docs themselves (overhead edits via `oc apply`,
  `docs-osc113-bare-metal.txt:1078-1099`).
- Same behavior: `handler` selects the same operator-installed runtime, and
  copying `overhead`/`scheduling` keeps scheduling and node capacity accounting
  identical (bare-metal defaults documented at
  `docs-osc113-bare-metal.txt:1037-1051`; eligible-node label at
  `docs-osc113-bare-metal.txt:582-592`).
- Maintenance cost: re-check `handler`/`overhead`/`scheduling` against the live
  operator class after OSC upgrades (`oc get runtimeclass kata -o yaml`) and
  sync our manifest if the platform team tuned it. This is the one real
  downside of (b), and it is cheaper than post-upgrade relabelling under (a).

The manifests are `openshell-kata.yaml` and `openshell-kata-remote.yaml` in this
directory. The class names feed `../config/values/kata.yaml` and
`../config/values/kata-remote.yaml`.

## Q3. Is the runtime class applied to the sandbox pod only, or also to the
supervisor pod?

**Sandbox (workload) pod only, when installed through the installer.**

- The gateway default lands in the Sandbox CR pod template (Q1, Q4), so the
  workload pod runs on Kata.
- The dedicated supervisor pod's runtime class comes from a *different* key,
  `supervisor_runtime_class_name`, which "sandbox creators cannot change, and it
  never inherits the workload class. Empty (default) = omit the field"
  (`config.rs:498-501`). It is applied to the supervisor pod only when nonempty,
  via `with_runtime_class` (`sandbox_runtime.rs:325-333`, wired at
  `driver.rs:3681-3682`).
- The installer's gateway allowlist has no supervisor runtime-class key
  (`install.py:73-96`: `server` allows `workspaceStorageClass`,
  `workspaceDefaultStorageSize`, `defaultRuntimeClassName`,
  `sandboxImagePullSecrets`), and the charts expose no
  `supervisorRuntimeClassName` values key either (helm-chart-0.1.7
  `templates/_helpers.tpl:694` maps only the three legacy keys; nothing in
  `values.yaml` sets a supervisor class). Setting it would require a raw gateway
  TOML override outside the installer (DESIGN decision 2: use the installer,
  don't fork it) - out of scope.

Consequence: supervisor pods (and the gateway) keep running under the cluster
default runtime (runc); only workload pods get the VM boundary. That is the
agent-ops-validated shape: "The workload pod uses the selected Kata
RuntimeClass; the supervisor retains its own runtime configuration"
(`openshell-with-osc.md:95-97`). It also means a kata pod listing by
`spec.runtimeClassName` (`docs-osc113-aws-peer-pods.txt:1679-1693`) will show
workload pods, not supervisor pods, and supervisor pods do not consume kata
overhead. The isolation story is unchanged: the supervisor is trusted OpenShell
code enforcing policy (endpoint, HTTP, executable identity,
`openshell-with-osc.md:191-194`).

## Q4. Does `runtimeClassName` end up in `spec.podTemplate.spec` of the Sandbox CR?

**Yes.** `sandbox_to_k8s_spec` builds the Sandbox CR body with the pod template
at `spec.podTemplate` (`driver.rs:8233-8239`; the CRD requires `podTemplate`,
`driver.rs:8262-8264`), and the runtime class is inserted into that pod spec's
`runtimeClassName` (`driver.rs:8376-8380`). The rendered object is exactly what
is created as the `Sandbox` resource (`driver.rs:2770-2795`), and admission
reads `rendered["spec"]["podTemplate"]["spec"]` (`driver.rs:2267-2272`).
Warm pools render the same shape (`warm_pool.rs:171-190`), so prewarmed
runtimes carry the class too.

The Red Hat Agent Sandbox CRD accepts it: `sandboxes.agents.x-k8s.io` serves
`v1beta1` (storage version) with `spec.podTemplate`
(`../bundle/manifests/agents.x-k8s.io_sandboxes.yaml:37`) and
`spec.podTemplate.spec.runtimeClassName` (same file, `:2831`). The OSC docs use
the same field: "Red Hat build of Agent Sandbox integrates OpenShift sandboxed
containers through the runtimeClassName field. When you create a Sandbox custom
resource (CR), specify the runtime class in the pod template"
(`docs-osc113-agent-sandbox.txt:360`; example at
`docs-osc113-agent-sandbox.txt:534-543`).

## Q5. `kata` vs `kata-remote` for OpenShell

The OpenShell sandbox boundary probes Landlock and seccomp user-notification
**inside the guest kernel** - Landlock ABI 3+ and nested seccomp
user-notification with `SECCOMP_IOCTL_NOTIF_ADDFD` are required and "the sandbox
actively probes these operations before admitting the workload"
(support-matrix.mdx:175-190; the sandbox "must pass its Landlock and seccomp
qualification", runtimes.mdx:149). With Kata, that kernel is the kata guest
kernel, not the RHCOS node kernel.

**Validated (`kata`, bare metal):** agent-ops passed end to end on OpenShift
4.22.22, OSC operator 1.13.1 and Red Hat build of Agent Sandbox 0.9.0 "using the
`kata` RuntimeClass", with the workload under `restricted-v2` without added
capabilities (`openshell-with-osc.md:196-201`). That validation covered the
guest-kernel probes (sandbox create + `uname -r` guest kernel,
`openshell-with-osc.md:101-145`) and the binary-aware network policy checks
(curl allowed / Python denied with audit events, `openshell-with-osc.md:147-188`).

**Untested for `kata-remote` (peer pods):** "Peer pods (`kata-remote`), GPU
runtimes and other guest kernel combinations need separate validation"
(`openshell-with-osc.md:198-201`). Concretely unvalidated:

- whether the peer-pod pod VM image's guest kernel provides Landlock ABI 3 and
  the required seccomp user-notification/ADDFD behavior - the VM "is created
  through a remote hypervisor" and "acts as a regular pod on the worker node,
  with its corresponding VM running elsewhere"
  (`docs-osc113-agent-sandbox.txt:839-841`), so the guest kernel is whatever the
  pod VM image (AMI) ships, not the node kernel;
- the probe-based admission (task-memory access, `SO_BINDTODEVICE`) and the
  binary-identity network policy behavior inside that remote VM;
- operational behavior across the peer-pod path (ports 15150/9000 between
  workers, `docs-osc113-aws-peer-pods.txt:760-805`; traffic routed via the
  sandbox router, `docs-osc113-agent-sandbox.txt:569`), including cold start and
  overhead accounting.

**What we ship:** DESIGN decision 6 - bare metal uses `kata`, cloud uses
`kata-remote`. Follow the same split here: `openshell-kata.yaml` +
`../config/values/kata.yaml` for bare metal now; `openshell-kata-remote.yaml` +
`../config/values/kata-remote.yaml` for cloud, but treat it as needing its own
validation pass (cluster tests, DESIGN decision 10) before relying on it in
production. Note for the chart-version question: releases from 0.1.3 onward
include the pre-5.19 legacy-kernel fixes (NVIDIA/OpenShell#4150,
`install.py:50-53`), which relaxes *some* guest-kernel requirements for older
kernels, but the Landlock ABI 3 requirement above stands (support-matrix.mdx:182).

---

## Steps, in order

One runtime class per gateway (DESIGN decision 6). `defaultRuntimeClassName` is
a gateway-wide default applied when the create request does not specify a class
(helm-chart-0.1.7 `values.yaml:467-472`; `config.rs:493-497`); per-sandbox
selection needs `allow_driver_config`, which stays disabled
(`openshell-with-osc.md:95-99`; runtimes.mdx:100-113).

1. **KataConfig done first.** Bare metal:
   `oc apply -f ../operators/sandboxed-containers/10-kataconfig-baremetal.yaml`.
   Cloud/AWS: peer-pods prerequisites and credentials first
   (`../operators/README.md`, "Peer pods on AWS"), then
   `11-kataconfig-peerpods.yaml`. The KataConfig install reboots all selected
   workers (10-60+ minutes; `docs-osc113-bare-metal.txt:930`,
   `docs-osc113-aws-peer-pods.txt:938`). Wait until `oc get kataconfig` shows
   the KataNodes installed and `InProgress` False without a reason
   (`docs-osc113-bare-metal.txt:963-969`).
2. **RuntimeClass check.** `oc get runtimeclass` - expect `kata` (bare metal,
   `docs-osc113-bare-metal.txt:971-979`) or `kata-remote` (cloud,
   `docs-osc113-aws-peer-pods.txt:988-999`). Record the live
   handler/overhead/scheduling:
   `oc get runtimeclass kata -o yaml` (resp. `kata-remote`). Apply our class
   with matching fields:
   `oc apply -f kata/openshell-kata.yaml` (resp. `kata/openshell-kata-remote.yaml`;
   for kata-remote, uncomment overhead/scheduling copied from the live object
   first). Confirm the label:
   `oc get runtimeclass openshell-kata -o jsonpath='{.metadata.labels.openshell\.ai/sandbox-attachable}'`.
3. **Add the values file to the installer config's `values_files`.** In the
   private copy of the installer config (not the checked-in one), set
   `"gateway": { ..., "values_files": ["config/values/kata.yaml"] }` - paths
   resolve relative to the config file (`install.py:336`). The overlay merges
   in listed order, later files winning for scalars (`install.py:331-340`),
   and any key outside the allowlist fails the run (`install.py:99-113`).
   `../config/README.md` documents the two configs; the Kata overlay is the
   "values overlay added later" it mentions.
4. **Install.** Run the installer as in `../installer/UPSTREAM-README.md`
   (`install.py --config <config.json>`; it writes the merged values and calls
   `helm --values`, `install.py:1554-1564`). A `--check` run first catches
   values-file validation errors before anything is applied.
5. **Verify.** Create a sandbox (`openshell sandbox create ... -- sleep infinity`),
   then:

   ```shell
   oc get pod <sandbox-pod> -n <sandbox-namespace> \
     -o jsonpath='{.spec.runtimeClassName}'
   # expect: openshell-kata (or openshell-kata-remote)
   ```

   Same check as agent-ops (`openshell-with-osc.md:114-122`) and the OSC
   Sandbox verification (`docs-osc113-agent-sandbox.txt:564`). Optional:
   `openshell sandbox exec <sandbox> -- uname -r` for the guest kernel and the
   DMI boundary check (`openshell-with-osc.md:125-145`). On RHEL nodes the guest
   can boot the same kernel build as the node (seen in our nested-virt test), so
   rely on the pod's `runtimeClassName` and the DMI check, not a differing
   `uname -r`. RuntimeClass changes
   apply to *newly created* sandboxes only (`openshell-with-osc.md:95`,
   `openshell-with-osc.md:209`).

### Running `kata` and `kata-remote` side by side

Two gateways, one per runtime, in separate namespaces (DESIGN decision 6):

- Install the OSC operator once (one Subscription per cluster). One KataConfig
  per runtime, and never apply both variants together
  (`../operators/README.md`, "Apply order"): a bare-metal cluster runs `kata`,
  a cloud cluster runs `kata-remote`.
- On a cluster where both classes exist (e.g. bare metal with the optional
  `kata-nvidia-gpu` sibling, `docs-osc113-bare-metal.txt:971-979`), install a
  second gateway in a different namespace with its own config file whose
  `gateway.values_files` points at the other overlay
  (`../config/values/kata-remote.yaml`) and whose `namespace` differs. Each
  gateway applies its default to the sandboxes it creates (Q1); both classes
  carry the shared approval label, so both gateways pass admission
  (`openshell-with-osc.md:76-78`).

## Version notes (upstream HEAD vs chart 0.1.7 / 0.1.3)

- The code citations are from upstream HEAD. Both shipped charts render
  `server.defaultRuntimeClassName` into the driver config the same way
  (helm-chart-0.1.3 `values.yaml:376-381` / `templates/_helpers.tpl:543`;
  helm-chart-0.1.7 `values.yaml:467-472` / `templates/_helpers.tpl:694`), and
  both default `resourceAdmission.enabled: true` with
  `allowDriverConfig: false` (helm-chart-0.1.3 `values.yaml:411-418`; 0.1.7
  `values.yaml:502-509`), so the Q1 behavior is expected to match. agent-ops
  validated the label requirement empirically on chart 0.1.7
  (`openshell-with-osc.md:9`, `openshell-with-osc.md:90`).
- Neither chart exposes a supervisor runtime-class values key (Q3), so the Q3
  consequence holds for both 0.1.3 and 0.1.7. If a future chart adds one, the
  installer allowlist (`install.py:73-96`) would still need to grow first.
- The resource-admission feature post-dates 0.1.0 (`upgrade/0-1-0.mdx:61`);
  every driver image this repo pins is newer (ODH `v0.1.7-rhaiv.0` interim,
  RHOAI 3.6 GA images), so the label check is active in both configurations.
  Keep the label regardless of chart/driver version - the driver, not the
  chart, enforces it.
