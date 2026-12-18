#!/usr/bin/env -S uv run --script
# SPDX-FileCopyrightText: Copyright (c) 2026 OpenShell contributors
# SPDX-License-Identifier: Apache-2.0
# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
"""Post-install validation for an OpenShell install on OpenShift.

Complements installer/verify.py: verify.py checks gateway authorization
through the dashboard BFF and public Route; this script checks the cluster
objects behind the install (the gateway StatefulSet `openshell`, the
dashboard Deployment `openshell-dashboard`, the Agent Sandbox CRD, sandbox
pods, supervisor logs, provider credential hygiene) and exercises a
sandbox's lifecycle, egress policy, CA trust and provider access through
the OpenShell CLI.

Read-only subcommands: status, leftovers.
Write subcommands (lifecycle, egress, ca-trust, maas) create or use a
sandbox and refuse to run without --yes.

Sandbox CRs and their workload pods are named `<workspace>--<name>` (live:
sandbox `b2probe` -> CR and pod `default--b2probe`); the lifecycle check
resolves the pod through the Sandbox CR (workspace-prefixed name, then
owner-reference UID). In-sandbox probes (egress, ca-trust, maas) exec
/usr/bin/curl; when the sandbox image ships no curl (exit code 127) they
report SKIP with a hint instead of FAIL, and a missing curl is never
counted as a successful egress deny.

No token or credential values are ever read or printed. Secret objects are
only ever listed by name; their contents are never fetched.

Every subcommand first prints one `target:` line naming the exact cluster it
is about to talk to (server URL, context, `kubectl auth whoami` user) and
aborts when kubectl cannot authenticate; `--kubeconfig` pins the kubeconfig
file for every kubectl call so a default KUBECONFIG pointing at another
cluster can never silently absorb the run.
"""

import argparse
import json
import os
import re
import shlex
import subprocess
import sys
import time

SANDBOX_CRD = "sandboxes.agents.x-k8s.io"
SANDBOX_API_VERSION = "agents.x-k8s.io/v1beta1"
# Chart 0.1.7 installs the gateway as StatefulSet `openshell` (pod
# `openshell-0`) and the dashboard as Deployment `openshell-dashboard`
# (live objects observed in our testing (OpenShift 4.22, 2026-12)).
GATEWAY_STATEFULSET = "openshell"
DASHBOARD_DEPLOYMENT = "openshell-dashboard"
# The supervisor container inside a supervisor pod (single-container pod;
# upstream crates/openshell-driver-kubernetes/src/sandbox_runtime.rs:572,640).
SUPERVISOR_CONTAINER = "supervisor"
INGRESS_CA_CONFIGMAP = "openshell-ingress-ca"
ADDITIONAL_CA_PREFIX = "openshell-additional-ca-"
WORKLOAD_POLICY_NAME = "openshell-sandbox-workloads"
SUPERVISOR_POLICY_NAME = "openshell-sandbox-supervisors"
NODE_READER_PREFIX = "openshell-node-reader-"
SCC_ANNOTATION = "openshift.io/scc"
RESTRICTED_V2 = "restricted-v2"
KEY_PREFIX_PATTERN = "sk-oai-"
# No default placeholder constant: the runtime injects a *revisioned*
# placeholder (openshell:resolve:env:v<N>_...) into the sandbox's
# OPENAI_API_KEY, and the unversioned string is rejected by the supervisor
# with HTTP 500 credential_unavailable for endpoint-bound credentials
# (upstream crates/openshell-core/src/secrets.rs:833-843). The maas probe
# therefore expands $OPENAI_API_KEY inside the sandbox shell by default;
# --placeholder is an explicit override only.
MANAGED_BY_SELECTOR = "openshell.ai/managed-by=openshell"
SUPERVISOR_COMPONENT_SELECTOR = "openshell.ai/component=supervisor"
# The driver names Sandbox CRs and their workload pods `<workspace>--<name>`
# (live: sandbox b2probe -> CR/pod default--b2probe,
# observed in our testing (OpenShift 4.22, 2026-12)) and creates the
# workspace PVC as `workspace-<cr-name>`, labelled only
# `agents.x-k8s.io/sandbox-name-hash=<hash>`
# (observed in our testing (OpenShift 4.22, 2026-12)).
DEFAULT_WORKSPACE = "default"
# Egress-policy denials surface in supervisor logs with these markers;
# NET:FAIL stays reserved for CA/SSRF failures and is the only FAIL signal
# (live: denied egress logged NET:REFUSE/NET:OPEN [MED] DENIED lines and
# zero NET:FAIL lines, observed in our testing (OpenShift 4.22, 2026-12)).
POLICY_DENIAL_MARKERS = ("NET:REFUSE", "DENIED")
MAX_POLICY_DENIAL_LINES = 5
NO_CURL_DETAIL = (
    "sandbox image has no curl; create the sandbox with --from <image with curl>"
)

CONTEXT_ERROR = (
    "Cannot determine the current kubeconfig context; pass --context or "
    "select a context with kubectl config use-context"
)

# Printed before any check on every subcommand (2026-12-10: a default
# KUBECONFIG pointing at a different cluster silently absorbed validator
# calls as 401s). Only the server URL, context name and whoami username are
# printed; tokens, certificates and kubeconfig contents never are.
TARGET_HEADER = "target: server={server} context={context} user={user}"
AUTH_ERROR = (
    "kubectl cannot authenticate to {server} (check --kubeconfig/--context; "
    "your default KUBECONFIG may point at another cluster)"
)

# Subcommands that change cluster or sandbox state.
WRITE_COMMANDS = ("lifecycle", "egress", "ca-trust", "maas", "policy")


class Report:
    """Collects PASS/FAIL/SKIP lines; any FAIL line makes the run fail."""

    def __init__(self):
        self.failures = 0

    def _emit(self, status, label, detail):
        print(f"{status}: {label}" + (f" ({detail})" if detail else ""))

    def ok(self, label, detail=""):
        self._emit("PASS", label, detail)

    def bad(self, label, detail=""):
        self._emit("FAIL", label, detail)
        self.failures += 1

    def skip(self, label, reason=""):
        self._emit("SKIP", label, reason)

    def info(self, text):
        print(f"INFO: {text}")


def sh(cmd, input=None, timeout=120):
    """Run one subprocess capturing output; a nonzero exit is not an exception."""
    return subprocess.run(
        cmd,
        input=input,
        text=True,
        capture_output=True,
        check=False,
        timeout=timeout,
    )


def kubeconfig_flags(args):
    """Global kubectl flags selecting the kubeconfig file; [] when default."""
    if getattr(args, "kubeconfig", None):
        return ["--kubeconfig", args.kubeconfig]
    return []


def resolve_context(args):
    if args.context:
        return args.context
    # Cached so main() and the cmd_* bodies share one current-context call.
    cached = getattr(args, "resolved_context", None)
    if cached:
        return cached
    result = sh(
        [args.kubectl_bin, *kubeconfig_flags(args), "config", "current-context"],
        timeout=30,
    )
    context = result.stdout.strip()
    if result.returncode or not context:
        raise ValueError(CONTEXT_ERROR)
    args.resolved_context = context
    return context


def kcmd(args, context, *rest, namespace=True):
    cmd = [args.kubectl_bin, *kubeconfig_flags(args), "--context", context]
    if namespace:
        cmd += ["-n", args.namespace]
    return [*cmd, *rest]


def print_target_header(args, context):
    """Print the one `target:` line naming the cluster this run talks to.

    Runs at the start of every subcommand, before any check, from the same
    --context/--kubeconfig flags the checks use: a default
    KUBECONFIG pointing at another cluster once absorbed validator calls
    silently (401s, 2026-12-10). An `auth whoami` Unauthorized/401 aborts
    the run instead of letting checks run against an expired or wrong
    session; any other whoami failure (e.g. a kubectl too old for
    `auth whoami`) falls back to user=unknown and the run continues. Only
    the server URL, context name and whoami username are printed; tokens,
    certificates and kubeconfig contents never are.
    """
    view = sh(
        kcmd(
            args,
            context,
            "config",
            "view",
            "--minify",
            "-o",
            "jsonpath={.clusters[0].cluster.server}",
            namespace=False,
        )
    )
    server = view.stdout.strip() if view.returncode == 0 else "unknown"
    whoami = sh(
        kcmd(
            args,
            context,
            "auth",
            "whoami",
            "-o",
            "jsonpath={.status.userInfo.username}",
            namespace=False,
        )
    )
    user = whoami.stdout.strip() if whoami.returncode == 0 else ""
    print(TARGET_HEADER.format(server=server, context=context, user=user or "unknown"))
    if whoami.returncode != 0:
        detail = whoami.stderr or whoami.stdout
        if "Unauthorized" in detail or "401" in detail:
            raise ValueError(AUTH_ERROR.format(server=server))


def kget_json(args, context, *rest, namespace=True):
    """Run one `kubectl get` and return parsed JSON.

    `-o json` is always appended: kubectl's default output is the human
    table, which json.loads cannot parse (seen live with 0.1.7). Only
    `kubectl get` calls belong here.
    """
    if not rest or rest[0] != "get":
        raise ValueError(f"kget_json wraps 'kubectl get' only; got: {' '.join(rest[:2])}")
    proc = sh(kcmd(args, context, *rest, "-o", "json", namespace=namespace))
    if proc.returncode:
        detail = proc.stderr.strip().splitlines()[-1] if proc.stderr.strip() else "no stderr"
        raise ValueError(f"kubectl {' '.join(rest[:2])} failed: {detail[:200]}")
    return json.loads(proc.stdout)


def ktry(args, context, *rest, namespace=True):
    return sh(kcmd(args, context, *rest, namespace=namespace))


def osh_base(args):
    """OpenShell CLI argv pinned to the requested gateway, when set."""
    return [args.openshell_bin] + (["-g", args.gateway] if args.gateway else [])


def osh_cmd(args, *rest):
    """OpenShell CLI argv for a `sandbox` subcommand with the workspace scope.

    The CLI scopes every resource operation to a workspace (global
    `--workspace`, default `default`, env `OPENSHELL_WORKSPACE`; verified
    against the 0.1.7 `openshell --help` output) and names Sandbox CRs and
    pods `<workspace>--<name>`, so every lifecycle call passes the
    validator's --workspace value through.
    """
    return [*osh_base(args), "--workspace", args.workspace, "sandbox", *rest]


def json_items(data, kind=None):
    items = data.get("items", []) if isinstance(data, dict) else []
    if kind:
        items = [item for item in items if item.get("kind") == kind]
    return items


def object_names(data, kind=None):
    names = []
    for item in json_items(data, kind):
        name = (item.get("metadata") or {}).get("name")
        if name:
            names.append(name)
    return sorted(names)


def poll_until(step, timeout, interval):
    deadline = time.monotonic() + timeout
    while True:
        if step():
            return True
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return False
        time.sleep(min(interval, remaining))


def sandbox_json(args, name, workspace=None):
    cmd = osh_base(args)
    if workspace:
        cmd += ["--workspace", workspace]
    cmd += ["sandbox", "get", name, "--output", "json"]
    proc = sh(cmd, timeout=60)
    if proc.returncode:
        return None
    try:
        return json.loads(proc.stdout)
    except ValueError:
        return None


def sandbox_phase(data):
    if not isinstance(data, dict):
        return None
    for source in (data, data.get("status") if isinstance(data.get("status"), dict) else {}):
        for key in ("phase", "state"):
            value = source.get(key)
            if isinstance(value, str):
                return value
    return None


def sandbox_cr_name(workspace, name):
    """Sandbox CRs and their workload pods are named `<workspace>--<name>`.

    Live: sandbox b2probe -> CR and pod default--b2probe
    (observed in our testing (OpenShift 4.22, 2026-12)).
    """
    return f"{workspace}--{name}"


def find_sandbox_pod(pod_items, sandbox_name, sandbox_uid=None):
    """The workload pod is named after the Sandbox CR, which the driver
    names `<workspace>--<name>` (live: sandbox b2probe -> CR and pod
    default--b2probe, observed in our testing (OpenShift 4.22, 2026-12));
    fall back to the owner reference carrying the created Sandbox UID
    (verified live: pod default--b2probe2 is owned by Sandbox
    default--b2probe2, observed in our testing
    (OpenShift 4.22, 2026-12)).
    Callers must pass the workspace-prefixed CR name, not the bare CLI name.
    """
    for pod in pod_items:
        if (pod.get("metadata") or {}).get("name") == sandbox_name:
            return pod
    if sandbox_uid:
        for pod in pod_items:
            for owner in (pod.get("metadata") or {}).get("ownerReferences") or []:
                if owner.get("uid") == sandbox_uid:
                    return pod
    return None


def supervisor_log_scan(args, context, limit, report):
    """Scan supervisor pod logs; return (netfail, denials) findings.

    CA and SSRF failures surface only as a bare `NET:FAIL [LOW]` line in
    supervisor pod logs, so NET:FAIL lines are the failure signal
    (observed in our testing (OpenShift 4.22, 2026-12)). `NET:REFUSE` and
    `DENIED` lines are egress-policy
    denials — the expected markers when a sandbox probes a blocked host —
    and are returned separately as informational findings; they are never
    counted as NET:FAIL (live: observed in our testing
    (OpenShift 4.22, 2026-12), where every denial logged `NET:REFUSE [MED] DENIED ...` or
    `NET:OPEN [MED] DENIED ...` and zero lines were NET:FAIL). Only the
    matched diagnostic lines are kept; nothing else is printed.
    """
    netfail = []
    denials = []
    try:
        pods = kget_json(args, context, "get", "pods", "-l", SUPERVISOR_COMPONENT_SELECTOR)
    except ValueError as error:
        report.skip("supervisor log scan", str(error))
        return netfail, denials
    pod_items = [p for p in json_items(pods) if (p.get("metadata") or {}).get("name")]
    if not pod_items:
        report.info("no supervisor pods found in the namespace")
    for item in pod_items:
        pod_name = item["metadata"]["name"]
        # The supervisor pod has a single container named `supervisor`;
        # name it explicitly so the scan never reads a sidecar's log.
        proc = ktry(args, context, "logs", "-c", SUPERVISOR_CONTAINER, pod_name, f"--tail={limit}")
        if proc.returncode:
            report.skip(f"supervisor log scan {pod_name}", proc.stderr.strip()[:200])
            continue
        for line in proc.stdout.splitlines():
            stripped = line.strip()
            if "NET:FAIL" in stripped:
                netfail.append((pod_name, stripped))
            elif any(marker in stripped for marker in POLICY_DENIAL_MARKERS):
                denials.append((pod_name, stripped))
    return netfail, denials


def print_policy_denials(denials, report):
    """Print informational policy-denial lines (capped) with the count."""
    for pod_name, line in denials[:MAX_POLICY_DENIAL_LINES]:
        report.info(f"{pod_name}: {line}")
    hidden = len(denials) - MAX_POLICY_DENIAL_LINES
    if hidden > 0:
        report.info(f"... {hidden} further policy-denial line(s) not printed")


def ensure_ready_sandbox(args, report):
    data = sandbox_json(args, args.sandbox)
    if data is None:
        report.bad(f"sandbox {args.sandbox} exists and is Ready", "not found via openshell CLI")
        return False
    phase = sandbox_phase(data)
    if phase != "Ready":
        report.bad(f"sandbox {args.sandbox} exists and is Ready", f"phase is {phase or 'unknown'}")
        return False
    report.ok(f"sandbox {args.sandbox} exists and is Ready")
    return True


def probe_parts(stdout):
    """Split `curl -w '%{http_code}\\n'` output into (http_code, body)."""
    lines = stdout.splitlines()
    if lines and lines[-1].strip().isdigit():
        code = int(lines[-1].strip())
        return code, stdout[: stdout.rfind(lines[-1])]
    # curl -w appends the code right after the response body. A single-line
    # JSON body (no trailing newline, e.g. MaaS /v1/chat/completions) glues the
    # code to the last body line, so no standalone digit line exists; match the
    # trailing 3-digit code instead of failing the probe on formatting.
    glued = re.search(r"(\d{3})\s*$", stdout)
    if glued:
        return int(glued.group(1)), stdout[: glued.start()]
    return None, stdout


def sandbox_curl(args, url, max_time, input=None):
    cmd = [
        *osh_base(args),
        "sandbox",
        "exec",
        "-n",
        args.sandbox,
        "--no-login-shell",
        "--",
        args.curl_path,
        "-sS",
        "--max-time",
        str(max_time),
        "-w",
        "%{http_code}\n",
    ]
    if input is not None:
        cmd += ["-H", "content-type: application/json", "-d", "@-"]
    cmd.append(url)
    return sh(cmd, input=input, timeout=max_time + 60)


def request_ok(proc):
    code, _ = probe_parts(proc.stdout)
    return proc.returncode == 0 and code is not None and 200 <= code < 400


def curl_missing(proc):
    """True when the in-sandbox binary was not found (remote exit code 127).

    The live sandbox image (odh-openshell-sandbox, RHEL 9.8 minimal) ships
    no curl/openssl/python, so `sandbox exec -- /usr/bin/curl ...` exits 127
    with "/usr/bin/curl: No such file or directory"
    (observed in our testing (OpenShift 4.22, 2026-12)). rc=127 says nothing
    about TLS trust or egress policy — it must be reported SKIP, never a
    successful deny and never a FAIL (the live deny check "passed" on
    rc=127 by coincidence, observed in our testing
    (OpenShift 4.22, 2026-12)).
    """
    return proc.returncode == 127


def replica_counts(data):
    """(ready, wanted) from a Deployment/StatefulSet JSON object."""
    spec = data.get("spec") or {}
    status = data.get("status") or {}
    wanted = spec.get("replicas", 1) or 1
    ready = status.get("readyReplicas", 0) or 0
    return ready, wanted


def workload_ready(data):
    """True when readyReplicas covers the desired replicas.

    Works for both the gateway StatefulSet and the dashboard Deployment:
    both carry `spec.replicas` and `status.readyReplicas`.
    """
    ready, wanted = replica_counts(data)
    return ready >= wanted


def cmd_status(args, report):
    context = resolve_context(args)
    for kind, name, label in (
        ("statefulset", GATEWAY_STATEFULSET, "gateway statefulset ready"),
        ("deployment", DASHBOARD_DEPLOYMENT, "dashboard deployment ready"),
    ):
        try:
            data = kget_json(args, context, "get", kind, name)
        except ValueError as error:
            report.bad(label, str(error))
            continue
        ready, wanted = replica_counts(data)
        if workload_ready(data):
            report.ok(label, f"{ready}/{wanted} ready replicas")
        else:
            report.bad(label, f"{ready}/{wanted} ready replicas")

    try:
        crd = kget_json(args, context, "get", "crd", SANDBOX_CRD, namespace=False)
    except ValueError as error:
        report.bad(f"CRD {SANDBOX_CRD} serves {SANDBOX_API_VERSION}", str(error))
    else:
        versions = (crd.get("spec") or {}).get("versions") or []
        served = any(
            v.get("name") == "v1beta1" and v.get("served") for v in versions
        )
        if served:
            report.ok(f"CRD {SANDBOX_CRD} serves {SANDBOX_API_VERSION}")
        else:
            report.bad(
                f"CRD {SANDBOX_CRD} serves {SANDBOX_API_VERSION}",
                "v1beta1 is not in the served version list",
            )

    if args.expect_additional_ca:
        proc = ktry(
            args,
            context,
            "get",
            "configmap",
            INGRESS_CA_CONFIGMAP,
            "-o",
            "jsonpath={.metadata.name}",
        )
        if proc.returncode == 0:
            report.ok(f"ConfigMap {INGRESS_CA_CONFIGMAP} present")
        else:
            report.bad(
                f"ConfigMap {INGRESS_CA_CONFIGMAP} present",
                "not found; option a (additional ingress CA) is not configured",
            )

    netfail, denials = supervisor_log_scan(args, context, args.log_lines, report)
    if netfail:
        for pod_name, line in netfail:
            report.info(f"{pod_name}: {line}")
        report.bad(
            "no NET:FAIL entries in supervisor logs",
            f"{len(netfail)} line(s); CA or SSRF failures log only this marker",
        )
    else:
        report.ok("no NET:FAIL entries in supervisor logs")
    if denials:
        print_policy_denials(denials, report)
        report.info(
            f"{len(denials)} policy-denial line(s) (NET:REFUSE/DENIED) in supervisor logs; "
            "counted as informational, separate from NET:FAIL"
        )

    list_sandbox_runtime_classes(args, context, report, args.expect_runtime_class)


def list_sandbox_runtime_classes(args, context, report, expect):
    try:
        data = kget_json(args, context, "get", SANDBOX_CRD)
    except ValueError as error:
        report.skip("Sandbox CR listing", str(error))
        return
    sandboxes = [s for s in json_items(data) if (s.get("metadata") or {}).get("name")]
    try:
        pods = kget_json(args, context, "get", "pods")
    except ValueError as error:
        report.skip("pod listing for runtime classes", str(error))
        return
    pod_items = json_items(pods)
    if not sandboxes:
        report.info("no Sandbox resources in the namespace")
    mismatch = False
    for sandbox in sandboxes:
        meta = sandbox.get("metadata") or {}
        name = meta["name"]
        pod = find_sandbox_pod(pod_items, name, meta.get("uid"))
        if pod is None:
            report.info(f"sandbox {name}: no workload pod found")
            if expect:
                report.bad(
                    f"runtime class of sandbox {name}",
                    "no workload pod (a parked cluster leaves CRs without pods)",
                )
                mismatch = True
            continue
        runtime = (pod.get("spec") or {}).get("runtimeClassName") or "(none)"
        pod_name = (pod.get("metadata") or {}).get("name")
        report.info(f"sandbox {name} pod {pod_name} runtimeClassName {runtime}")
        if expect and runtime != expect:
            report.bad(
                f"runtime class of sandbox {name}",
                f"expected {expect}, found {runtime}",
            )
            mismatch = True
    if expect and not sandboxes:
        report.bad(
            f"all sandbox pods use runtime class {expect}",
            "no Sandbox resources to verify against",
        )
        mismatch = True
    if expect and not mismatch and sandboxes:
        report.ok(f"all sandbox pods use runtime class {expect}")


def cmd_lifecycle(args, report):
    context = resolve_context(args)
    name = args.sandbox_name
    cr_name = sandbox_cr_name(args.workspace, name)
    pvc_name = f"workspace-{cr_name}"

    proc = sh(osh_cmd(args, "create", "--name", name, "--detach", "--", "sleep", "900"))
    if proc.returncode:
        raise ValueError(
            f"sandbox create failed rc={proc.returncode}: {proc.stderr.strip()[:200]}"
        )
    report.ok(f"sandbox {name} created via openshell CLI")

    last_phase = {}

    def ready():
        data = sandbox_json(args, name, workspace=args.workspace)
        last_phase["value"] = sandbox_phase(data)
        return last_phase["value"] == "Ready"

    if poll_until(ready, args.timeout, 5.0):
        report.ok(f"sandbox {name} reached the Ready phase", f"within {args.timeout}s")
    else:
        report.bad(
            f"sandbox {name} reached the Ready phase",
            f"last phase {last_phase.get('value') or 'unknown'} after {args.timeout}s",
        )

    # Fetch the Sandbox CR first: the workload pod is named after the CR
    # (`<workspace>--<name>`) and the CR UID drives the owner-reference
    # fallback (an earlier version matched by the bare CLI name, which never matched the
    # workspace-prefixed pod and no UID was passed, so the SCC check could
    # not find pod default--validate-o13; live evidence observed in our
    # testing (OpenShift 4.22, 2026-12)).
    sandbox_uid = None
    try:
        cr = kget_json(args, context, "get", SANDBOX_CRD, cr_name)
    except ValueError as error:
        report.skip(f"Sandbox CR {cr_name}", str(error))
    else:
        sandbox_uid = (cr.get("metadata") or {}).get("uid")
        report.ok(f"Sandbox CR {cr_name} found", f"uid {sandbox_uid}" if sandbox_uid else "no uid set")

    try:
        pods = kget_json(args, context, "get", "pods")
    except ValueError as error:
        report.skip("workload pod SCC check", str(error))
    else:
        pod = find_sandbox_pod(json_items(pods), cr_name, sandbox_uid)
        if pod is None:
            report.bad(
                "workload pod SCC check",
                f"no workload pod for Sandbox CR {cr_name} (matched by pod name or "
                f"owner-reference uid; pods are named <workspace>--<name>)",
            )
        else:
            pod_name = (pod.get("metadata") or {}).get("name") or cr_name
            annotations = (pod.get("metadata") or {}).get("annotations") or {}
            scc = annotations.get(SCC_ANNOTATION)
            if scc == RESTRICTED_V2:
                report.ok(f"workload pod runs under SCC {RESTRICTED_V2}", f"pod {pod_name}")
            elif scc is None:
                report.bad(
                    f"workload pod runs under SCC {RESTRICTED_V2}",
                    f"pod {pod_name} has no {SCC_ANNOTATION} annotation",
                )
            else:
                report.bad(
                    f"workload pod runs under SCC {RESTRICTED_V2}",
                    f"pod {pod_name} annotation says {scc}",
                )
            security = (pod.get("spec") or {}).get("securityContext") or {}
            if security.get("runAsNonRoot") is False:
                report.bad("workload pod runAsNonRoot", "securityContext.runAsNonRoot is false")
            else:
                report.info(f"workload pod securityContext.runAsNonRoot={security.get('runAsNonRoot')}")

    # The driver creates PVC `workspace-<cr-name>` labelled only
    # `agents.x-k8s.io/sandbox-name-hash=<hash>`, so check the PVC by name
    # and require phase Bound (an earlier version
    # openshell.ai/sandbox-attachable* label grep never matched live,
    # observed in our testing (OpenShift 4.22, 2026-12)).
    proc = ktry(args, context, "get", "pvc", pvc_name, "-o", "json")
    if proc.returncode:
        detail = proc.stderr.strip()[:200] or "not found"
        if args.allow_no_pvc:
            report.skip(
                "workspace PVC present",
                f"{pvc_name} not found; --allow-no-pvc was given ({detail})",
            )
        else:
            report.bad("workspace PVC present", f"PVC {pvc_name} not found ({detail})")
    else:
        try:
            data = json.loads(proc.stdout)
        except ValueError:
            report.skip("workspace PVC present", "kubectl returned non-JSON output")
        else:
            phase = ((data.get("status") or {}).get("phase")) or "unknown"
            if phase == "Bound":
                report.ok("workspace PVC present", f"{pvc_name} Bound")
            else:
                report.bad(
                    "workspace PVC present",
                    f"PVC {pvc_name} phase is {phase}, expected Bound",
                )

    proc = sh(osh_cmd(args, "delete", name))
    if proc.returncode:
        report.bad(f"sandbox {name} delete", f"rc={proc.returncode}: {proc.stderr.strip()[:200]}")
    else:
        report.ok(f"sandbox {name} delete requested")

    if poll_until(
        lambda: sandbox_json(args, name, workspace=args.workspace) is None,
        args.timeout,
        5.0,
    ):
        report.ok(f"sandbox {name} is gone after delete")
    else:
        report.bad(f"sandbox {name} is gone after delete", f"still present after {args.timeout}s")


def cmd_egress(args, report):
    if not ensure_ready_sandbox(args, report):
        return
    proc = sandbox_curl(args, args.deny_url, args.max_time)
    code, _ = probe_parts(proc.stdout)
    if curl_missing(proc):
        # Never count a missing curl as a successful deny (live false PASS,
        # observed in our testing (OpenShift 4.22, 2026-12)).
        report.skip("deny target unreachable from sandbox", NO_CURL_DETAIL)
    elif proc.returncode != 0:
        report.ok(
            "deny target unreachable from sandbox",
            f"{args.deny_url} refused (rc={proc.returncode})",
        )
    else:
        report.bad(
            "deny target unreachable from sandbox",
            f"{args.deny_url} was reachable, HTTP {code}",
        )

    proc = sandbox_curl(args, args.allow_url, args.max_time)
    code, _ = probe_parts(proc.stdout)
    if curl_missing(proc):
        report.skip("allow target reachable from sandbox", NO_CURL_DETAIL)
    elif request_ok(proc):
        report.ok("allow target reachable from sandbox", f"{args.allow_url} HTTP {code}")
    else:
        detail = f"{args.allow_url} rc={proc.returncode} HTTP {code}"
        if proc.stderr.strip():
            detail += f"; {proc.stderr.strip()[:160]}"
        report.bad("allow target reachable from sandbox", detail)


def cmd_catrust(args, report):
    context = resolve_context(args)
    if not ensure_ready_sandbox(args, report):
        return
    before, before_denials = supervisor_log_scan(args, context, args.log_lines, report)
    proc = sandbox_curl(args, args.url, args.max_time)
    code, _ = probe_parts(proc.stdout)
    if curl_missing(proc):
        report.skip("HTTPS request from sandbox trusted the ingress CA", NO_CURL_DETAIL)
        return  # no request was made, so a NET:FAIL diff after it proves nothing
    if request_ok(proc):
        report.ok("HTTPS request from sandbox trusted the ingress CA", f"{args.url} HTTP {code}")
    else:
        report.bad(
            "HTTPS request from sandbox trusted the ingress CA",
            f"{args.url} rc={proc.returncode} HTTP {code}",
        )
    after, after_denials = supervisor_log_scan(args, context, args.log_lines, report)
    known = set(before)
    new = [entry for entry in after if entry not in known]
    if new:
        for pod_name, line in new:
            report.info(f"new NET:FAIL in {pod_name}: {line}")
        report.bad("no new NET:FAIL entries after the request", f"{len(new)} new line(s)")
    else:
        report.ok("no new NET:FAIL entries after the request")
    new_denials = [entry for entry in after_denials if entry not in set(before_denials)]
    if new_denials:
        print_policy_denials(new_denials, report)
        report.info(
            f"{len(new_denials)} new policy-denial line(s) (NET:REFUSE/DENIED) after the "
            "request; informational, separate from NET:FAIL"
        )


def cmd_maas(args, report):
    if not ensure_ready_sandbox(args, report):
        return
    body = json.dumps(
        {
            "model": args.model,
            "messages": [{"role": "user", "content": "Reply with the single word: ok"}],
            "max_tokens": 8,
        }
    )
    # The sandbox client sends the placeholder credential; the supervisor
    # rewrites it gateway-side, so the real key never enters the sandbox. The
    # runtime injects a *revisioned* placeholder (openshell:resolve:env:v<N>_...)
    # into the sandbox's OPENAI_API_KEY; the unversioned form is rejected by
    # the supervisor with HTTP 500 credential_unavailable for endpoint-bound
    # credentials (upstream crates/openshell-core/src/secrets.rs:833-843). By
    # default the bearer is therefore expanded inside the sandbox shell from
    # the sandbox's own $OPENAI_API_KEY, so the value never appears in argv or
    # in any output; --placeholder overrides it. Neither the placeholder nor
    # any key is ever printed.
    exec_prefix = [
        *osh_base(args),
        "sandbox",
        "exec",
        "-n",
        args.sandbox,
        "--no-login-shell",
        "--",
    ]
    if args.placeholder is not None:
        cmd = [
            *exec_prefix,
            args.curl_path,
            "-sS",
            "--max-time",
            str(args.max_time),
            "-H",
            "content-type: application/json",
            "-H",
            f"authorization: Bearer {args.placeholder}",
            "-d",
            "@-",
            "-w",
            "%{http_code}\n",
            args.maas_url,
        ]
    else:
        # The sandbox shell expands $OPENAI_API_KEY, so the placeholder value
        # never leaves the sandbox.
        script = (
            f"exec {shlex.quote(args.curl_path)} -sS --max-time {args.max_time}"
            ' -H "content-type: application/json"'
            ' -H "authorization: Bearer $OPENAI_API_KEY"'
            ' -d @- -w "%{http_code}\\n"'
            f" {shlex.quote(args.maas_url)}"
        )
        cmd = [*exec_prefix, "/bin/sh", "-c", script]
    proc = sh(cmd, input=body, timeout=args.max_time + 60)
    if curl_missing(proc):
        report.skip("MaaS chat completion returned choices", NO_CURL_DETAIL)
    else:
        code, payload = probe_parts(proc.stdout)
        data = None
        if payload:
            try:
                data = json.loads(payload)
            except ValueError:
                data = None
        if proc.returncode == 0 and code is not None and 200 <= code < 300 and isinstance(data, dict) and "choices" in data:
            report.ok("MaaS chat completion returned choices", f"HTTP {code}")
        else:
            report.bad(
                "MaaS chat completion returned choices",
                f"rc={proc.returncode} HTTP {code}"
                + ("; response body had no choices" if data is not None else "; response was not JSON"),
            )

    total = 0
    scan_failed = False
    scans = (
        (
            "environment",
            [
                *osh_base(args),
                "sandbox",
                "exec",
                "-n",
                args.sandbox,
                "--no-login-shell",
                "--",
                "/bin/sh",
                "-c",
                f"printenv | grep -c '{KEY_PREFIX_PATTERN}'",
            ],
        ),
        (
            "files",
            [
                *osh_base(args),
                "sandbox",
                "exec",
                "-n",
                args.sandbox,
                "--no-login-shell",
                "--",
                "/bin/sh",
                "-c",
                "grep -rIhs -o '" + KEY_PREFIX_PATTERN + "' " + " ".join(args.scan_paths) + " 2>/dev/null | wc -l",
            ],
        ),
    )
    for label, scan_cmd in scans:
        proc = sh(scan_cmd, timeout=180)
        if proc.returncode not in (0, 1):
            scan_failed = True
            report.bad(f"key scan inside sandbox ({label})", f"scan command failed rc={proc.returncode}")
            continue
        try:
            count = int((proc.stdout.strip().splitlines() or ["0"])[-1])
        except ValueError:
            scan_failed = True
            report.bad(f"key scan inside sandbox ({label})", "scan produced no count")
            continue
        total += count
    if scan_failed:
        return
    if total:
        report.bad(
            "no real provider key inside sandbox",
            f"{total} match(es) for the key prefix in env and files; matched values are never printed",
        )
    else:
        report.ok("no real provider key inside sandbox", "environment and files scanned for the key prefix")


# One sh script, run once inside the sandbox; prints KEY=VALUE lines only.
# access(2) and `test -w` ignore Landlock, so each probe makes the real call.
POLICY_PROBE_SCRIPT = r"""
while IFS=: read -r k v; do
  case "$k" in Seccomp|NoNewPrivs) echo "$k=$(echo $v)";; esac
done < /proc/self/status
probe_write() {
  echo "${1}_MODE=$(stat -c %A "$2" 2>/dev/null || echo missing)"
  f="$2/.osh-policy-probe.$$"
  if ( : > "$f" ) 2>/dev/null; then echo "${1}=allowed"; rm -f "$f"; else echo "${1}=denied"; fi
}
probe_read() {
  echo "${1}_MODE=$(stat -c %A "$2" 2>/dev/null || echo missing)"
  if ls -a "$2" >/dev/null 2>&1; then echo "${1}=allowed"; else echo "${1}=denied"; fi
}
probe_write DENY_WRITE "$1"
probe_read DENY_READ "$2"
probe_write WORKDIR "$3"
"""


def parse_kv(stdout):
    values = {}
    for line in stdout.splitlines():
        key, sep, value = line.partition("=")
        if sep and key.strip():
            values[key.strip()] = value.strip()
    return values


def mode_allows_other(mode, bit):
    """True when an `ls -l` style mode string grants `bit` ('r', 'w', 'x') to others."""
    if not mode or len(mode) < 10:
        return False
    index = {"r": 7, "w": 8, "x": 9}[bit]
    return mode[index] in (bit, "t", "s") if bit == "x" else mode[index] == bit


def cmd_policy(args, report):
    if not ensure_ready_sandbox(args, report):
        return
    proc = sh(
        [*osh_base(args), "--workspace", args.workspace, "policy", "get", args.sandbox, "--full", "-o", "json"],
        timeout=60,
    )
    data = None
    if proc.returncode == 0:
        try:
            data = json.loads(proc.stdout)
        except ValueError:
            data = None
    if not isinstance(data, dict):
        report.bad("policy get returns JSON", f"rc={proc.returncode}")
    else:
        status = data.get("status")
        if status == "effective":
            report.ok(
                "sandbox policy is effective",
                f"version {data.get('version')} active {data.get('active_version')} source {data.get('policy_source')}",
            )
        else:
            report.bad("sandbox policy is effective", f"status {status!r}")
        policy = data.get("policy") if isinstance(data.get("policy"), dict) else {}
        fs = policy.get("filesystem_policy")
        if isinstance(fs, dict):
            report.ok(
                "policy has a filesystem_policy",
                f"read_only {len(fs.get('read_only') or [])} read_write {len(fs.get('read_write') or [])} "
                f"include_workdir {fs.get('include_workdir')}",
            )
        else:
            report.bad("policy has a filesystem_policy", "missing")
        landlock = policy.get("landlock") if isinstance(policy.get("landlock"), dict) else {}
        compat = landlock.get("compatibility")
        if compat == "hard_requirement":
            report.ok("landlock compatibility is hard_requirement (fails closed)")
        elif args.require_hard_landlock:
            report.bad("landlock compatibility is hard_requirement (fails closed)", f"is {compat!r}")
        else:
            report.info(
                f"landlock compatibility is {compat!r}; best_effort starts the sandbox without "
                "Landlock on a kernel that lacks it (pass --require-hard-landlock to fail on this)"
            )
        rules = policy.get("network_policies") or {}
        report.info(f"{len(rules)} network rule(s): {', '.join(sorted(rules)) or 'none'}")
    proc = sh(
        osh_cmd(
            args, "exec", "-n", args.sandbox, "--no-login-shell", "--",
            "sh", "-c", POLICY_PROBE_SCRIPT, "probe", args.deny_write, args.deny_read, args.workdir,
        ),
        timeout=90,
    )
    if proc.returncode == 127 or (proc.returncode and not proc.stdout.strip()):
        report.skip("in-sandbox policy probes", f"exec failed rc={proc.returncode} (no sh in image?)")
        return
    kv = parse_kv(proc.stdout)
    if kv.get("Seccomp") == "2":
        report.ok("seccomp filter mode active", "Seccomp: 2")
    else:
        report.bad("seccomp filter mode active", f"Seccomp: {kv.get('Seccomp')}")
    if kv.get("NoNewPrivs") == "1":
        report.ok("no_new_privs set")
    else:
        report.bad("no_new_privs set", f"NoNewPrivs: {kv.get('NoNewPrivs')}")
    mode = kv.get("DENY_WRITE_MODE", "missing")
    label = f"write to {args.deny_write} denied (world-writable, outside policy)"
    if not mode_allows_other(mode, "w"):
        report.skip(label, f"mode {mode}; not world-writable, so a denial would not prove Landlock")
    elif kv.get("DENY_WRITE") == "denied":
        report.ok(label, f"mode {mode}")
    else:
        report.bad(label, f"write {kv.get('DENY_WRITE')}, mode {mode}")
    mode = kv.get("DENY_READ_MODE", "missing")
    label = f"listing {args.deny_read} denied (world-readable, outside policy)"
    if not (mode_allows_other(mode, "r") and mode_allows_other(mode, "x")):
        report.skip(label, f"mode {mode}; not world-readable, so a denial would not prove Landlock")
    elif kv.get("DENY_READ") == "denied":
        report.ok(label, f"mode {mode}")
    else:
        report.bad(label, f"list {kv.get('DENY_READ')}, mode {mode}")
    if kv.get("WORKDIR") == "allowed":
        report.ok(f"write to workdir {args.workdir} allowed")
    else:
        report.bad(f"write to workdir {args.workdir} allowed", f"write {kv.get('WORKDIR')}")


def cmd_leftovers(args, report):
    context = resolve_context(args)
    try:
        core = kget_json(args, context, "get", "serviceaccounts,configmaps,services,persistentvolumeclaims,secrets")
        rbac = kget_json(args, context, "get", "roles,rolebindings")
        netpols = kget_json(args, context, "get", "networkpolicies")
    except ValueError as error:
        raise ValueError(f"namespace listing failed: {error}") from None
    sas = object_names(core, "ServiceAccount")
    cms = object_names(core, "ConfigMap")
    svcs = object_names(core, "Service")
    pvcs = object_names(core, "PersistentVolumeClaim")
    secret_names = object_names(core, "Secret")
    roles = object_names(rbac, "Role")
    role_bindings = object_names(rbac, "RoleBinding")
    policies = object_names(netpols, "NetworkPolicy")

    def mark(kind_name, name, pool):
        state = "PRESENT" if name in pool else "absent"
        report.info(f"{state}: {kind_name}/{name}")

    report.info("teardown-list scan (docs/reference/security-review.md section 4); secrets are listed by name only")

    for name in ("openshell-certgen",):
        mark("serviceaccount", name, sas)
        mark("role", name, roles)
        mark("rolebinding", name, role_bindings)

    for name in (
        "openshell-server-tls",
        "openshell-client-tls",
        "openshell-jwt-keys",
        "openshell-credential-storage-key-encryption-key",
        "openshell-gateway-db",
        "openshell-dashboard-oidc",
    ):
        mark("secret (name only)", name, secret_names)
    for prefix in ("sh.helm.release.v1.openshell.", "sh.helm.release.v1.openshell-dashboard."):
        hits = [n for n in secret_names if n.startswith(prefix)]
        report.info(
            f"{'PRESENT' if hits else 'absent'}: secret (name only) {prefix}* ({len(hits)} object(s))"
        )

    for name in ("openshell-installer", "openshell-oidc-ca", INGRESS_CA_CONFIGMAP):
        mark("configmap", name, cms)
    ca_hits = [n for n in cms if n.startswith(ADDITIONAL_CA_PREFIX)]
    report.info(
        f"{'PRESENT' if ca_hits else 'absent'}: configmap {ADDITIONAL_CA_PREFIX}* ({len(ca_hits)} object(s))"
    )

    for name in (WORKLOAD_POLICY_NAME, SUPERVISOR_POLICY_NAME):
        mark("networkpolicy", name, policies)
    for kind_name, prefix, pool in (
        ("networkpolicy", "os-control-", policies),
        ("networkpolicy", "os-shared-control-", policies),
        ("service", "os-boundary-", svcs),
        ("service", "os-supervisor-", svcs),
        ("secret (name only)", "os-sandbox-", secret_names),
        ("secret (name only)", "os-supervisor-", secret_names),
        ("secret (name only)", "os-pull-", secret_names),
    ):
        hits = [n for n in pool if n.startswith(prefix)]
        report.info(f"{'PRESENT' if hits else 'absent'}: {kind_name} {prefix}* ({len(hits)} object(s))")

    report.info(
        "persistentvolumeclaims still present: "
        + (", ".join(pvcs) if pvcs else "none")
    )

    sandbox_proc = ktry(args, context, "get", SANDBOX_CRD, "-o", "json")
    if sandbox_proc.returncode == 0:
        sandbox_names = object_names(json.loads(sandbox_proc.stdout))
        report.info(
            "Sandbox CRs still present: "
            + (", ".join(sandbox_names) if sandbox_names else "none")
        )
    else:
        report.info("Sandbox CRD not reachable; Sandbox CR listing skipped")

    pods_proc = ktry(args, context, "get", "pods", "-l", MANAGED_BY_SELECTOR, "-o", "json")
    if pods_proc.returncode == 0:
        pod_names = object_names(json.loads(pods_proc.stdout))
        report.info(
            "openshell-managed pods still present: "
            + (", ".join(pod_names) if pod_names else "none")
        )

    cluster_proc = ktry(
        args,
        context,
        "get",
        "clusterrole,clusterrolebinding",
        f"{NODE_READER_PREFIX}{args.namespace}",
        namespace=False,
    )
    state = "PRESENT" if cluster_proc.returncode == 0 else "absent"
    report.info(
        f"{state}: cluster-scoped {NODE_READER_PREFIX}{args.namespace} "
        "(ClusterRole and/or ClusterRoleBinding)"
    )


def sandbox_name(text):
    if len(text) > 19:
        raise argparse.ArgumentTypeError("sandbox names are limited to 19 characters")
    return text


def add_common(sp):
    sp.add_argument("--namespace", required=True, help="OpenShell install namespace")
    sp.add_argument(
        "--context",
        help="Kube context; defaults to the current kubeconfig context",
    )
    sp.add_argument(
        "--kubeconfig",
        help=(
            "kubeconfig file passed to every kubectl call; pin the target "
            "cluster instead of relying on the default KUBECONFIG "
            "(recommended in automation)"
        ),
    )
    sp.add_argument("--kubectl-bin", default="kubectl", help="Path to the kubectl binary")
    sp.add_argument("--openshell-bin", default="openshell", help="Path to the OpenShell CLI")
    sp.add_argument(
        "--gateway",
        default=os.environ.get("OPENSHELL_GATEWAY"),
        help=(
            "the OpenShell gateway name; scripts in this repo register it "
            "under the install namespace"
        ),
    )


def build_parser():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", metavar="command", required=True)

    p = sub.add_parser(
        "status",
        help="read-only install posture: gateway StatefulSet, dashboard Deployment, CRD, CA config, supervisor logs, runtime classes",
    )
    add_common(p)
    p.add_argument(
        "--expect-additional-ca",
        action="store_true",
        help=f"require ConfigMap {INGRESS_CA_CONFIGMAP} to exist (option a)",
    )
    p.add_argument(
        "--expect-runtime-class",
        metavar="NAME",
        help="FAIL unless every sandbox pod uses this runtime class",
    )
    p.add_argument(
        "--log-lines",
        type=int,
        default=500,
        help="how many supervisor log lines to scan for NET:FAIL (default 500)",
    )
    p.set_defaults(func=cmd_status)

    p = sub.add_parser(
        "lifecycle",
        help="create a sandbox, wait for Ready, check SCC and PVC, delete it, confirm it is gone",
    )
    add_common(p)
    p.add_argument("--yes", action="store_true", help="confirm this subcommand makes changes")
    p.add_argument(
        "--sandbox-name",
        type=sandbox_name,
        default="validate-o13",
        help="name for the throwaway sandbox (max 19 characters)",
    )
    p.add_argument(
        "--timeout",
        type=int,
        default=300,
        help="seconds to wait for Ready and for deletion (default 300)",
    )
    p.add_argument(
        "--workspace",
        default=DEFAULT_WORKSPACE,
        help=(
            "workspace scope: Sandbox CRs and pods are named <workspace>--<name> and "
            "the PVC is workspace-<cr-name>; passed to every sandbox CLI call "
            "(default %(default)s)"
        ),
    )
    p.add_argument(
        "--allow-no-pvc",
        action="store_true",
        help="report a missing workspace PVC as SKIP instead of FAIL",
    )
    p.set_defaults(func=cmd_lifecycle)

    p = sub.add_parser(
        "egress",
        help="from an existing sandbox, probe a deny target (must fail) and an allow target (must succeed)",
    )
    add_common(p)
    p.add_argument("--yes", action="store_true", help="confirm this subcommand makes changes")
    p.add_argument("--sandbox", required=True, help="name of an existing sandbox")
    p.add_argument(
        "--deny-url",
        default="https://example.com",
        help="URL that sandbox egress policy must block (default %(default)s)",
    )
    p.add_argument("--allow-url", required=True, help="URL that sandbox egress policy allows")
    p.add_argument("--max-time", type=int, default=20, help="per-probe timeout seconds")
    p.add_argument(
        "--curl-path",
        default="/usr/bin/curl",
        help="curl binary inside the sandbox image (must be policy-allowed)",
    )
    p.set_defaults(func=cmd_egress)

    p = sub.add_parser(
        "ca-trust",
        help="from an existing sandbox, request an HTTPS route signed by the ingress CA and watch for NET:FAIL",
    )
    add_common(p)
    p.add_argument("--yes", action="store_true", help="confirm this subcommand makes changes")
    p.add_argument("--sandbox", required=True, help="name of an existing sandbox")
    p.add_argument("--url", required=True, help="HTTPS route signed by the ingress CA")
    p.add_argument("--max-time", type=int, default=20, help="request timeout seconds")
    p.add_argument(
        "--curl-path",
        default="/usr/bin/curl",
        help="curl binary inside the sandbox image (must be policy-allowed)",
    )
    p.add_argument(
        "--log-lines",
        type=int,
        default=500,
        help="supervisor log lines scanned for NET:FAIL before and after",
    )
    p.set_defaults(func=cmd_catrust)

    p = sub.add_parser(
        "maas",
        help="minimal chat completion from a sandbox through the provider, plus key-hygiene scan",
    )
    add_common(p)
    p.add_argument("--yes", action="store_true", help="confirm this subcommand makes changes")
    p.add_argument("--sandbox", required=True, help="name of an existing sandbox with the provider attached")
    p.add_argument(
        "--maas-url",
        default="https://maas.apps.example.com/v1/chat/completions",
        help="chat completions URL of the provider gateway (stub default; pass the real route)",
    )
    p.add_argument("--model", required=True, help="served model id (discover it with GET /v1/models first)")
    p.add_argument("--max-time", type=int, default=30, help="request timeout seconds")
    p.add_argument(
        "--curl-path",
        default="/usr/bin/curl",
        help="curl binary inside the sandbox image (must be policy-allowed)",
    )
    p.add_argument(
        "--placeholder",
        default=None,
        help="override the bearer credential sent on the probe; by default the "
        "probe reads the sandbox's own $OPENAI_API_KEY inside the sandbox shell "
        "(the value is never printed)",
    )
    p.add_argument(
        "--scan-paths",
        nargs="+",
        default=["/etc", "/tmp", "/root", "/home", "/workspace"],
        help="directories scanned inside the sandbox for real key material",
    )
    p.set_defaults(func=cmd_maas)

    p = sub.add_parser(
        "policy",
        help="effective policy summary plus in-sandbox seccomp, no_new_privs and Landlock probes",
    )
    add_common(p)
    p.add_argument("--yes", action="store_true", help="confirm this subcommand makes changes")
    p.add_argument("--sandbox", required=True, help="name of an existing Ready sandbox")
    p.add_argument("--workspace", default=DEFAULT_WORKSPACE, help="OpenShell workspace of the sandbox")
    p.add_argument(
        "--deny-write",
        default="/var/tmp",
        help="world-writable directory outside the policy; a write there must be denied",
    )
    p.add_argument(
        "--deny-read",
        default="/opt",
        help="world-readable directory outside the policy; listing it must be denied",
    )
    p.add_argument("--workdir", default="/sandbox", help="sandbox workdir; a write there must succeed")
    p.add_argument(
        "--require-hard-landlock",
        action="store_true",
        help="fail unless landlock.compatibility is hard_requirement",
    )
    p.set_defaults(func=cmd_policy)

    p = sub.add_parser(
        "leftovers",
        help="read-only: list teardown-list objects still present in the namespace and on the cluster",
    )
    add_common(p)
    p.set_defaults(func=cmd_leftovers)

    return parser


def main(argv=None):
    args = build_parser().parse_args(argv)
    if args.command in WRITE_COMMANDS and not args.yes:
        print(
            f"Refusing to run '{args.command}': it changes sandbox or cluster state; pass --yes to confirm.",
            file=sys.stderr,
        )
        return 2
    report = Report()
    try:
        context = resolve_context(args)
        # Header before every subcommand body: even a run that fails its
        # first check names the cluster it talked to.
        print_target_header(args, context)
        print(
            f"openshell gateway: {args.gateway}"
            if args.gateway
            else "openshell gateway: (CLI active gateway)"
        )
        args.func(args, report)
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        print(f"Validation stopped: {error}", file=sys.stderr)
        return 1
    return 1 if report.failures else 0


if __name__ == "__main__":
    sys.exit(main())
