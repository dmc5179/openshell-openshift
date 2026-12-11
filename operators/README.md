# Operators: OpenShift sandboxed containers (OSC 1.13) and Red Hat build of Agent Sandbox 0.9

Day-0 operator manifests for OpenShell on OpenShift 4.22 (docs/reference/design.md). Sources:
the v4.22 `redhat-operators` catalog render (`catalog-channels.txt`, from
`registry.redhat.io/redhat/redhat-operator-index:v4.22`) and the OSC 1.13
documentation: *Deploying OpenShift sandboxed containers on bare-metal
servers* (below: "bare-metal guide"), *Deploying OpenShift sandboxed
containers on AWS* ("AWS guide"), and *Red Hat build of Agent Sandbox*
("Agent Sandbox docs"), all on docs.redhat.com.

## What was chosen, and why

| Operator | Channel | startingCSV | Reason |
|---|---|---|---|
| sandboxed-containers-operator | `stable` | `sandboxed-containers-operator.v1.13.1` | `stable` is the package default channel and its head bundle is 1.13.1 (no other entry replaces it); 1.13.x is the target OSC release (docs/reference/design.md). Evidence: `catalog-channels.txt` (olm.package `defaultChannel: stable`; olm.channel `stable` head `sandboxed-containers-operator.v1.13.1`). The docs install uses the same channel and CSV (bare-metal guide). |
| agent-sandbox-operator | `preview-0.9` | `agent-sandbox-operator.v0.9.0` | `preview-0.9` is the package default channel and the only channel; its head (and only bundle) is 0.9.0. Evidence: `catalog-channels.txt`. docs/reference/design.md also records Agent Sandbox 0.9.0 on `preview-0.9`. |

Both subscriptions use `installPlanApproval: Manual`. For OSC the docs example
shows `Automatic` (bare-metal guide) but the AWS guide
recommends Manual for upgrades needing permission review
(AWS guide); Agent Sandbox offers Manual as the
review-first option (Agent Sandbox docs). Manual also matches
docs/reference/design.md decision 4: nothing reboots or upgrades nodes unattended.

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
deployment size and hardware (bare-metal guide,
AWS guide). Deleting the CR reboots them again
(AWS guide). The kata runtime is delivered as the
sandboxed containers RHCOS extension enabled through MachineConfig resources
(bare-metal guide). Therefore:

- Do not create the KataConfig while workers run critical workloads
  (bare-metal guide).
- With `checkNodeEligibility: true` (bare metal), label eligible nodes with
  `feature.node.kubernetes.io/runtime.kata=true` first, ideally via NFD
  (bare-metal guide).
- OpenShell gateways should not be scheduled onto nodes until `oc get kataconfig`
  reports the KataNodes installed and `InProgress` False without a reason
  (bare-metal guide).
- Peer-pods image updates also happen through KataConfig delete + re-create
  (AWS guide).

## Verifying the install

```shell
# Runtime classes (bare metal: kata; AWS: kata-remote)
oc get runtimeclass
# Sources: bare-metal guide; kata-remote example: AWS guide

# KataConfig status
watch "oc describe kataconfig | sed -n /^Status:/,/^Events/p"
# Source: bare-metal guide

# Agent Sandbox API: sandboxes.agents.x-k8s.io CRD, served version v1beta1
oc get crd sandboxes.agents.x-k8s.io \
  -o jsonpath='{.spec.versions[*].name}'
# Expect at least: v1beta1 (docs/reference/design.md; Sandbox CR example in the
# Agent Sandbox docs)
# Extension CRDs installed by the operator: SandboxTemplate, SandboxWarmPool,
# SandboxClaim (Agent Sandbox docs)
oc get crd | grep agents.x-k8s.io

# Sandbox router in the operator namespace
oc get deployment sandbox-router-deployment -n agent-sandbox-system
# Source: Agent Sandbox docs
```

## Peer pods on AWS (`kata-remote`) - prerequisites and keys

Before `11-kataconfig-peerpods.yaml`, on AWS:

1. Open ports 15150 and 9000 between worker security groups
   (AWS guide).
2. Create the `peer-pods-cm` ConfigMap in
   `openshift-sandboxed-containers-operator` **before** the KataConfig CR
   (AWS guide). Keys (doc example):

   | Key | Meaning (doc example) |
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
   is populated (AWS guide).

3. Credentials - use the OSC 1.13 documented methods first
   (AWS guide):
   - **STS-mode clusters: IRSA.** Create an IAM role that trusts the cluster's
     OIDC provider, attach the peer-pod EC2/image policies, then set the role
     ARN as the `ROLEARN` env on the Subscription
     (the AWS guide flow, with the Subscription env
     example in the guide; commented block in
     `sandboxed-containers/02-subscription.yaml`). The operator creates the
     credentials secret itself from the role ARN and the projected
     ServiceAccount token (AWS guide).
   - **Non-STS clusters: Cloud Credential Operator.** "the Cloud Credential
     Operator handles credentials automatically and no additional configuration
     is needed" (AWS guide).
   - **Legacy fallback only:** `sandboxed-containers/12-peer-pods-secret.template.yaml`
     keeps the old static `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` secret as
     a commented template with placeholders - for a non-STS cluster where CCO
     runs in manual mode and no role ARN can be used. OSC 1.13 itself does not
     ship a static credentials secret (AWS guide);
     never commit real values (docs/reference/design.md decision 7).

## Not from Red Hat

Nothing in this directory: both operators come from the Red Hat catalog via OLM
Subscriptions (docs/reference/design.md decisions 1 and 4). The non-Red Hat OpenShell charts
and ODH images are tracked in docs/reference/design.md, not here.
