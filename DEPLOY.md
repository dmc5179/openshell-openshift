# Deploy OpenShell to an OpenShift cluster

This guide takes you from a cluster that meets [PREREQUISITES.md](PREREQUISITES.md) to a working OpenShell gateway,
dashboard and first sandbox. Allow about 30 minutes. Every cluster-specific value lives in one file, `cluster.env`, and a
numbered script does each step. Every script has `--help`, and most have `--dry-run`, which prints the commands without
running them.

> **Before you start:** the operators listed in [PREREQUISITES.md](PREREQUISITES.md) must already be running. These
> scripts don't install operators.

## The steps at a glance

| Step | Script | What it does | You do |
|---|---|---|---|
| 0 | `00-check-prereqs.sh` | Read-only checks: tools, operators, Sandbox API, Keycloak and MaaS reachable | Fix anything it reports |
| 1 | `10-keycloak.sh` | Creates the realm roles, groups and the three OpenShell clients; saves the dashboard client secret | **Provide the Keycloak admin password file; create users afterwards** |
| 2 | `20-render-config.sh` | Writes the installer config and values for your cluster (offline) | Provide the DB URI file if you use PostgreSQL |
| 3 | `30-install.sh` | Namespace, network policies, ingress CA, then the installer (check, preflight, install) | Confirm when asked |
| 4 | `35-cli-login.sh` | Registers the OpenShell CLI with the new gateway | **Sign in through the browser** |
| 5 | `40-maas-provider.sh` | Optional: connects OpenShell to OpenShift AI models (MaaS) | **Create a MaaS API key and save it to a file** |
| 6 | `50-validate.sh` | Checks the install; `--smoke` also creates and deletes a test sandbox | Nothing |
| — | `90-teardown.sh` | Removes everything this guide created in the namespace | Confirm when asked |

## 1. Configure

```shell
cp cluster.env.example cluster.env
$EDITOR cluster.env          # namespace, apps domain, Keycloak URL and realm, DB mode, optional Kata and MaaS
oc login https://api.<your-cluster>:6443
bash scripts/00-check-prereqs.sh
```

`cluster.env` never holds secrets. Each secret is a **file path**. Create these files with mode `0600` under `secrets/`,
which git ignores:

```shell
mkdir -p secrets && chmod 700 secrets
# Ingress CA (when Keycloak and the routes use the cluster's own certificate):
oc -n openshift-config-managed get configmap default-ingress-cert \
  -o jsonpath='{.data.ca-bundle\.crt}' > secrets/ingress-ca.crt
# Keycloak admin password: type it into the file, not on a command line.
install -m 600 /dev/null secrets/kc-admin-password && $EDITOR secrets/kc-admin-password
```

## 2. Keycloak

```shell
bash scripts/10-keycloak.sh            # add --dry-run first if you like
```

> **You do this:** in the Keycloak admin console, create the people who will use OpenShell. Add them to the group
> **openshell-admins** (full access) or **openshell-users**. The script creates the groups, not the users. A person in
> neither group can sign in but can't do anything.

## 3. Render and install

```shell
bash scripts/20-render-config.sh       # writes work/<namespace>/config.json, offline
bash scripts/30-install.sh             # shows the cluster and namespace, asks before changing anything
```

At the end, the installer prints the gateway and dashboard URLs. For production, set `DB_MODE=postgresql` and put the
connection URI in the file `DB_URI_FILE` names. SQLite is for evaluation only.

## 4. Sign in with the CLI

```shell
bash scripts/35-cli-login.sh
```

> **You do this:** a browser opens at the Keycloak sign-in page. Sign in as a member of openshell-admins, because step 5
> needs an admin. You have about **2 minutes**, so have the user name and password ready before you start the script.
> If it times out, the script says so; just run it again.
> - If the browser silently signs you in as someone else (another Keycloak session), run
>   `bash scripts/35-cli-login.sh --print-url` and open the printed URL in a private window.
> - In a new shell, export the `SSL_CERT_FILE` the script printed before using the CLI.
> - When the token expires (after idle time or a cluster restart), run `openshell gateway login <namespace>`.

## 5. Model provider (optional)

> **You do this:** sign in to the OpenShift AI dashboard, go to **Gen AI studio → API keys**, and create a key. It is
> shown **once**. Save it straight into the file `MAAS_TOKEN_FILE` names (mode 0600). Never paste it on a command line
> or in chat.

```shell
bash scripts/40-maas-provider.sh       # skipped automatically when MAAS_URL is empty
```

Sandboxes then reach the model through the gateway, and the key never enters the sandbox. When you rotate the key, save
the new one to the same file and run the script again with `--rotate`.

## 6. Validate and try it

```shell
bash scripts/50-validate.sh            # read-only
bash scripts/50-validate.sh --smoke    # also creates and deletes one test sandbox
openshell sandbox create               # your first sandbox
```

`validate/README.md` lists further checks: egress policy, CA trust and the MaaS round trip.

## Every manual step and secret in one place

| What | Who | When | Where it's kept |
|---|---|---|---|
| `cluster.env` values | installer | before step 0 | `cluster.env` (gitignored) |
| Ingress CA | installer (`oc`) | before step 1 | `secrets/ingress-ca.crt` (public certificate) |
| Keycloak admin password | Keycloak admin | before step 1 | `secrets/kc-admin-password` (0600) |
| Keycloak users and group membership | Keycloak admin | after step 1 | Keycloak |
| Dashboard client secret | written by step 1 | automatically | `work/<namespace>/secrets/` (0600) |
| PostgreSQL URI (production) | DB owner | before step 2 | file named by `DB_URI_FILE` (0600) |
| CLI browser sign-in | each CLI user | step 4, and whenever the token expires | the CLI's own config |
| MaaS API key | a person with the OpenShift AI dashboard | before step 5 | file named by `MAAS_TOKEN_FILE` (0600) |

## After a cluster restart

Sandboxes don't come back by themselves after a node or cluster restart. Sign in again, then run
`openshell sandbox list` and `openshell sandbox start <name>` (or `resume`) for each one. Workspace files are kept;
memory state isn't.

## Remove it

```shell
bash scripts/90-teardown.sh            # asks first; --dry-run to preview
```

This deletes the stored provider credentials, the workspace volumes and the namespace. The Keycloak clients, the users
and the MaaS API key live outside the cluster: remove them yourself.

## More

- Manual equivalent of these scripts, plus day-2 operations: [docs/runbook-connected.md](docs/runbook-connected.md)
- Disconnected clusters: [docs/runbook-airgapped.md](docs/runbook-airgapped.md)
- Kata isolation: [kata/README.md](kata/README.md); on AWS without bare metal: [docs/runbook-kata-aws.md](docs/runbook-kata-aws.md)
- FIPS: [docs/fips.md](docs/fips.md)
