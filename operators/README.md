# Operators: OpenShift sandboxed containers (OSC 1.13) and Red Hat build of Agent Sandbox 0.9

Day-0 operator manifests for OpenShell on OpenShift 4.22 (DESIGN.md). Sources:
the v4.22 `redhat-operators` catalog render (`catalog-channels.txt`, from
`registry.redhat.io/redhat/redhat-operator-index:v4.22`) and the OSC 1.13 docs
(`docs-osc113-bare-metal.txt`, `docs-osc113-aws-peer-pods.txt`,
`docs-osc113-agent-sandbox.txt` in `../`, i.e.
the research workspace root (not published; see `docs/SOURCES.md`)).

## What was chosen, and why

| Operator | Channel | startingCSV | Reason |
|---|---|---|---|
| sandboxed-containers-operator | `stable` | `sandboxed-containers-operator.v1.13.1` | `stable` is the package default channel and its head bundle is 1.13.1 (no other entry replaces it); 1.13.x is the target OSC release (DESIGN.md). Evidence: `catalog-channels.txt` (olm.package `defaultChannel: stable`; olm.channel `stable` head `sandboxed-containers-operator.v1.13.1`). The docs install uses the same channel and CSV: `docs-osc113-bare-metal.txt:522,527`. |
| agent-sandbox-operator | `preview-0.9` | `agent-sandbox-operator.v0.9.0` | `preview-0.9` is the package default channel and the only channel; its head (and only bundle) is 0.9.0. Evidence: `catalog-channels.txt`. DESIGN.md also records Agent Sandbox 0.9.0 on `preview-0.9`. |

Both subscriptions use `installPlanApproval: Manual`. For OSC the docs example
shows `Automatic` (`docs-osc113-bare-metal.txt:523`) but the AWS guide
recommends Manual for upgrades needing permission review
(`docs-osc113-aws-peer-pods.txt:699,709`); Agent Sandbox offers Manual as the
review-first option (`docs-osc113-agent-sandbox.txt:505`). Manual also matches
DESIGN.md decision 4: nothing reboots or upgrades nodes unattended.

## Apply order

Never apply a KataConfig and the peer-pods variants at the same time: one
KataConfig per runtime. Bare metal: `10-kataconfig-baremetal.yaml`. Cloud/AWS:
`peer-pods-cm` first (see below), then `11-kataconfig-peerpods.yaml`.

```shell
cd repo/operators

# 1. OSC operator
oc apply -f sandboxed-containers/00-namespace.yaml
oc apply -f sandboxed-containers/01-operatorgroup.yaml
oc apply -f sandboxed-containers/02-subscription.yaml
# 2. Approve the OSC InstallPlan (see below), wait for the CSV
# 3. KataConfig - bare metal
oc apply -f sandboxed-containers/10-kataconfig-baremetal.yaml
#    ... or peer pods on AWS:
#    oc apply -f <peer-pods-cm from README section below>
#    oc apply -f sandboxed-containers/11-kataconfig-peerpods.yaml
#    (12-peer-pods-secret.template.yaml is a commented template; see below)

# 4. Agent Sandbox operator (independent of steps 1-3)
oc apply -f agent-sandbox/00-namespace.yaml
oc apply -f agent-sandbox/01-operatorgroup.yaml
oc apply -f agent-sandbox/02-subscription.yaml
# 5. Approve the Agent Sandbox InstallPlan, wait for the CSV
```

## Approving InstallPlans

With `installPlanApproval: Manual`, OLM creates an InstallPlan that waits for a
human (OLM docs: `oc get installplan`). Approve the first one per operator:

```shell
oc get installplan -n openshift-sandboxed-containers-operator
oc patch installplan <install-plan-name> \
  -n openshift-sandboxed-containers-operator \
  --type merge --patch '{"spec":{"approved":true}}'

oc get installplan -n agent-sandbox-system
oc patch installplan <install-plan-name> \
  -n agent-sandbox-system \
  --type merge --patch '{"spec":{"approved":true}}'
```

## Waiting for the CSVs

```shell
oc get csv -n openshift-sandboxed-containers-operator -w
# Succeeded: sandboxed-containers-operator.v1.13.1

oc get csv -n agent-sandbox-system -w
# Succeeded: agent-sandbox-operator.v0.9.0
```

## KataConfig: the node-reboot warning

Creating the KataConfig CR reboots **all** selected worker nodes via
MachineConfig; the reboot takes from 10 to more than 60 minutes depending on
deployment size and hardware (`docs-osc113-bare-metal.txt:930`,
`docs-osc113-aws-peer-pods.txt:938`). Deleting the CR reboots them again
(`docs-osc113-aws-peer-pods.txt:1504`). The kata runtime is delivered as the
sandboxed containers RHCOS extension enabled through MachineConfig resources
(`docs-osc113-bare-metal.txt:406`). Therefore:

- Do not create the KataConfig while workers run critical workloads
  (`docs-osc113-bare-metal.txt:930`).
- With `checkNodeEligibility: true` (bare metal), label eligible nodes with
  `feature.node.kubernetes.io/runtime.kata=true` first, ideally via NFD
  (`docs-osc113-bare-metal.txt:582-592`).
- OpenShell gateways should not be scheduled onto nodes until `oc get kataconfig`
  reports the KataNodes installed and `InProgress` False without a reason
  (`docs-osc113-bare-metal.txt:969`).
- Peer-pods image updates also happen through KataConfig delete + re-create
  (`docs-osc113-aws-peer-pods.txt:1419`).

## Verifying the install

```shell
# Runtime classes (bare metal: kata; AWS: kata-remote)
oc get runtimeclass
# docs-osc113-bare-metal.txt:971-979; kata-remote example:
# docs-osc113-aws-peer-pods.txt:995

# KataConfig status
watch "oc describe kataconfig | sed -n /^Status:/,/^Events/p"
# docs-osc113-bare-metal.txt:963-969

# Agent Sandbox API: sandboxes.agents.x-k8s.io CRD, served version v1beta1
oc get crd sandboxes.agents.x-k8s.io \
  -o jsonpath='{.spec.versions[*].name}'
# Expect at least: v1beta1 (DESIGN.md; Sandbox CR example
# docs-osc113-agent-sandbox.txt:534-535)
# Extension CRDs installed by the operator: SandboxTemplate, SandboxWarmPool,
# SandboxClaim (docs-osc113-agent-sandbox.txt:808-809)
oc get crd | grep agents.x-k8s.io

# Sandbox router in the operator namespace
oc get deployment sandbox-router-deployment -n agent-sandbox-system
# docs-osc113-agent-sandbox.txt:595
```

## Peer pods on AWS (`kata-remote`) - prerequisites and keys

Before `11-kataconfig-peerpods.yaml`, on AWS:

1. Open ports 15150 and 9000 between worker security groups
   (`docs-osc113-aws-peer-pods.txt:760-805`).
2. Create the `peer-pods-cm` ConfigMap in
   `openshift-sandboxed-containers-operator` **before** the KataConfig CR
   (`docs-osc113-aws-peer-pods.txt:860-915`). Keys (doc example
   `docs-osc113-aws-peer-pods.txt:870-891`):

   | Key | Meaning (doc lines 895-911) |
   |---|---|
   | `CLOUD_PROVIDER` | `aws` |
   | `VXLAN_PORT` | `9000` |
   | `PROXY_TIMEOUT` | e.g. `8m` |
   | `PODVM_INSTANCE_TYPE` | default pod VM instance type, e.g. `t3.medium` |
   | `PODVM_INSTANCE_TYPES` | allowed types, comma-separated |
   | `PODVM_AMI_ID` | populated by KataConfig from cluster credentials; set only for a custom AMI |
   | `AWS_REGION` | cluster region |
   | `AWS_SUBNET_ID` | worker subnet |
   | `AWS_VPC_ID` | VPC |
   | `AWS_SG_IDS` | security group IDs, comma-separated |
   | `TAGS` | `key=value` pairs for pod VM cost tracking |
   | `PEERPODS_LIMIT_PER_NODE` | default 10 |
   | `ROOT_VOLUME_SIZE` | pod VM root volume GB, min 6 |
   | `DISABLECVM` | `true` (non-confidential peer pods) |

   Verify after install: `oc get configmap peer-pods-cm -n
   openshift-sandboxed-containers-operator -o yaml` and check `PODVM_AMI_ID`
   is populated (`docs-osc113-aws-peer-pods.txt:1034-1050`).

3. Credentials - use the OSC 1.13 documented methods first
   (`docs-osc113-aws-peer-pods.txt:419-431`):
   - **STS-mode clusters: IRSA.** Create an IAM role that trusts the cluster's
     OIDC provider, attach the peer-pod EC2/image policies, then set the role
     ARN as the `ROLEARN` env on the Subscription
     (`docs-osc113-aws-peer-pods.txt:419-431` flow, with the Subscription env
     example at `docs-osc113-aws-peer-pods.txt:696-705`; commented block in
     `sandboxed-containers/02-subscription.yaml`). The operator creates the
     credentials secret itself from the role ARN and the projected
     ServiceAccount token (`docs-osc113-aws-peer-pods.txt:423-425`).
   - **Non-STS clusters: Cloud Credential Operator.** "the Cloud Credential
     Operator handles credentials automatically and no additional configuration
     is needed" (`docs-osc113-aws-peer-pods.txt:421`).
   - **Legacy fallback only:** `sandboxed-containers/12-peer-pods-secret.template.yaml`
     keeps the old static `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` secret as
     a commented template with placeholders - for a non-STS cluster where CCO
     runs in manual mode and no role ARN can be used. OSC 1.13 itself does not
     ship a static credentials secret (`docs-osc113-aws-peer-pods.txt:419-431`);
     never commit real values (DESIGN.md decision 7).

## Not from Red Hat

Nothing in this directory: both operators come from the Red Hat catalog via OLM
Subscriptions (DESIGN.md decisions 1 and 4). The non-Red Hat OpenShell charts
and ODH images are tracked in DESIGN.md, not here.
