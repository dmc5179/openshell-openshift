# Teardown — OpenShell on OpenShift

Full removal of an OpenShell install (releases `openshell` and `openshell-dashboard`) in
namespace `<namespace>` (example: `openshell-team`). Sources: the security review teardown
list (docs/reference/security-review.md, findings SR-01/SR-02/SR-03/SR-04) and the post-cluster-test
cleanup conditions (observed in our testing (OpenShift 4.22, 2026-12)). Written offline; the underlying inventory is the
offline render summarized in
docs/reference/security-review.md.

To retire one workload and keep the gateway, use [decommission-workload.md](decommission-workload.md) instead.

Set the namespace first:

```shell
export NS=openshell-team
```

**Order matters:** remove sandboxes before the releases, and the cluster-scoped
ClusterRole/Binding by name — deleting the namespace does **not** remove them
(observed in our testing (OpenShift 4.22, 2026-12)).

---

## 1. Delete sandboxes and the CLI registration

While the gateway still runs, delete the sandboxes per workspace and remove the CLI
registration (installer/UPSTREAM-README.md). After a cluster restart or
park/resume, Sandbox CRs can remain without pods (observed in our testing (OpenShift 4.22, 2026-12)); any leftover CRs
are removed in step 8:

```shell
openshell workspace list
openshell sandbox delete --all --workspace <workspace>
openshell gateway remove "$NS"
```

## 2. Uninstall both Helm releases

```shell
helm uninstall openshell-dashboard -n "$NS"
helm uninstall openshell -n "$NS"
```

Source: installer/UPSTREAM-README.md. This also removes the gateway's
release-owned cluster-scoped RBAC, which deleting the namespace alone would leave behind
(installer/UPSTREAM-README.md). Helm keeps the installer-created objects and the
key material the chart reuses on reinstall — the next steps remove them explicitly
(installer/UPSTREAM-README.md).

## 3. ClusterRole and ClusterRoleBinding `openshell-node-reader-<namespace>` — delete by name

The gateway chart renders ClusterRole/ClusterRoleBinding
`openshell-node-reader-<namespace>` (the only cluster-scoped RBAC in the render,
observed in our testing (OpenShift 4.22, 2026-12); inventory docs/reference/security-review.md). Deleting the namespace does not
remove them; the cleanup condition for the shared cluster is to run `helm uninstall` **or
delete the pair by name** (observed in our testing (OpenShift 4.22, 2026-12)). Delete by name to be certain:

```shell
oc delete clusterrole,clusterrolebinding "openshell-node-reader-$NS" --ignore-not-found
```

Never use a wildcard here — the cluster may host other teams' identical-named reader roles
suffixed with their own namespaces (observed in our testing (OpenShift 4.22, 2026-12)).

## 4. Certgen hook leftovers (`openshell-certgen` SA, Role, RoleBinding)

The pre-install hook objects use delete-policy `before-hook-creation` only, so the
ServiceAccount, Role and RoleBinding `openshell-certgen` (secrets get/create) survive
`helm uninstall` (SR-01, docs/reference/security-review.md, docs/reference/security-review.md).
Deleting the namespace removes them; in a shared namespace delete explicitly:

```shell
oc -n "$NS" delete serviceaccount openshell-certgen \
  role openshell-certgen rolebinding openshell-certgen --ignore-not-found
```

## 5. Hook-created key material and the KEK

Delete (SR-02/SR-03, docs/reference/security-review.md):

```shell
oc -n "$NS" delete secret openshell-server-tls openshell-client-tls openshell-jwt-keys \
  openshell-credential-storage-key-encryption-key --ignore-not-found
```

**KEK warning:** `openshell-credential-storage-key-encryption-key` carries
`helm.sh/resource-policy: keep`, so it survives uninstall; deleting it makes the stored
provider credentials (e.g. MaaS keys) in the gateway database permanently undecryptable —
confirm nothing needs recovery first, and back it up together with the database if the
data must survive (docs/reference/security-review.md; backup procedure
installer/UPSTREAM-README.md).

Also verify the Helm release-record secrets (`sh.helm.release.v1.openshell.*`,
`sh.helm.release.v1.openshell-dashboard.*` — they contain the rendered manifest including
the KEK value) are gone after uninstall; they are auto-removed unless `--keep-history`
was used (docs/reference/security-review.md).

## 6. Installer-created objects

```shell
oc -n "$NS" delete configmap openshell-installer openshell-oidc-ca --ignore-not-found
oc -n "$NS" delete secret openshell-gateway-db openshell-dashboard-oidc --ignore-not-found
```

Source: docs/reference/security-review.md (inventory §2c, docs/reference/security-review.md);
same deletions in installer/UPSTREAM-README.md.

## 7. CA ConfigMaps (`openshell-ingress-ca`, `openshell-additional-ca-*`)

Only if the additional-CA overlay was used (step 5/6.2 of
`docs/runbook-connected.md`): `helm uninstall` leaves both the operator-created
`openshell-ingress-ca` and every driver-created immutable
`openshell-additional-ca-<hash>` ConfigMap — they are not Helm-owned
(docs/reference/security-review.md; config/README.md; observed in our testing (OpenShift 4.22, 2026-12)).

```shell
oc -n "$NS" delete configmap openshell-ingress-ca --ignore-not-found
oc -n "$NS" delete configmap -l openshell.ai/additional-ca --ignore-not-found
# or, listing first (they are content-addressed):
oc -n "$NS" get configmaps -o name | grep '^configmap/openshell-additional-ca-'
```

(The label selector mirrors the driver's naming from
`https://github.com/opendatahub-io/openshell/blob/main/crates/openshell-driver-kubernetes/src/driver.rs` as cited in
validate/README.md; if the label differs on your chart, list and delete by name.)

## 8. Runtime objects, PVCs, network policy

The OpenShell driver creates objects Helm does not own: sandbox pods, per-sandbox
Services/Secrets, `Sandbox` CRs, driver NetworkPolicies (supervisor allow-all egress,
workload deny-all egress), and the gateway state + workspace PVCs. PVCs hold workspace
data — delete deliberately (docs/reference/security-review.md; inventory §2d,
docs/reference/security-review.md).

```shell
oc -n "$NS" delete pvc -l agents.x-k8s.io/sandbox-name-hash --ignore-not-found
oc -n "$NS" get pvc   # check for leftover sandbox workspace claims
```

(PVC label requirement: kata/README.md via validate/README.md; the check
command matches installer/UPSTREAM-README.md.)

Sandbox CRs are driver-created and not Helm-owned either — delete them explicitly. After
a cluster restart or park/resume their pods may already be gone while the CRs and
workspace PVCs remain (observed in our testing (OpenShift 4.22, 2026-12)). With the gateway still reachable,
the per-sandbox `openshell sandbox delete` of step 1 removes the CR; otherwise (or for
leftovers) delete the CRs directly:

```shell
oc -n "$NS" get sandboxes.agents.x-k8s.io
oc -n "$NS" delete sandboxes.agents.x-k8s.io --all --ignore-not-found
```

The repo's EgressFirewall and gateway
ingress NetworkPolicy go with the namespace; in a shared namespace delete them explicitly
(network/README.md):

```shell
oc -n "$NS" delete egressfirewall default --ignore-not-found
oc -n "$NS" delete networkpolicy openshell-gateway-ingress --ignore-not-found
```

## 9. Namespace, then externals

If the namespace was created for this deployment, deleting it removes the namespaced
leftovers of steps 4-8 in one step (docs/reference/security-review.md) — **but not the
ClusterRole/Binding of step 3** (observed in our testing (OpenShift 4.22, 2026-12)):

```shell
oc delete namespace "$NS"
```

External objects need separate handling (docs/reference/security-review.md):
the PostgreSQL database/credentials behind `openshell-gateway-db`
(installer/UPSTREAM-README.md), and the Keycloak realm objects — clients
`openshell-api-<ns>`, `openshell-dashboard-<ns>`, `openshell-cli`, roles, groups — per the
customer's decommission policy (keycloak/README.md lists what was created). Also
delete the local config directory holding the client secret and DB URI
(installer/UPSTREAM-README.md).

## 10. Final check

```shell
python validate/validate.py leftovers --namespace "$NS"
oc get clusterrole,clusterrolebinding "openshell-node-reader-$NS" 2>/dev/null || \
  echo "node-reader pair gone"
```

`leftovers` lists every object from the teardown list with PRESENT/absent state and never
fails — it is the input to the teardown decision (validate/README.md), including
the cluster-scoped `openshell-node-reader-<namespace>` pair (validate/README.md).
After a shared-cluster block, the condition is: ClusterRole/Binding gone, no
cluster-scoped objects beyond it (observed in our testing (OpenShift 4.22, 2026-12); confirmation step
docs/reference/security-review.md).
