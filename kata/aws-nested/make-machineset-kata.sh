#!/bin/bash
# make-machineset-kata.sh - print a dedicated Kata worker MachineSet (AWS),
# derived from an existing worker MachineSet (docs/runbook-kata-aws.md §3).
#
# Copied exactly: AMI, subnet, security groups, IAM profile, tags, user data.
# Changed: name (-worker- -> -kata-), replicas 1, instance type, the pool label
# openshell.example/kata=true and the taint kata=true:NoSchedule. No custom
# node-role label: OSC manages its own pool kata-oc (runbook §7).
#
# Usage: kata/aws-nested/make-machineset-kata.sh [SOURCE_MACHINESET] [INSTANCE_TYPE] \
#          > kata/aws-nested/machineset-kata.yaml
#   SOURCE_MACHINESET defaults to the first MachineSet whose name contains "-worker-".
#   INSTANCE_TYPE defaults to m8i.2xlarge (supports nested virtualization on AWS).
# The output holds cluster IDs and is gitignored. Review it, then
#   oc apply -f kata/aws-nested/machineset-kata.yaml
# Afterwards enable nested virtualization on the instance (runbook §4); a
# MachineSet cannot express it, and a replacement Machine comes up without it.
#
# Reads the cluster (oc get) only; changes nothing. Needs oc and mikefarah yq v4.
# Credit: adapted from github.com/dmc5179/antigravity-sandbox deploy/kata/.
set -euo pipefail

ns=openshift-machine-api
src="${1:-}"
itype="${2:-m8i.2xlarge}"
pool_label="openshell.example/kata"

if [[ -z $src ]]; then
  src=$(oc get machinesets.machine.openshift.io -n "$ns" -o name |
    sed 's#.*/##' | grep -m1 -- '-worker-' || true)
  [[ -n $src ]] || { echo "no worker MachineSet found; pass one as \$1" >&2; exit 1; }
fi
new="${src/-worker-/-kata-}"
[[ $new != "$src" ]] || new="${src}-kata"

oc get machinesets.machine.openshift.io "$src" -n "$ns" -o yaml |
  NEW="$new" ITYPE="$itype" POOL="$pool_label" yq '
    del(.status) |
    del(.metadata.uid, .metadata.resourceVersion, .metadata.generation,
        .metadata.creationTimestamp, .metadata.managedFields, .metadata.annotations) |
    .metadata.name = strenv(NEW) |
    .spec.replicas = 1 |
    .spec.selector.matchLabels["machine.openshift.io/cluster-api-machineset"] = strenv(NEW) |
    .spec.template.metadata.labels["machine.openshift.io/cluster-api-machineset"] = strenv(NEW) |
    .spec.template.spec.providerSpec.value.instanceType = strenv(ITYPE) |
    .spec.template.spec.metadata.labels[strenv(POOL)] = "true" |
    .spec.template.spec.taints = [{"key": "kata", "value": "true", "effect": "NoSchedule"}]
  '
