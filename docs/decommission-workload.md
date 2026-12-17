# Decommission one workload or tenant

> **Live-tested** on OpenShell 0.1.7 and OpenShift 4.22 (December 2026) with one sandbox, one provider and one workspace-scoped custom profile. Steps 5 and 7 were not exercised (no workload CA ConfigMap; the credential was a fake value).

Use this procedure to retire one workload while keeping the OpenShell gateway, its key-encryption key (KEK), database, namespace, and other tenants. Do not use the full [teardown procedure](teardown.md) or [`scripts/90-teardown.sh`](../scripts/90-teardown.sh). They remove the gateway, KEK, workspace PVCs, and namespace.

Run every `openshell` command in the workload's workspace. Replace angle-bracketed values. Inventory shared objects before deleting anything. The order is deliberate: sandboxes, provider instances, custom profiles, policy and CA objects, then the external credential. Providers must follow dependent sandboxes and precede profiles.

The pinned CLI help gives these forms:

> `openshell sandbox delete [OPTIONS] [NAME]...`
>
> `openshell provider delete [OPTIONS] <NAME>...`
>
> `openshell provider profile delete [OPTIONS] <ID>...`

1. Record the workload inventory.

   ```shell
   openshell sandbox list --workspace <workspace> -o json
   openshell sandbox provider list <sandbox> --workspace <workspace> -o json
   openshell provider list --workspace <workspace> -o json
   openshell provider profile list --workspace <workspace> -o json
   oc -n <namespace> get pvc --show-labels | grep -E '^(NAME|workspace-)'
   ```

   Workspace PVCs are named `workspace-<workspace>--<sandbox>` and labelled `agents.x-k8s.io/sandbox-name-hash` (observed in our tests), so list them by name. Repeat the sandbox commands for every workload sandbox. Record each provider, custom profile, policy file, and CA ConfigMap. The list usage lines are `openshell sandbox list [OPTIONS]`, `openshell sandbox provider list [OPTIONS] [NAME]`, `openshell provider list [OPTIONS]`, and `openshell provider profile list [OPTIONS]`.

   **Expected:** The inventory identifies only the workload's objects. Mark shared objects to keep.

2. Delete the workload's sandboxes.

   ```shell
   openshell sandbox delete <sandbox> --workspace <workspace>
   openshell sandbox list --workspace <workspace> --names
   ```

   Delete by name. Do not use `--all` in a shared workspace. `stop`, `start`, and `resume` preserve the same workspace PVC; they do not decommission a sandbox. Deleting the sandbox also removed `workspace-<workspace>--<sandbox>` within seconds in our test. Check it:

   ```shell
   oc -n <namespace> get pvc -o wide | grep -E '^(NAME|workspace-<workspace>--<sandbox>)'
   oc -n <namespace> get sandboxes.agents.x-k8s.io
   ```

   **Expected:** The named sandboxes, Sandbox CRs, and workspace PVCs are absent. If a PVC remains, do not delete it until ownership is proven.

3. Delete the workload's provider instances.

   ```shell
   openshell provider delete <provider> --workspace <workspace>
   openshell provider list --workspace <workspace> --names
   ```

   The gateway refuses to delete a provider that is still attached, and the error names the sandboxes (observed: `provider 's6-dummy' is attached to sandbox(es): s6-decom`). Finish step 2 first.

   This removes the gateway's stored provider configuration and encrypted credential, such as a MaaS API key. It does not revoke the external key. Keep that key active until all gateway-side checks finish.

   **Expected:** Workload-only providers are absent. Providers used by another sandbox or tenant remain.

4. Delete custom provider profiles that no remaining provider uses.

   Review `openshell provider list --all-workspaces -o json`. Inspect uncertain instances with `openshell provider get <provider> --workspace <workspace>`. Version 0.1.7 has no profile reverse-reference command; listing and inspecting providers is the alternative. The gateway also refuses to delete a profile that a provider still uses, and the error lists those providers (observed: `provider profile 'maas-openai' is in use by providers: s6-dummy`), so an out-of-order delete fails safely.

   ```shell
   openshell provider profile delete <profile-id> --workspace <workspace>
   openshell provider profile list --workspace <workspace> -o json
   ```

   Use `--global` only for a platform-scoped custom profile, after checking all workspaces. Built-in profiles are not custom deletion targets.

   **Expected:** Workload-only custom profiles are absent. Shared and built-in profiles remain.

5. Remove workload-specific policy files and CA ConfigMaps.

   A deleted sandbox has no live sandbox policy. Version 0.1.7 has no command to delete a retired sandbox's policy. `openshell policy delete --global` deletes the gateway-global policy lock and is not an alternative. Remove or archive only the workload's local policy source files under local change controls.

   Check remaining objects before deleting a workload-specific CA ConfigMap:

   ```shell
   oc -n <namespace> get configmap <ca-configmap> -o yaml
   oc -n <namespace> get deployment,statefulset,sandboxes.agents.x-k8s.io -o yaml
   oc -n <namespace> get configmaps | grep -E 'openshell-(ingress|additional)-ca'
   ```

   If nothing references it, remove it through the normal GitOps workflow, or run `oc -n <namespace> delete configmap <ca-configmap>` when it is not GitOps-managed. Keep `openshell-ingress-ca` and `openshell-additional-ca-<hash>` when another sandbox or the gateway needs that CA.

   **Expected:** No remaining manifest or live object references a removed policy file or CA ConfigMap. Shared CA objects remain.

6. Verify gateway-side cleanup.

   ```shell
   openshell sandbox list --all-workspaces -o json
   openshell provider list --all-workspaces -o json
   openshell provider profile list --workspace <workspace> -o json
   oc -n <namespace> get pvc --show-labels | grep -E '^(NAME|workspace-)'
   oc -n <namespace> get sandboxes.agents.x-k8s.io
   ```

   Search the output and deployment manifests for `<sandbox>`, `<provider>`, `<profile-id>`, policy paths, and CA ConfigMap names.

   **Expected:** No retired object or reference remains. The gateway, KEK, database, namespace, and unrelated tenants remain.

7. Revoke the external credential last.

   Delete or revoke the workload's key in the external service, such as the MaaS API key. Remove any local token file through the organization's secret-handling process.

   **Expected:** The external credential no longer authenticates, and no gateway object depends on it.

## Errors

| Symptom | Action |
|---|---|
| Provider is still attached (`is attached to sandbox(es): …`) | The error names the sandboxes. Confirm with `openshell sandbox provider list <sandbox>`; delete the dependent workload sandbox first. |
| Profile is still in use (`is in use by providers: …`) | The error names the providers. Keep it, list providers across all workspaces, and remove only workload-owned instances. |
| Sandbox is gone but its PVC remains | Confirm the claim name and ownership. Escalate for manual cleanup; never delete with a broad selector. |
| CA ConfigMap still has references | Keep it until every dependent workload is retired or recreated with another CA. |
| External key was revoked too early | Create a replacement key and update the provider if recovery is required, then resume this order. |

Sources: pinned 0.1.7 CLI `--help`; [connected runbook](runbook-connected.md); [provider notes](../providers/README.md); [full teardown](teardown.md); [live test results](reference/live-test-results.md); and the CAI Field Manual cleanup ordering note. Steps 1 to 4 and 6 were run live on 0.1.7; the error texts above are from that run.
