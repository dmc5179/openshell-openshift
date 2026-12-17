# Runbook — Kata (OpenShift sandboxed containers) on AWS with nested virtualization

Technology Preview procedure for running OpenShell sandboxes on the `kata` runtime (OpenShift sandboxed containers,
OSC 1.13) on an AWS OpenShift 4.22 cluster, using **nested virtualization on a virtual EC2 instance** — not peer pods,
not physical bare metal. Companion to [runbook-connected.md](runbook-connected.md) §1.3 and [../kata/README.md](../kata/README.md).

**Ready-to-apply files:** [../kata/aws-nested/](../kata/aws-nested/README.md) (MachineSet generator, OSC Subscription,
KataConfig, RuntimeClass). Also tested with OSC 1.14.0 (2026-12-16, antigravity-sandbox modes 3 and 4); on 1.14.0 raise the
operator controller memory limit (§5).

Facts cite the Red Hat OpenShift sandboxed containers 1.13 documentation by title and section (the
*Deploying OpenShift sandboxed containers on bare-metal servers*, *Deploying OpenShift sandboxed containers on AWS*
and *Deploying Red Hat build of Agent Sandbox* guides). AWS facts cite docs.aws.amazon.com by URL; anything
unconfirmed is **UNVERIFIED**. Observations from our own test run are marked "observed in our test
(OpenShift 4.22, OSC 1.13.1, 2026-12)". Placeholders: `<infra-id>`, `<region>`, `<az>`, `<instance-id>`, `<kata-node>`.

## 1. Support status — read before you start

- **OSC 1.13 platform "Amazon Web Services nested" is Technology Preview** on OCP 4.19.38+, 4.20.29+, 4.21.24+,
  4.22.11+; GPU: No (OSC 1.13, *Deploying OpenShift sandboxed containers on bare-metal servers*, §2.2 "Plan your
  isolated workloads deployment", Table 2.2 "Feature availability by OpenShift Container Platform version"; TP scope
  note in §2.3). The only AWS-nested prerequisite stated: "After you deploy the EC2 instance or
  cluster in Amazon Web Services, you must enable nested virtualization" (same doc, §2.2).
- **Agent Sandbox does not cover this combination.** Its support matrix lists AWS only with `runc` and `kata-remote`;
  plain `kata` appears only under "Bare metal" (Red Hat build of Agent Sandbox, §2.2 "Plan your Red Hat build of Agent
  Sandbox deployment", Table 2.1 "Supported platforms and runtimes by OpenShift Container Platform version";
  "Use kata-remote for cloud deployments or kata for bare metal deployments", §4.2 "Create a sandbox with
  hardware-level isolation"). Testing Agent Sandbox + `kata` on AWS nested is exploratory — flag results either way.
- Bare metal is not the test path: physical bare metal is too costly for a test node, and whether AWS `.metal` instances
  count as OSC "bare metal" is **undocumented** — the OSC table has separate "Bare metal" (GA) and "Amazon Web Services
  nested" (TP) rows with no `.metal` note, and its glossary defines `kata` for bare-metal deployments only (OSC 1.13
  bare-metal doc, §2.2 Table 2.2 and §2.4 Glossary). Peer pods (`kata-remote`) are GA on AWS but avoid nested
  virtualization — the VM runs elsewhere (OSC 1.13 bare-metal doc, §2.4 Glossary, "Peer pod"). And OSC 1.13 has
  **no dedicated AWS-nested procedure**: follow the bare-metal chapters (OSC operator, KataConfig with
  `enablePeerPods: false`) on a nested-virt-capable worker (see the OSC 1.13 AWS doc,
  https://access.redhat.com/documentation/en-us/openshift_sandboxed_containers/1.13/html-single/deploying_openshift_sandboxed_containers_on_aws/index#osc-compatibility-with-openshift_aws-osc).

## 2. Choose the instance type

Nested virtualization on virtual EC2 instances is a CPU option (`NestedVirtualization=enabled`), Intel x86_64 only — **no
virtual AMD or Graviton**. Families (per the AWS EC2 User Guide "Considerations",
https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/amazon-ec2-nested-virtualization.html#nested-virtualization-considerations):
general purpose M7i, M7i-flex, M7id, M8i, M8i-flex, M8id; compute optimized C7i, C7i-flex, C7id, C8i, C8i-flex, C8id; memory
optimized R7i, R7i-flex, R7id, R8i, R8i-flex, R8id, X8i; storage optimized I7i.

```shell
# Families supporting it in <region> (AWS User Guide, "Find the instance types that support nested
# virtualization"), then availability of the chosen type in <az>:
aws ec2 describe-instance-types --region <region> \
  --filters "Name=processor-info.supported-features,Values=nested-virtualization" \
  --query "InstanceTypes[].InstanceType" --output text | tr '\t' '\n' | cut -d. -f1 | sort -u
# and, per type/zone: aws ec2 describe-instance-type-offerings --region <region> \
#   --location-type availability-zone --filters Name=instance-type,Values=m8i.2xlarge
```

Expected: the families above appear and the chosen type is offered in `<az>`. Why m8i.2xlarge (8 vCPU / 32 GiB): 8th-gen
Intel, nested-virt capable, general purpose, about **US$0.42/h on demand in us-east-2 at test time** (AWS Pricing API
measurement in our test (OpenShift 4.22, OSC 1.13.1, 2026-12) — confirm current pricing). The option costs nothing extra, but enabling it "automatically"
disables Virtual Secure Mode (VSM) per the CLI reference
(https://docs.aws.amazon.com/cli/latest/reference/ec2/modify-instance-cpu-options.html) — irrelevant for Linux kata, relevant
if Windows Credential Guard workloads share the node. Skip `.metal`: more expensive, and its OSC classification is
undocumented (§1).

## 3. Dedicated node: copy a worker MachineSet

Kata reboots every node the KataConfig selects, so the node must be dedicated. Copy the existing worker MachineSet (OCP 4.22
machine management copy-and-modify flow,
https://access.redhat.com/documentation/en-us/openshift_container_platform/4.22/html-single/machine_management/index#machineset-yaml-aws_creating-machineset-aws),
name it `<infra-id>-kata-<az>`, and change only:

| Field | Value | Why |
|---|---|---|
| `providerSpec.value.instanceType` | `m8i.2xlarge` | §2 |
| `spec.replicas` | `1` | one node = one maintenance window, minimal cost |
| `ami`, `subnet`, `securityGroups`, `iamInstanceProfile`, `userDataSecret` | unchanged from the worker MachineSet | the only new variable is the instance type; the node keeps the worker MachineConfigs and cluster networking |
| `spec.template.spec.metadata.labels` | keep `node-role.kubernetes.io/worker: ""`; add `openshell.example/kata: "true"` | the KataConfig pool selector (§6) matches this label; **do not** add a custom role label for your own pool — see §7 |
| `spec.template.spec.taints` | `kata=true:NoSchedule` | keeps pods without a matching toleration off the node; only kata sandboxes land here (§8) |

```shell
oc apply -f <machineset>.yaml                  # namespace openshift-machine-api
oc get machineset -n openshift-machine-api <infra-id>-kata-<az> -w
oc get nodes -L node.kubernetes.io/instance-type,openshell.example/kata
```

Expected: DESIRED/CURRENT/READY 1/1/1 (~5-10 min per the docs; ~4 min observed in our test (OpenShift 4.22, OSC 1.13.1,
2026-12)); one node, `INSTANCE-TYPE m8i.2xlarge`,
label `openshell.example/kata=true`, taint `kata=true:NoSchedule`; it joins the `worker` MachineConfigPool and reaches `Updated`
with the same rendered config as the other workers — no reboot at this stage (observed in our test: 1/1 Updated, same config
hash as the workers).

## 4. Enable nested virtualization on the instance (per instance)

**The MachineSet cannot express this.** The documented `AWSMachineProviderConfig` `providerSpec.value` field set (OCP 4.22
machine management, "Sample YAML for a compute machine set custom resource on AWS", URL in §3) has
no CPU-options field; on our test cluster `oc explain` likewise showed only the opaque object. A replacement Machine (scale-up,
remediation, recreate) comes up **without** the CPU option: re-run this step whenever the node's instance is replaced.

```shell
oc get mhc -n openshift-machine-api   # nothing may select this Machine while it is stopped
oc adm cordon <kata-node> && oc adm drain <kata-node> --ignore-daemonsets --delete-emptydir-data
MACHINE=$(oc get machine -n openshift-machine-api -l machine.openshift.io/cluster-api-machineset=<infra-id>-kata-<az> -o jsonpath='{.items[0].metadata.name}')
IID=$(oc get machine -n openshift-machine-api "$MACHINE" -o jsonpath='{.status.providerStatus.instanceId}')
# Stop -> modify -> start (AWS User Guide, "Configure an existing instance to use nested virtualization"):
aws ec2 stop-instances --region <region> --instance-ids "$IID"
aws ec2 modify-instance-cpu-options --region <region> --instance-id "$IID" --nested-virtualization enabled
aws ec2 start-instances --region <region> --instance-ids "$IID"
# Uncordon and verify (expect: enabled; /dev/kvm present; vmx count > 0):
oc adm uncordon <kata-node>
aws ec2 describe-instances --region <region> --instance-ids "$IID" --query 'Reservations[].Instances[].CpuOptions.NestedVirtualization'
oc debug node/<kata-node> -- chroot / host ls -l /dev/kvm
oc debug node/<kata-node> -- chroot / host grep -c vmx /proc/cpuinfo
```

Expected: `stopped` → `running` with no machine-api replacement; node Ready again; `CpuOptions.NestedVirtualization`
`enabled`; `/dev/kvm` present and `vmx` count > 0 (observed in our test (OpenShift 4.22, OSC 1.13.1, 2026-12): 16 vmx flags,
`kvm_intel` loaded). If the CLI
rejects `--nested-virtualization`, run `aws ec2 modify-instance-cpu-options help` and use the documented flag.
Why safe on a shared cluster: a stopped-but-existing instance keeps its Machine object, and
remediation fires only from a MachineHealthCheck that selects the machine (on our test cluster no MachineHealthCheck selected
worker machines). Observed in our test: no
machine replacement (Machine stayed `Running`, MCPs unchanged), stop → node Ready ~1.5 min. Blast radius: this one instance.

## 5. Install the OSC operator

Own namespace + OperatorGroup + Subscription, per the OSC 1.13 bare-metal install procedure (OSC 1.13, *Deploying OpenShift
sandboxed containers on bare-metal servers*, §3.3 "Install the OpenShift sandboxed containers Operator"; combined manifest
below):

```yaml
kind: Namespace
metadata: { name: openshift-sandboxed-containers-operator }   # no workloads in it
---
kind: OperatorGroup
metadata: { name: sandboxed-containers-operator-group, namespace: openshift-sandboxed-containers-operator }
spec: { targetNamespaces: [openshift-sandboxed-containers-operator] }
---
kind: Subscription
metadata: { name: sandboxed-containers-operator, namespace: openshift-sandboxed-containers-operator }
spec:
  channel: stable
  name: sandboxed-containers-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
  startingCSV: sandboxed-containers-operator.v1.13.1
  installPlanApproval: Manual
```

Apply (`oc apply -f <osc-subscription>.yaml`), then approve **by explicit name, only after checking the plan's contents**:

```shell
oc get installplan -n openshift-sandboxed-containers-operator
oc get installplan <install-plan-name> -n openshift-sandboxed-containers-operator \
  -o jsonpath='{.spec.clusterServiceVersionNames}'  # must list ONLY sandboxed-containers-operator.v1.13.1
oc patch installplan <install-plan-name> -n openshift-sandboxed-containers-operator --type merge --patch '{"spec":{"approved":true}}'
oc get csv -n openshift-sandboxed-containers-operator -w   # expect Succeeded
```

Expected: one InstallPlan for OSC 1.13.1; CSV `Succeeded` within minutes (observed in our test (OpenShift 4.22, OSC 1.13.1,
2026-12): approved → Succeeded in 16 s). **Never approve other pending InstallPlans** in the namespace — our test run left
8 other pending plans untouched.
> **OSC 1.14.0: raise the controller memory limit.** On a 9-node cluster with RHOAI, Dev Spaces and GPU operators, the
> 1.14.0 controller-manager was OOMKilled at its default 256Mi limit right after leader election; the KataConfig never
> reconciled and its status stayed empty (antigravity-sandbox, 2026-12-16). `spec.config.resources` on the Subscription
> with a 1Gi limit fixed it (steady state ~465Mi with ~1,200 ClusterServiceVersions). Memory grows with the cluster-wide
> CSV count; ~6,000 CSVs have needed 4Gi. [../kata/aws-nested/osc-subscription.yaml](../kata/aws-nested/osc-subscription.yaml)
> carries the override.

Why `Manual`: KataConfig rollouts reboot nodes, so a human must see each upgrade; the OSC 1.13 AWS doc's subscription example
also sets `installPlanApproval: Manual` (recommended there for STS deployments; OSC 1.13, *Deploying OpenShift sandboxed
containers on AWS*, §3.3 "Install the OpenShift sandboxed containers Operator").

## 6. KataConfig scoped to the kata node

```yaml
apiVersion: kataconfiguration.openshift.io/v1
kind: KataConfig
metadata: { name: example-kataconfig }
spec:
  enablePeerPods: false       # plain kata, not peer pods (OSC 1.13 bare-metal doc, §4.1 "Create the KataConfig custom resource")
  checkNodeEligibility: true  # requires feature.node.kubernetes.io/runtime.kata=true on the node
                              # (OSC 1.13 bare-metal doc, §3.4.1 "Create a NodeFeatureDiscovery custom resource");
                              # without an NFD rule that sets it,
                              # label the known-eligible node by hand (see note below)
  kataConfigPoolSelector:
    matchLabels: { openshell.example/kata: "true" }   # the MachineSet label from §3
```

> **Live finding — node eligibility label.** With `checkNodeEligibility: true` the operator only installs on nodes labelled
> `feature.node.kubernetes.io/runtime.kata=true`. NFD alone did not set it (no NodeFeatureRule for it), and the operator
> logged "no Nodes with required labels found. Is NFD running?" until the known-eligible node was labelled by hand, as the
> docs allow for selected nodes (OSC 1.13 bare-metal doc, §3.4.1):
> `oc label node <kata-node> feature.node.kubernetes.io/runtime.kata=true`. Install then took about 3.5 minutes, one reboot.

Fields and the selector note ("If you have applied node labels to install kata on specific nodes") come from the documented
KataConfig example in §4.1 "Create the KataConfig custom resource" (its `kataConfigPoolSelector` block). It is a
**node-label** selector: only the labelled node
receives the kata payload and reboots; all other workers are untouched. The CRD exists only after the
operator installs, so dry-run then apply:

```shell
oc apply --dry-run=server -f <kataconfig>.yaml && oc apply -f <kataconfig>.yaml
watch "oc describe kataconfig | sed -n /^Status:/,/^Events/p"
oc get mcp kata-oc        # the pool the OSC operator itself creates and manages
oc get runtimeclass       # a new `kata` class appears next to the pre-existing ones
```

Expected: the KataConfig reboots **only** the selected node, via MachineConfig. Duration: **10 to more than 60 minutes** per
the docs (OSC 1.13 bare-metal doc, §4.1; our run's completion number was not recorded — use the documented window). Done
when `kataNodes` all show `installed` and condition `InProgress` is False without a reason (§4.1, monitoring step); `kata-oc` shows
`UPDATED True` (§7.4 "Enable CRI-O debug logs" monitors `oc get mcp kata-oc`) and the `kata` RuntimeClass exists (§4.1,
verification step).

## 7. Pool pitfalls — before creating or deleting any MachineConfigPool

> **Do not give the kata node a second custom pool.** With `kataConfigPoolSelector` set, OSC creates and manages its
> **own** MachineConfigPool `kata-oc` (the OSC 1.13 bare-metal doc monitors this operator-created pool with
> `oc get mcp kata-oc`, §7.4 "Enable CRI-O debug logs"). If the MachineSet adds a custom
> `node-role.kubernetes.io/<x>` label and a custom MCP selects it, the node sits in two custom pools and the Machine
> Config Operator stops reconciling. This runbook's corrected design: skip your own MCP
> entirely — keep the node in the `worker` pool, add only `openshell.example/kata=true`, and let `kata-oc` own the kata payload.

> **Never delete a custom MCP that still has nodes.** Deleting a pool garbage-collects its rendered config — still the
> node's `currentConfig` — so the Machine Config Daemon goes Degraded and the worker pool follows. Live incident in our test
> (OpenShift 4.22, OSC 1.13.1, 2026-12): deleting
> the custom `kata` MCP left the node pointing at a deleted `rendered-kata-…` config; MCD Degraded, worker pool Degraded 5/6
> for ~5 min; recreating the pool re-rendered the same config and the node recovered.

> **To retire a pool safely**: repoint its `nodeSelector` to an unused label, wait for
> the `worker` pool to absorb the node and go `Updated`, then delete the now-empty pool (learned in our test). Do **not**
> rely on removing node role labels alone: Machine `spec.metadata.labels` are synced back to the Node by the machine API, so
> a template label reappears — change the MachineSet template, not just the Node.

## 8. RuntimeClass `openshell-kata` and the taint toleration

Create **your own** RuntimeClass instead of labelling the operator-owned `kata` object (the label is lost if the operator
recreates the class; `../kata/README.md` Q2). It must carry the fixed approval label `openshell.ai/sandbox-attachable: "true"` —
the OpenShell driver's resource admission denies any RuntimeClass in the sandbox pod template without it (`../kata/README.md` Q1) —
and mirror the operator's `handler`/`overhead`/`scheduling` (OSC 1.13 bare-metal doc, §4.1.1 "Pod VM resource requirements"). The OpenShell 0.1.7 chart has
**no sandbox-pod toleration knob**: its `nodeSelector`/`tolerations` values apply to the gateway pod only,
so the `kata=true:NoSchedule` taint from §3 must be tolerated at the **class** level via `scheduling.tolerations` — appended
to every pod using the class during admission (semantics per `oc explain runtimeclass.scheduling`):

```yaml
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata: { name: openshell-kata, labels: { openshell.ai/sandbox-attachable: "true" } }
handler: kata
overhead: { podFixed: { memory: "500Mi", cpu: "500m" } }   # OSC 1.13 bare-metal doc, §4.1.1
scheduling:
  nodeSelector: { feature.node.kubernetes.io/runtime.kata: "true" }   # set by §6
  tolerations: [ { key: kata, operator: Equal, value: "true", effect: NoSchedule } ]
```

The file in [../kata/aws-nested/runtimeclass-openshell-kata.yaml](../kata/aws-nested/runtimeclass-openshell-kata.yaml)
differs in two tested ways: it selects the node by the pool label `openshell.example/kata: "true"` (set by the
MachineSet, so it doesn't depend on the eligibility label), and its overhead is 250m/350Mi, copied from the operator's
`kata` class on OSC 1.14.0. Re-sync the overhead after operator upgrades (`oc get runtimeclass kata -o jsonpath='{.overhead}'`).

Apply **after** the KataConfig completes (ordering: `../kata/README.md` "Steps, in order"), then point the gateway at it via
the installer values overlay (`server.defaultRuntimeClassName: openshell-kata`, `../config/values/kata.yaml`; installer
allowlist `../installer/install.py:73-96`) and run the installer `--check` first. Expected: the class exists with the label; every
pod using it gets the eligible-node selector and the taint toleration, so kata sandboxes schedule onto the dedicated node with
zero per-sandbox changes.

```shell
oc apply -f <runtimeclass>.yaml
oc get runtimeclass openshell-kata -o jsonpath='{.metadata.labels.openshell\.ai/sandbox-attachable}'   # true
```

## 9. Tests and cleanup

### Cleanup (order matters)

Tested order (our test, OpenShift 4.22, OSC 1.13.1): remove the node first, so deleting the KataConfig reboots nothing.
Use fully qualified resource names (`machinesets.machine.openshift.io`) if ACM is installed, because it shadows the short names.

1. **Turn off the eligibility check** — `oc patch kataconfig example-kataconfig --type merge -p
   '{"spec":{"checkNodeEligibility":false}}'`. With `checkNodeEligibility: true` and no node left carrying
   `feature.node.kubernetes.io/runtime.kata=true`, the operator fails every reconcile with "no Nodes with required
   labels found. Is NFD running?" before it reaches the deletion path, and the KataConfig stays on its finalizer
   indefinitely. In our test, patching it after the fact released the finalizer in about 25 s.
2. **MachineSet** — `oc delete machinesets.machine.openshift.io <infra-id>-kata-<az> -n openshift-machine-api`. This
   deletes the Machine, the EC2 instance and its root volume, and stops the billing. The `kata-oc` pool drops to 0
   machines; the worker and master pools don't change.
3. **KataConfig** — `oc delete kataconfig example-kataconfig`. With no node in the pool there is nothing to reboot. The
   operator removes MCP `kata-oc`, MC `50-enable-sandboxed-containers-extension` and the `kata` RuntimeClass.
4. **Leftover MachineConfigs** — the operator leaves the unowned `97-kata-oc-generated-kubelet` and
   `98-kata-oc-generated-kubelet`. Check with `oc get mc -l machineconfiguration.openshift.io/role=kata-oc`, then delete
   them by name. No pool selects them any more, so no node changes.
5. **RuntimeClass** — `oc delete runtimeclass openshell-kata`, and remove the gateway values overlay so new sandboxes
   revert to runc.
6. **OSC operator** — delete the Subscription, CSV `sandboxed-containers-operator.v1.13.1`, OperatorGroup and namespace
   `openshift-sandboxed-containers-operator`. OLM leaves the CRDs (`kataconfigs.kataconfiguration.openshift.io`,
   `peerpods.confidentialcontainers.org`); delete them last, after checking that each has no remaining CRs.
7. **Check** — `oc get machinesets.machine.openshift.io,mcp` shows only the original sets and pools, `oc get runtimeclass`
   is back to its pre-test state, and the worker pool's rendered config name hasn't changed.

The documented order (KataConfig first, then the operator, then the node) also works. Deleting the KataConfig while the
node exists reboots it once more (10-60+ min per the OSC 1.13 bare-metal doc, §6.2 "Delete the KataConfig custom
resource"; warning in `runbook-connected.md` §1.3). Never delete the KataConfig while sandboxes run on the node.

## Live test results

Observed in our test (OpenShift 4.22, FIPS, OSC 1.13.1, one `m8i.2xlarge` Kata node with nested virtualization,
OpenShell 0.1.7, 2026-12). 20 checks passed and none failed.

| Check | Result |
|---|---|
| Sandbox start on `openshell-kata` | Ready in 26 s; pod `runtimeClassName: openshell-kata`, scheduled on the Kata node |
| Guest boundary | 5 processes visible, PID 1 is the sandbox init; DMI unreadable in the guest; FIPS=1, Seccomp=2 |
| Lifecycle | create, Ready, SCC `restricted-v2`, workspace PVC Bound, delete: PASS |
| CA trust | HTTPS to the cluster ingress: HTTP 200 |
| Egress policy | denied host refused (curl rc=7), allowed host HTTP 200, with supervisor `NET:` deny lines |
| MaaS end to end | chat completion HTTP 200; no API key visible inside the sandbox |

Notes:

- **Selecting the runtime class.** OpenShell 0.1.7 has no per-sandbox runtime class (the CLI has no flag and
  driver config is off), so the test set `server.defaultRuntimeClassName=openshell-kata` with a temporary
  `helm upgrade --reuse-values` and rolled it back afterwards. Every sandbox the gateway creates while that value is
  set runs under Kata.
- **The guest kernel version matches the node.** OSC on RHEL boots the same RHEL kernel build in the guest, so
  `uname -r` inside the sandbox prints the node's version and does not prove VM isolation. Use the pod's
  `runtimeClassName` and node placement, the process view and the DMI check instead.
- **Not measured:** cold-start and memory compared with runc. Agent Sandbox with `kata` on AWS is outside the
  documented support matrix (§1); treat these results as a test-environment observation.
- **After a node or cluster power cycle**, OpenShell 0.1.7 sandboxes don't come back on their own: the pod is gone
  and the Sandbox CR shows `Suspended=True (PodTerminated)`. Run `openshell sandbox list`, then `openshell sandbox start
  <name>` (phase Stopped) or `openshell sandbox resume <name>` (phase Suspended). Both are a cold restart on the same
  workspace PVC with the same policy; no memory state is restored. In our test the sandbox was Ready about 8 s after
  `start`, with its workspace files and egress policy intact.
