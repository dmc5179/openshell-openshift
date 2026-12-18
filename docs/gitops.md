# DRAFT — OpenShell with OpenShift GitOps

> **DRAFT: not live-tested.** These manifests have been rendered and linted
> offline only. Do not enable automated sync or pruning until the live-test
> checklist at the end of this document has been completed on a disposable
> installation.

This layout is an Argo CD translation of the OpenShell `0.1.7` scripted
install for namespace `openshell`. It uses gateway chart `0.1.7` and dashboard
chart `0.1.5`, with example hosts under `example.com`. Replace the Git
`repoURL`, ingress CA data, endpoint hosts, and external-secret references
before a first sync. Register both public Helm registries in Argo CD as OCI
repositories (`--type helm --enable-oci`); the Application `repoURL` fields do
not include an `oci://` prefix.

## Layout

| Path | Purpose |
|---|---|
| `gitops/base/` | Namespace, ownership label, EgressFirewall, gateway ingress NetworkPolicy, and CA ConfigMaps |
| `gitops/apps/project.yaml` | Restricted AppProject, including the chart's required cluster-scoped RBAC kinds |
| `gitops/apps/base.yaml` | Application for `gitops/base` |
| `gitops/apps/gateway.yaml` | OCI Helm Application for the OpenShell gateway |
| `gitops/apps/dashboard.yaml` | OCI Helm Application for the dashboard |
| `gitops/base/secrets.example.yaml` | Commented ExternalSecret examples; not included by Kustomize |

The chart values mirror `installer/install.py`: release names and full-name
overrides are `openshell` and `openshell-dashboard`, PostgreSQL is supplied by
`openshell-gateway-db`, the dashboard uses `openshell-dashboard-oidc`, and the
routes use the OpenShift-specific chart settings. The GitOps layout does not
create the installer's `openshell-installer` state ConfigMap. Do not run the
vendored imperative installer against the same namespace.

## Sync order

The intended waves are:

| Wave | Objects |
|---:|---|
| `-30` | AppProject and Namespace |
| `-20` | Base Application, EgressFirewall, and gateway ingress NetworkPolicy |
| `-10` | Public CA ConfigMaps and externally managed Secrets |
| `0` | Gateway chart |
| `10` | Dashboard chart |

The network objects must be active before the gateway chart. Its certgen hook
Job starts during chart sync and needs TCP 6443 to control-plane nodes through
the EgressFirewall. The gateway NetworkPolicy must also already allow the
router, dashboard, and sandbox/supervisor callbacks.

Sync-wave annotations on the three Application objects are useful when a
parent application manages them. Independent Applications do not provide a
cross-Application dependency by themselves, so the first sync below is
deliberately sequential: sync and wait for `openshell-base`, then the gateway,
then the dashboard. Keep this gate in any pipeline unless its app-of-apps or
ApplicationSet implementation has been proven to wait for child Application
health.

## CA ConfigMaps

`openshell-ingress-ca` and `openshell-oidc-ca` intentionally contain empty
`ca.crt` placeholders. Before sync, put the public CA that signs the example
Keycloak and other OpenShift Route certificates in both ConfigMaps. This is
the declarative equivalent of `config/ingress-ca-configmap.sh`; it is public
certificate material, not a Secret. Do not use OpenShift's service-serving CA
injection annotation here because that is a different CA.

## Secrets and pruning

No secret value belongs in this repository. Provision these Secrets before
the gateway wave:

| Secret | Required keys | Owner |
|---|---|---|
| `openshell-gateway-db` | `uri` | External secret manager/operator |
| `openshell-dashboard-oidc` | `client-secret`, `cookie-secret` | External secret manager/operator |
| `openshell-credential-storage-key-encryption-key` | `key-encryption-key` | External secret manager/operator; retain with the database |
| `openshell-server-tls` | Chart-defined TLS keys and CA | Gateway chart certgen hook |
| `openshell-client-tls` | Chart-defined client TLS keys and CA | Gateway chart certgen hook |
| `openshell-jwt-keys` | Chart-defined signing/public keys and key ID | Gateway chart certgen hook |

The commented `gitops/base/secrets.example.yaml` shows one External Secrets
Operator pattern. Adapt its remote paths and SecretStore to the site; do not
uncomment it unless that CRD and store exist. The OIDC `cookie-secret` must be
generated independently, not copied from the OIDC client secret.

The default gateway chart renders
`openshell-credential-storage-key-encryption-key`, generates a random KEK at
render time, and marks it with Helm's `resource-policy: keep`. Argo CD does not
use that Helm annotation as a general pruning guarantee. This draft instead
sets `server.credentialStorage.existingSecret` to that name, so the chart
references a pre-created Secret and does not render or own it. The example
ExternalSecret sets `deletionPolicy: Retain`, and its target Secret carries
`argocd.argoproj.io/sync-options: Prune=false`. Preserve the annotation if the
Secret is created by another mechanism. Losing this KEK makes provider
credentials already stored in the database undecryptable.

The certgen hook creates `openshell-server-tls`, `openshell-client-tls`, and
`openshell-jwt-keys`; they are intentionally not declared as ordinary Git
Secrets and are therefore not ordinary Argo prune targets. The gateway
Application also has Secret-data `ignoreDifferences` entries for the generated
names, the externally owned KEK, and mutable supervisor-token data. Those
ignore rules suppress data reconciliation where a resource is associated with
the Application; they do not replace the KEK's `Prune=false` retention guard.
Do not add any of these generated values to Git, and do not add cleanup
automation that prunes hook-created key material. Back up the KEK together
with the gateway database.

## Cluster-scoped RBAC

Gateway chart `0.1.7` renders ClusterRole and ClusterRoleBinding
`openshell-node-reader-openshell` for this namespace. The dedicated
`openshell` AppProject therefore allows the gateway Application to manage
`ClusterRole` and `ClusterRoleBinding`; it also permits `Namespace` for the
base Application. The project limits destinations to namespace `openshell`
and limits sources to this example Git repository and the two OCI chart
repositories.

An AppProject whitelist is kind-scoped, not name-scoped. Restrict who can
change the approved source repository, review changes to the rendered
cluster-scoped objects, and verify that teardown removes the exact
`openshell-node-reader-openshell` pair. Change all occurrences consistently if
the namespace changes because the RBAC names include it.

## Not covered

This draft assumes the Agent Sandbox CRD/controller and OpenShift GitOps are
already installed. It does not create the Keycloak realm, clients, roles, or
groups; configure a MaaS provider; register the OpenShell CLI; mirror charts
or images for a disconnected cluster; select Kata; or create PostgreSQL.
Follow the existing repository procedures for those prerequisites and
post-install actions.

## First sync

Before using these commands, commit the reviewed manifests to the repository
Argo CD can read, replace both example Git `repoURL` values, populate both CA
ConfigMaps, and provision the three externally owned Secrets. Confirm the
Agent Sandbox API is served. Keep automated sync and prune disabled for this
first test.

```shell
# One-time registration; add credentials through Argo's secret mechanism if a
# registry mirror or authenticated registry is used.
argocd repo add ghcr.io/nvidia/openshell --type helm --enable-oci
argocd repo add quay.io/ai-openshell/charts --type helm --enable-oci

# Install the project and base Application, then wait for the network layer.
oc apply -f gitops/apps/project.yaml
oc apply -f gitops/apps/base.yaml
argocd app sync openshell-base
argocd app wait openshell-base --health --sync

# The certgen hook now starts with both network controls already active.
oc apply -f gitops/apps/gateway.yaml
argocd app sync openshell-gateway
argocd app wait openshell-gateway --health --sync

# Sync the dashboard only after the gateway and client CA Secret are ready.
oc apply -f gitops/apps/dashboard.yaml
argocd app sync openshell-dashboard
argocd app wait openshell-dashboard --health --sync
```

Do not use `oc apply -k gitops/apps` for the first test: creating all three
independent Applications together does not prove that one child finishes
before another starts.

## Live-test checklist

- [ ] Replace every `example.com` host and the example Git repository URL.
- [ ] Populate both `ca.crt` values with the correct public ingress CA.
- [ ] Confirm the Agent Sandbox API and controller are ready.
- [ ] Confirm all three externally owned Secrets exist with the required keys,
      without printing their values.
- [ ] Confirm the KEK Secret has `Prune=false` and the external-secret deletion
      policy retains it.
- [ ] Diff the gateway Application and verify that it does not render a KEK
      Secret.
- [ ] Sync only the base Application; verify the EgressFirewall and
      `openshell-gateway-ingress` NetworkPolicy are healthy before continuing.
- [ ] Sync the gateway; prove the certgen hook completes under both network
      controls and creates all three PKI/JWT Secrets.
- [ ] Verify Argo reports no persistent Secret-data drift and does not replace
      the KEK during a second gateway sync.
- [ ] Verify `openshell-node-reader-openshell` is the only cluster-scoped RBAC
      pair added by the gateway chart and its rules match the reviewed render.
- [ ] Sync the dashboard and verify both Routes are admitted and healthy.
- [ ] Test dashboard OIDC login, CLI login, sandbox creation, gateway callback,
      approved MaaS egress, and denied unapproved egress.
- [ ] Rotate one externally managed non-KEK secret and document the restart or
      resync behavior.
- [ ] Perform the documented teardown and verify the cluster-scoped RBAC and
      hook-created resources are gone while the KEK remains recoverable until
      its database is deliberately retired.
