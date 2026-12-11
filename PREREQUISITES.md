# Prerequisites

What must already exist before you run the numbered scripts in `scripts/`.
Nothing here is installed by the scripts. If you still need to install the
operators, follow `operators/README.md` (manifests and approval steps are
there, not here).

## The cluster

| What | Version / shape | How to check |
|---|---|---|
| OpenShift | 4.22 | `oc version -o json \| jq -r '.openshiftVersion'` |
| Red Hat build of Agent Sandbox | 0.9, channel `preview-0.9`, CSV `Succeeded` | `oc get csv -A \| grep agent-sandbox-operator` |
| Sandbox API (CRD) | `sandboxes.agents.x-k8s.io` serving `v1beta1` | `oc get crd sandboxes.agents.x-k8s.io -o jsonpath='{range .spec.versions[*]}{.name}{" "}{end}'` |
| OpenShift sandboxed containers | 1.13, only if you want Kata | `oc get csv -A \| grep sandboxed-containers-operator` |
| KataConfig + RuntimeClass | only if you want Kata; the repo ships RuntimeClass `openshell-kata` (bare metal) and `openshell-kata-remote` (cloud peer pods) | `oc get kataconfig; oc get runtimeclass` |
| Red Hat build of Keycloak | any current 26.x instance, reachable from the cluster AND your workstation, over HTTPS | `curl https://<keycloak-host>/realms/<realm>/.well-known/openid-configuration` |
| Red Hat OpenShift AI | 3.5 or newer with MaaS and a served model — **only** if you want the model provider | `oc get csv -A \| grep rhods-operator; oc get route -n redhat-ods-applications` |

Most deploys should start with plain `runc` sandboxes (leave `RUNTIME_CLASS`
empty in `cluster.env`). Add Kata later only if you actually need it — it
requires the sandboxed-containers operator, a `KataConfig`, and the repo's
RuntimeClass. Kata on AWS with a nested-virtualization node (no bare metal) is described in
`docs/runbook-kata-aws.md`.

## Permissions

| Who | What for |
|---|---|
| A cluster-admin (or a user with namespace-admin + cluster-role creation rights) | running `scripts/00`-`30` and `90`: creates a namespace, ClusterRole/Binding, EgressFirewall, ConfigMaps, and installs the Helm releases |
| A Keycloak realm administrator | running `scripts/10-keycloak.sh` (kcadm.sh needs admin credentials; the password is read from a file, never typed on a command line) |
| A person with the OpenShift AI dashboard | creating the MaaS API key (Gen AI studio → API keys) for `scripts/40-maas-provider.sh` |

## Workstation tools

| Tool | Used by | How to check |
|---|---|---|
| `oc` | everything cluster-facing | `oc version --client` |
| `helm` | the installer (renders the charts) | `helm version` |
| `kubectl` | the installer (preflight, install) and validate.py | `kubectl version --client` |
| `python3` with PyYAML, or `uv` | `installer/install.py`, `validate/validate.py` | `python3 -c 'import yaml'` |
| `jq` | the scripts (config rendering, checks) | `jq --version` |
| `curl` | Keycloak/MaaS reachability checks | `curl --version` |
| `kcadm.sh` (Red Hat build of Keycloak admin CLI) | `scripts/10-keycloak.sh` | `command -v kcadm.sh` |
| OpenShell CLI | provider registration, CLI login, sandbox work | `command -v openshell` (or set `OPENSHELL_CLI`) |

`scripts/00-check-prereqs.sh` checks all of this for you; run it first.

## Database (optional)

For production the gateway keeps state in PostgreSQL (`DB_MODE=postgresql`;
`cluster.env.example` starts with `sqlite` for a first evaluation):
provide any PostgreSQL 13+ server reachable from the cluster and put the
connection URI (`sslmode=verify-full` for a database outside the cluster)
into the file `DB_URI_FILE` points at. For evaluation only, set
`DB_MODE=sqlite` — no database server needed, but no production durability
either.

## Model provider (optional)

Skip the whole MaaS block (`MAAS_URL` empty) and `scripts/40-maas-provider.sh`
exits without doing anything. To use it you need Red Hat OpenShift AI 3.5+
with MaaS enabled, one served model, and the API key file described above.

## If you still need to install the operators

`operators/README.md` holds the manifests, apply order and InstallPlan
approval steps for Agent Sandbox 0.9 and sandboxed containers 1.13 (including
the KataConfig and peer-pods setup). For Kata on AWS specifically, see
`docs/runbook-kata-aws.md`.
