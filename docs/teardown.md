# Teardown — OpenShell on OpenShift

Full removal of an OpenShell install (releases `openshell` and `openshell-dashboard`) in
namespace `<namespace>` (example: `openshell-team`). Sources: the security review teardown
list (docs/security-review.md:172-198, findings SR-01/SR-02/SR-03/SR-04) and the block-B
cleanup conditions (FINDINGS.md:422-427). Written offline; the underlying inventory comes
from the offline render `tests/results/ic-check.txt` summarized in
docs/security-review.md:49-121.

Set the namespace first:

```shell
export NS=openshell-team
```

**Order matters:** remove sandboxes before the releases, and the cluster-scoped
ClusterRole/Binding by name — deleting the namespace does **not** remove them
(FINDINGS.md:424-427).

---

## 1. Delete sandboxes and the CLI registration

While the gateway still runs, delete the sandboxes per workspace and remove the CLI
registration (installer/UPSTREAM-README.md:551-558). After a cluster restart or
park/resume, Sandbox CRs can remain without pods (FINDINGS.md:596-598); any leftover CRs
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

Source: installer/UPSTREAM-README.md:560-566. This also removes the gateway's
release-owned cluster-scoped RBAC, which deleting the namespace alone would leave behind
(installer/UPSTREAM-README.md:560-561). Helm keeps the installer-created objects and the
key material the chart reuses on reinstall — the next steps remove them explicitly
(installer/UPSTREAM-README.md:568-570).

## 3. ClusterRole and ClusterRoleBinding `openshell-node-reader-<namespace>` — delete by name

The gateway chart renders ClusterRole/ClusterRoleBinding
`openshell-node-reader-<namespace>` (the only cluster-scoped RBAC in the render,
FINDINGS.md:369; inventory docs/security-review.md:55-56). Deleting the namespace does not
remove them; the cleanup condition for the shared cluster is to run `helm uninstall` **or
delete the pair by name** (FINDINGS.md:424-427). Delete by name to be certain:

```shell
oc delete clusterrole,clusterrolebinding "openshell-node-reader-$NS" --ignore-not-found
```

Never use a wildcard here — the cluster may host other teams' identical-named reader roles
suffixed with their own namespaces (FINDINGS.md:341-343).

## 4. Certgen hook leftovers (`openshell-certgen` SA, Role, RoleBinding)

The pre-install hook objects use delete-policy `before-hook-creation` only, so the
ServiceAccount, Role and RoleBinding `openshell-certgen` (secrets get/create) survive
`helm uninstall` (SR-01, docs/security-review.md:142, docs/security-review.md:176-177).
Deleting the namespace removes them; in a shared namespace delete explicitly:

```shell
oc -n "$NS" delete serviceaccount openshell-certgen \
  role openshell-certgen rolebinding openshell-certgen --ignore-not-found
```

## 5. Hook-created key material and the KEK

Delete (SR-02/SR-03, docs/security-review.md:178-185):

```shell
oc -n "$NS" delete secret openshell-server-tls openshell-client-tls openshell-jwt-keys \
  openshell-credential-storage-key-encryption-key --ignore-not-found
```

**KEK warning:** `openshell-credential-storage-key-encryption-key` carries
`helm.sh/resource-policy: keep`, so it survives uninstall; deleting it makes the stored
provider credentials (e.g. MaaS keys) in the gateway database permanently undecryptable —
confirm nothing needs recovery first, and back it up together with the database if the
data must survive (docs/security-review.md:180-182; backup procedure
installer/UPSTREAM-README.md:484-506).

Also verify the Helm release-record secrets (`sh.helm.release.v1.openshell.*`,
`sh.helm.release.v1.openshell-dashboard.*` — they contain the rendered manifest including
the KEK value) are gone after uninstall; they are auto-removed unless `--keep-history`
was used (docs/security-review.md:183-185).

## 6. Installer-created objects

```shell
oc -n "$NS" delete configmap openshell-installer openshell-oidc-ca --ignore-not-found
oc -n "$NS" delete secret openshell-gateway-db openshell-dashboard-oidc --ignore-not-found
```

Source: docs/security-review.md:186-187 (inventory §2c, docs/security-review.md:103-111);
same deletions in installer/UPSTREAM-README.md:581-584.

## 7. CA ConfigMaps (`openshell-ingress-ca`, `openshell-additional-ca-*`)

Only if the additional-CA overlay was used (step 5/6.2 of
`docs/runbook-connected.md`): `helm uninstall` leaves both the operator-created
`openshell-ingress-ca` and every driver-created immutable
`openshell-additional-ca-<hash>` ConfigMap — they are not Helm-owned
(docs/security-review.md:188-189; config/README.md:160-163; FINDINGS.md:321).

```shell
oc -n "$NS" delete configmap openshell-ingress-ca --ignore-not-found
oc -n "$NS" delete configmap -l openshell.ai/additional-ca --ignore-not-found
# or, listing first (they are content-addressed):
oc -n "$NS" get configmaps -o name | grep '^configmap/openshell-additional-ca-'
```

(The label selector mirrors the driver's naming from
`src/odh-openshell/crates/openshell-driver-kubernetes/src/driver.rs:139-165` as cited in
validate/README.md:136-139; if the label differs on your chart, list and delete by name.)

## 8. Runtime objects, PVCs, network policy

The OpenShell driver creates objects Helm does not own: sandbox pods, per-sandbox
Services/Secrets, `Sandbox` CRs, driver NetworkPolicies (supervisor allow-all egress,
workload deny-all egress), and the gateway state + workspace PVCs. PVCs hold workspace
data — delete deliberately (docs/security-review.md:190-192; inventory §2d,
docs/security-review.md:113-121).

```shell
oc -n "$NS" delete pvc -l openshell.ai/managed-by=openshell --ignore-not-found
oc -n "$NS" get pvc   # check for leftover sandbox workspace claims
```

(PVC label requirement: kata/README.md:90-93 via validate/README.md:90-94; the check
command matches installer/UPSTREAM-README.md:597.)

Sandbox CRs are driver-created and not Helm-owned either — delete them explicitly. After
a cluster restart or park/resume their pods may already be gone while the CRs and
workspace PVCs remain (FINDINGS.md:596-598, 601-602). With the gateway still reachable,
the per-sandbox `openshell sandbox delete` of step 1 removes the CR; otherwise (or for
leftovers) delete the CRs directly:

```shell
oc -n "$NS" get sandboxes.agents.x-k8s.io
oc -n "$NS" delete sandboxes.agents.x-k8s.io --all --ignore-not-found
```

The repo's EgressFirewall and gateway
ingress NetworkPolicy go with the namespace; in a shared namespace delete them explicitly
(network/README.md:11-13, network/README.md:195):

```shell
oc -n "$NS" delete egressfirewall default --ignore-not-found
oc -n "$NS" delete networkpolicy openshell-gateway-ingress --ignore-not-found
```

## 9. Namespace, then externals

If the namespace was created for this deployment, deleting it removes the namespaced
leftovers of steps 4-8 in one step (docs/security-review.md:196-197) — **but not the
ClusterRole/Binding of step 3** (FINDINGS.md:424-427):

```shell
oc delete namespace "$NS"
```

External objects need separate handling (docs/security-review.md:193-195):
the PostgreSQL database/credentials behind `openshell-gateway-db`
(installer/UPSTREAM-README.md:599-601), and the Keycloak realm objects — clients
`openshell-api-<ns>`, `openshell-dashboard-<ns>`, `openshell-cli`, roles, groups — per the
customer's decommission policy (keycloak/README.md:40-66 lists what was created). Also
delete the local config directory holding the client secret and DB URI
(installer/UPSTREAM-README.md:603-604).

## 10. Final check

```shell
python validate/validate.py leftovers --namespace "$NS"
oc get clusterrole,clusterrolebinding "openshell-node-reader-$NS" 2>/dev/null || \
  echo "node-reader pair gone"
```

`leftovers` lists every object from the teardown list with PRESENT/absent state and never
fails — it is the input to the teardown decision (validate/README.md:177-213), including
the cluster-scoped `openshell-node-reader-<namespace>` pair (validate/README.md:206-207).
After a shared-cluster block, the condition is: ClusterRole/Binding gone, no
cluster-scoped objects beyond it (FINDINGS.md:425-427; confirmation step
docs/security-review.md:252-253).
