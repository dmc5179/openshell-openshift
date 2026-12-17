# Kata on AWS with nested virtualization: install files

Ready-to-apply files for [docs/runbook-kata-aws.md](../../docs/runbook-kata-aws.md), which explains each step, the
support status (Kata with AWS nested virtualization is Technology Preview in OSC) and the evidence. Installed once by a
cluster administrator. These are cluster-scoped changes, and the KataConfig reboots the selected node.

| File | What it is |
|---|---|
| `make-machineset-kata.sh` | Prints a one-node Kata MachineSet copied from a worker MachineSet (read-only `oc get`). Output is gitignored: it holds cluster IDs |
| `osc-subscription.yaml` | OSC namespace, OperatorGroup, Subscription (Manual approval, controller memory raised to 1Gi) |
| `kataconfig.yaml` | Plain `kata`, scoped to nodes labelled `openshell.example/kata=true` |
| `runtimeclass-openshell-kata.yaml` | RuntimeClass `openshell-kata`: OpenShell admission label, node selector and taint toleration |
| [`../../config/values/kata.yaml`](../../config/values/kata.yaml) | Gateway overlay: `server.defaultRuntimeClassName: openshell-kata` |

Names other repos can rely on: pool label **`openshell.example/kata=true`**, taint **`kata=true:NoSchedule`**,
RuntimeClass **`openshell-kata`**, KataConfig **`example-kataconfig`**.

## Install, in order

1. `kata/aws-nested/make-machineset-kata.sh > kata/aws-nested/machineset-kata.yaml`. Review it, apply it, and wait for
   exactly one Ready node: `oc get nodes -l openshell.example/kata=true` (about 4 min observed).
2. Enable nested virtualization on that instance: cordon, drain, stop, `modify-instance-cpu-options`, start, uncordon
   (runbook §4). This needs AWS credentials for the cluster's account and is a node power-state change.
3. `oc apply -f kata/aws-nested/osc-subscription.yaml`. Approve only the OSC InstallPlan, by name, after checking that
   `spec.clusterServiceVersionNames` lists only the OSC CSV. Never bulk-approve pending plans.
4. `oc label node <kata-node> feature.node.kubernetes.io/runtime.kata=true` (NFD did not set it on our clusters).
5. `oc apply --dry-run=server -f kata/aws-nested/kataconfig.yaml && oc apply -f kata/aws-nested/kataconfig.yaml`. Wait
   for `oc get mcp kata-oc` to show Updated (one reboot, about 3.5 min observed).
6. `oc apply -f kata/aws-nested/runtimeclass-openshell-kata.yaml`.
7. OpenShell sandboxes: add `config/values/kata.yaml` to the installer config's `gateway.values_files` and re-run
   `scripts/30-install.sh`. OpenShell 0.1.7 can't choose a RuntimeClass per sandbox, so every sandbox from that gateway
   runs on Kata. Plain Agent Sandbox pods instead set `runtimeClassName: openshell-kata` in their pod template.

## Teardown, in order

1. Delete every workload that uses `openshell-kata`, and remove the gateway overlay.
2. `oc patch kataconfig example-kataconfig --type merge -p '{"spec":{"checkNodeEligibility":false}}'`. Skipping this
   leaves the KataConfig stuck on its finalizer once the node is gone.
3. Then either delete the KataConfig while the node still exists (one more reboot of that node) or delete the MachineSet
   first and the KataConfig after (no reboot; our tested order, runbook §9).
4. Delete the `97-` and `98-kata-oc-generated-kubelet` MachineConfigs by name, once `kata-oc` has no machines. Never
   delete a MachineConfigPool that still has nodes.
5. Delete RuntimeClass `openshell-kata`, then the Subscription, CSV, OperatorGroup and operator namespace.
6. Delete the CRDs `kataconfigs.kataconfiguration.openshift.io` and `peerpods.confidentialcontainers.org` last, after
   checking that neither has resources.

## Test evidence

| Run | Versions | Result |
|---|---|---|
| Our K4 (2026-12-11) | OCP 4.22 FIPS, OSC 1.13.1, OpenShell 0.1.7, one m8i.2xlarge | 20/20: sandbox Ready in 26 s, FIPS=1 in the guest, egress policy and MaaS provider work ([runbook](../../docs/runbook-kata-aws.md#live-test-results)) |
| antigravity-sandbox modes 3 and 4 (2026-12-16) | OCP 4.22 FIPS, OSC 1.14.0, OpenShell 0.1.7-rhaiv.0, one m8i.2xlarge | Plain Agent Sandbox on Kata 32/32, Ready in 20 s (21 s on runc); OpenShell on Kata works: workload pod on the Kata node, supervisor on a regular worker |

Proof that a pod runs in a VM: the container can read a guest boot log starting at `0.000000`, and `MemTotal` is about
1.9 to 4 GiB against 32 GiB on the node. The guest runs the same RHCOS kernel build as the node, so a matching
`uname -r` is expected and proves nothing either way.

Credit: the Subscription memory fix, the MachineSet generator and the OSC 1.14.0 results come from
[dmc5179/antigravity-sandbox](https://github.com/dmc5179/antigravity-sandbox) (`deploy/kata/`, `docs/test-results-modes.md`).
