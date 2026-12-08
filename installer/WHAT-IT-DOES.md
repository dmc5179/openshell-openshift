# WHAT-IT-DOES — vendored `install.py` (OpenShell RHOAI installer)

Input for the security review (O14). Source: `installer/install.py`, upstream commit
`c1f9051ee4cd026dde789db72a2da843db7f58f9` (see `PROVENANCE.md`). Line numbers refer to
`installer/install.py` as vendored here.

## Modes

`--check` renders charts offline (no cluster access: `install.py:1451`, lazy context resolution
`install.py:756-761`, local kubeconfig read only `install.py:156-167`). `--preflight` renders and
runs read-only cluster checks (`install.py:1585-1594`). Default mode installs (`install.py:1595-1596`).

## Kubernetes objects the installer creates (kubectl create -f -)

All direct creations go through `Installer.create` (`install.py:794-795`), which pipes a JSON
manifest to `kubectl --context <ctx> create -f -` (`install.py:765`).

| Kind | Name | Created at | Notes |
|---|---|---|---|
| Namespace | `<config namespace>` | `install.py:1364-1374` | Only if missing; labelled `openshell.ai/installer=odh-dashboard` (`install.py:28-29`) |
| ConfigMap | `openshell-installer` | `install.py:1375-1387` | Install-state/identity record (name: `install.py:30`, data: `install.py:1069-1077`) |
| Secret (Opaque) | `openshell-gateway-db` | `install.py:1256-1268` | PostgreSQL URI, base64, from a local URI file (`install.py:244-271`); only in postgresql mode, only if absent |
| Secret (Opaque) | `openshell-dashboard-oidc` | `install.py:1307-1321` | `client-secret` from the local secret file plus a generated `cookie-secret` (`secrets.token_urlsafe(32)`, `install.py:1316-1318`) |
| ConfigMap | `openshell-oidc-ca` | `install.py:1329-1337` | OIDC issuer CA cert, only when `oidc.ca_file` is set and the ConfigMap is absent |

The installer never runs `kubectl patch` or `kubectl delete`; there is no uninstall or rollback path
(error path leaves resources in place: `install.py:1600-1608`). Re-runs reuse or refuse existing
objects (`install.py:1192-1220`); `--adopt-existing` lets the operator vouch for pre-existing key
material.

## Kubernetes objects created via Helm releases

Two releases, `helm upgrade --install ... --wait --wait-for-jobs` (`install.py:1390-1416`):
release **`openshell`** (gateway chart) and **`openshell-dashboard`** (console chart). The chart
templates — not the installer — render the workload objects. Evidence from the installer's own
manifest inspection and RBAC preflight:

- Deployments / StatefulSets / DaemonSets / Pods (`install.py:487-490`, `install.py:816-819`);
  workload kind is chosen per database mode (`install.py:590-592`)
- Jobs: the PKI init job (`pkiInitJob`, `install.py:580-587`) and the credential-storage certgen
  hook reusing PKI secrets (`install.py:31-35`)
- Secrets: `openshell-server-tls`, `openshell-client-tls`, `openshell-jwt-keys` (`install.py:34`)
  and the credential-storage key-encryption key (`install.py:35`)
- Routes (OpenShift): gateway route `install.py:588`, dashboard edge-terminated route
  `install.py:616-621`; admission awaited at `install.py:1339-1357`
- NetworkPolicy: dashboard ingress restricted to namespace `openshift-ingress` (`install.py:621`)
- PVC: SQLite mode stores the gateway database on a claim (`install.py:914-926`)
- Services, ServiceAccounts, Roles, RoleBindings: all in the create/patch permission list the
  installer demands (`install.py:1012-1024`); services/ingress names follow
  `fullnameOverride` `openshell` / `openshell-dashboard` (`install.py:557`, `install.py:594`)
- Image overrides per component are injected as values (`install.py:623-626`); the installer warns
  when rendered images are not digest-pinned (`install.py:521-545`)

The gateway chart also drives sandbox workloads (`agents.x-k8s.io/v1beta1` is passed as an api
version at `install.py:1566-1569`); the Agent Sandbox CRD and controller must already exist
(checked, not created: `install.py:1150-1158`, `install.py:1159-1173`).

## Cluster reads and permission checks (kubectl/helm against the API server)

- `kubectl config current-context` — local kubeconfig only, not a cluster call (`install.py:159-167`)
- `ingresses.config.openshift.io/cluster` to derive the apps domain (`install.py:784`)
- `clusterversion.config.openshift.io/version` (`install.py:888`)
- `storageclasses` incl. default-class annotations (`install.py:894-906`)
- `nodes` for architecture (amd64-only requirement) and kernel versions (`install.py:950-1009`)
- `kubectl auth can-i create/patch` on secrets, configmaps, services, serviceaccounts,
  deployments, statefulsets, jobs, roles, rolebindings, routes, networkpolicies (namespaced) and
  clusterroles, clusterrolebindings, namespaces (cluster-scoped) (`install.py:1012-1039`)
- API discovery `GET /apis/route.openshift.io/v1` (`install.py:1149`)
- CRD `sandboxes.agents.x-k8s.io` served versions (`install.py:1150-1158`)
- rollout status of `deployment/agent-sandbox-controller` in `agent-sandbox-system`
  (`install.py:1159-1173`)
- Namespace phase check (`install.py:1174-1178`)
- installer-state ConfigMaps across all namespaces by owner label (`install.py:1105-1118`)
- Secrets/ConfigMaps read back for reuse/consistency: gateway-db (`install.py:1251`), dashboard-oidc
  (`install.py:1287`), oidc-ca (`install.py:1324`), PKI + KEK + OIDC secrets (`install.py:1199-1201`),
  gateway client CA after install (`install.py:1418`), installer state (`install.py:1180`)
- Route status polling until Admitted (`install.py:1339-1357`)
- `helm list` (paginated, all statuses) for conflicting releases (`install.py:838-861`) and
  `helm get manifest` to identify foreign gateway releases (`install.py:800-811`)

## External network endpoints contacted from the installer host

| Endpoint | Where | When |
|---|---|---|
| `oci://ghcr.io/nvidia/openshell/helm-chart` (gateway chart) | `helm pull` at `install.py:1539-1549`, ref from config (`install.py:309-311`); default in every `config-examples/config.example-*.json` | Every real install (local chart dirs are `--check` only, `install.py:1478-1482`) |
| `oci://quay.io/ai-openshell/charts/console` (dashboard chart) | same `helm pull` (`install.py:1539-1549`); default `config-examples/config.example-*.json:33-34` | Every real install |
| Optional mirror registry (`helm registry login`, e.g. `registry.example.com`) | documented in `UPSTREAM-README.md:683-686` | Disconnected mirroring, operator-run |
| PyPI (`pypi.org`, `files.pythonhosted.org`) and Python-build-standalone downloads | shebang `uv run --no-project --python 3.12 --script` (`install.py:1`) resolves the interpreter and the pinned `PyYAML==6.0.3` from inline metadata (`install.py:4-7`) | First run on a host without a prepared uv environment; must be pre-provisioned offline |
| `https://raw.githubusercontent.com/NVIDIA/OpenShell/main/install.sh` | printed as a copy-paste CLI install instruction (`install.py:42`, `install.py:664`); **the installer never fetches it itself** | Operator action after install |
| Cluster API server | every `kubectl` (`install.py:765`) and `helm --kube-context` call (`install.py:800-811`, `install.py:838-861`, `install.py:1395-1416`) | Preflight and install |

Not contacted by the installer: the OIDC issuer (used at runtime by the dashboard, gateway and CLI,
from config `install.py:571-578`, `install.py:601-615`), image registries (pulls happen on cluster
nodes), and the CLI install URL above.

## Security-relevant behaviours (pointers for O14)

- Secrets are created via stdin to kubectl and stdin is never logged (`install.py:767-774`);
  umask is tightened to 0o077 (`install.py:1515`); diagnostics avoid echoing file contents that may
  hold secrets (`install.py:333-338`, `install.py:829-830`).
- The OIDC cookie secret is generated locally with `secrets.token_urlsafe(32)` (`install.py:1316-1318`).
- Values overlays are restricted to an allow-list; installer-owned identity, TLS, service naming and
  namespace keys cannot be replaced (`install.py:68-113`).
- Ownership is proven via the Namespace owner label plus state ConfigMap, not the label alone
  (`install.py:1059-1067`, `install.py:1192-1220`); key material from a namespace the installer did
  not create requires explicit `--adopt-existing` (`install.py:1468-1473`).
- OIDC audience/client-id collisions across gateways in other namespaces are rejected
  (`install.py:1119-1140`).
