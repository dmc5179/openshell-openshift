# SPDX-FileCopyrightText: Copyright (c) 2026 OpenShell contributors
# SPDX-License-Identifier: Apache-2.0
"""Offline unit tests for validate.py; every subprocess call is mocked."""

import importlib.util
import io
import json
import subprocess
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

spec = importlib.util.spec_from_file_location(
    "validate", Path(__file__).with_name("validate.py")
)
validate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(validate)

BASE = [
    "--namespace",
    "openshell",
    "--context",
    "test",
    "--kubectl-bin",
    "kubectl",
    "--openshell-bin",
    "openshell",
]
NAMESPACE = "openshell"


def kubectl(*rest, ns=NAMESPACE, context="test", kc=None):
    cmd = ["kubectl"]
    if kc:
        cmd += ["--kubeconfig", kc]
    cmd += ["--context", context]
    if ns:
        cmd += ["-n", ns]
    return [*cmd, *rest]


def openshell(*rest, gateway=None):
    cmd = ["openshell"]
    if gateway:
        cmd += ["-g", gateway]
    return [*cmd, *rest]


def route(prefix):
    return lambda cmd: tuple(cmd[: len(prefix)]) == tuple(prefix)


def assert_openshell_gateway(testcase, mocked, gateway="gw1"):
    commands = [
        call.args[0] for call in mocked.call_args_list if call.args[0][0] == "openshell"
    ]
    testcase.assertTrue(commands)
    for command in commands:
        testcase.assertEqual(command[:3], ["openshell", "-g", gateway])


SERVER_URL = "https://api.example.invalid:6443"
WHOAMI_USER = "admin"

# Fallback responses for the two target-header probes print_target_header
# runs before any check; explicit routes take precedence, so tests override
# these (see TargetHeaderTests) instead of mutating them.
DEFAULT_HEADER_ROUTES = (
    (route(kubectl("config", "view", "--minify", ns=None)), [(SERVER_URL, 0)]),
    (route(kubectl("auth", "whoami", ns=None)), [(WHOAMI_USER, 0)]),
)


class Clock:
    def __init__(self, now=1000.0):
        self.now = now

    def advance(self, seconds):
        self.now += seconds


class Router:
    """Dispatches mocked subprocess.run calls to queued canned responses."""

    def __init__(self):
        self.routes = []

    def on(self, matcher, *responses):
        self.routes.append((matcher, list(responses)))
        return self

    def run(self, cmd, **_kwargs):
        for matcher, queue in self.routes:
            if matcher(cmd):
                if not queue:
                    raise AssertionError(f"too many calls: {cmd}")
                response = queue.pop(0)
                stdout, code = response[0], response[1]
                stderr = response[2] if len(response) > 2 else ""
                return subprocess.CompletedProcess(cmd, code, stdout=stdout, stderr=stderr)
        for matcher, queue in DEFAULT_HEADER_ROUTES:
            if matcher(cmd):
                stdout, code = queue[0]
                return subprocess.CompletedProcess(cmd, code, stdout=stdout, stderr="")
        raise AssertionError(f"unexpected command: {cmd}")


def workload_json(ready=1, wanted=1):
    """Deployment/StatefulSet shape: spec.replicas vs status.readyReplicas."""
    return {
        "spec": {"replicas": wanted},
        "status": {"readyReplicas": ready},
    }


def crd_json(served=True):
    return {
        "spec": {
            "versions": [
                {"name": "v1beta1", "served": served},
                {"name": "v1alpha1", "served": False},
            ]
        }
    }


def supervisor_pod(name="os-supervisor-sb1"):
    return {"metadata": {"name": name}}


def pod_list(*pods):
    return {"items": list(pods)}


def workload_pod(name, scc="restricted-v2", runtime=None, uid=None):
    pod = {
        "metadata": {
            "name": name,
            "annotations": {"openshift.io/scc": scc} if scc else {},
        },
        "spec": {"securityContext": {"runAsNonRoot": True}},
    }
    if runtime:
        pod["spec"]["runtimeClassName"] = runtime
    if uid:
        pod["metadata"]["ownerReferences"] = [{"uid": uid, "kind": "Sandbox"}]
    return pod


def sandbox_json_ready(name="team-a"):
    return '{"phase": "Ready"}'


class SandboxNamingTests(unittest.TestCase):
    def test_sandbox_cr_name_prefixes_workspace(self):
        """Sandbox CRs and pods are named <workspace>--<name> (live:
        sandbox b2probe -> CR/pod default--b2probe, B2-lifecycle.txt:46-48)."""
        self.assertEqual(validate.sandbox_cr_name("default", "b2probe"), "default--b2probe")
        self.assertEqual(validate.sandbox_cr_name("team-a", "lt15"), "team-a--lt15")


class FindSandboxPodTests(unittest.TestCase):
    def test_matches_workspace_prefixed_pod_name(self):
        pods = [workload_pod("os-supervisor-x"), workload_pod("default--b2probe")]
        found = validate.find_sandbox_pod(pods, "default--b2probe", "uid-1")
        self.assertEqual(found["metadata"]["name"], "default--b2probe")

    def test_bare_cli_name_is_not_matched(self):
        """Defect 1 regression: the workspace-prefixed CR name must be used;
        a lookup with the bare CLI name must not silently succeed."""
        pods = [workload_pod("default--b2probe")]
        self.assertIsNone(validate.find_sandbox_pod(pods, "b2probe", "uid-1"))

    def test_owner_uid_fallback_matches(self):
        pods = [workload_pod("workload-7d9f", uid="cr-uid-9")]
        found = validate.find_sandbox_pod(pods, "default--b2probe", "cr-uid-9")
        self.assertEqual(found["metadata"]["name"], "workload-7d9f")

    def test_owner_uid_fallback_needs_a_uid(self):
        pods = [workload_pod("workload-7d9f", uid="cr-uid-9")]
        self.assertIsNone(validate.find_sandbox_pod(pods, "default--b2probe"))


class ValidateCase(unittest.TestCase):
    def run_main(self, argv, router):
        output = io.StringIO()
        errors = io.StringIO()
        clock = Clock()
        with mock.patch.object(
            validate.subprocess, "run", side_effect=router.run
        ) as mocked:
            with mock.patch.object(
                validate.time, "monotonic", side_effect=lambda: clock.now
            ):
                with mock.patch.object(
                    validate.time, "sleep", side_effect=clock.advance
                ):
                    with redirect_stdout(output), redirect_stderr(errors):
                        code = validate.main(argv)
        return code, output.getvalue(), errors.getvalue(), mocked


class HelpTests(ValidateCase):
    def test_help_lists_all_six_subcommands(self):
        output = io.StringIO()
        with redirect_stdout(output):
            with self.assertRaises(SystemExit) as caught:
                validate.build_parser().parse_args(["--help"])
        self.assertEqual(caught.exception.code, 0)
        for name in ("status", "lifecycle", "egress", "ca-trust", "maas", "policy", "leftovers"):
            self.assertIn(name, output.getvalue())


class StatusTests(ValidateCase):
    @staticmethod
    def status_router(kc=None, **overrides):
        router = Router()
        # Chart 0.1.7: the gateway is StatefulSet `openshell`, not a Deployment
        # (live objects observed in our testing (OpenShift 4.22, 2026-12)).
        router.on(
            route(kubectl("get", "statefulset", validate.GATEWAY_STATEFULSET, kc=kc)),
            (json.dumps(workload_json()), 0),
        )
        router.on(
            route(kubectl("get", "deployment", validate.DASHBOARD_DEPLOYMENT, kc=kc)),
            (json.dumps(workload_json()), 0),
        )
        router.on(
            route(kubectl("get", "crd", validate.SANDBOX_CRD, ns=None, kc=kc)),
            (json.dumps(crd_json()), 0),
        )
        if "configmap" in overrides:
            router.on(
                route(kubectl("get", "configmap", validate.INGRESS_CA_CONFIGMAP, kc=kc)),
                overrides["configmap"],
            )
        router.on(
            route(
                kubectl(
                    "get", "pods", "-l", validate.SUPERVISOR_COMPONENT_SELECTOR, kc=kc
                )
            ),
            (json.dumps(pod_list(supervisor_pod())), 0),
        )
        router.on(
            route(kubectl("logs", "-c", validate.SUPERVISOR_CONTAINER, "os-supervisor-sb1", kc=kc)),
            overrides.get("supervisor_logs", ("INFO everything fine", 0)),
        )
        router.on(
            route(kubectl("get", validate.SANDBOX_CRD, kc=kc)),
            (overrides.get("sandboxes", '{"items": []}'), 0),
        )
        # Longer prefixes are matched first; the -l route above wins over this.
        router.on(
            route(kubectl("get", "pods", kc=kc)),
            (overrides.get("pods_response", '{"items": []}'), 0),
        )
        return router

    def test_status_passes_on_healthy_install(self):
        code, out, _, _ = self.run_main(["status", *BASE], self.status_router())
        self.assertEqual(code, 0)
        self.assertIn("PASS: gateway statefulset ready", out)
        self.assertIn("PASS: dashboard deployment ready", out)
        self.assertIn("PASS: no NET:FAIL entries in supervisor logs", out)

    def test_status_get_calls_request_json_output(self):
        """Defect 1: every kubectl get that feeds json.loads must pass -o json
        (kget_json used to parse kubectl's table output)."""
        code, _, _, mocked = self.run_main(["status", *BASE], self.status_router())
        self.assertEqual(code, 0)
        get_cmds = [
            call.args[0]
            for call in mocked.call_args_list
            if call.args[0] and call.args[0][0] == "kubectl" and "get" in call.args[0]
        ]
        self.assertTrue(get_cmds)
        for cmd in get_cmds:
            self.assertEqual(cmd[-2:], ["-o", "json"], f"get without -o json: {cmd}")

    def test_status_fails_when_gateway_statefulset_not_ready(self):
        router = self.status_router()
        # Replace the gateway route's canned response with a not-ready set.
        router.routes[0] = (
            route(kubectl("get", "statefulset", validate.GATEWAY_STATEFULSET)),
            [(json.dumps(workload_json(ready=0)), 0)],
        )
        code, out, _, _ = self.run_main(["status", *BASE], router)
        self.assertEqual(code, 1)
        self.assertIn("FAIL: gateway statefulset ready", out)
        self.assertIn("0/1 ready replicas", out)

    def test_status_supervisor_logs_target_the_supervisor_container(self):
        """Defect 4: supervisor pod logs are read with -c supervisor."""
        code, _, _, mocked = self.run_main(["status", *BASE], self.status_router())
        self.assertEqual(code, 0)
        logs_cmds = [
            call.args[0]
            for call in mocked.call_args_list
            if call.args[0][:2] == ["kubectl", "--context"] and "logs" in call.args[0]
        ]
        self.assertTrue(logs_cmds)
        for cmd in logs_cmds:
            self.assertIn("-c", cmd)
            self.assertIn(validate.SUPERVISOR_CONTAINER, cmd)

    def test_status_fails_on_netfail_supervisor_log_line(self):
        router = self.status_router(supervisor_logs=("NET:FAIL [LOW] tls error", 0))
        code, out, _, _ = self.run_main(["status", *BASE], router)
        self.assertEqual(code, 1)
        self.assertIn("NET:FAIL [LOW] tls error", out)
        self.assertIn("FAIL: no NET:FAIL entries in supervisor logs", out)

    def test_status_runtime_class_mismatch_fails(self):
        router = self.status_router(
            sandboxes='{"items": [{"metadata": {"name": "team-a", "uid": "sb-1"}}]}',
            pods_response=json.dumps(
                pod_list(workload_pod("team-a", runtime="openshell-kata"))
            ),
        )
        argv = ["status", *BASE, "--expect-runtime-class", "openshell-kata-remote"]
        code, out, _, _ = self.run_main(argv, router)
        self.assertEqual(code, 1)
        self.assertIn("expected openshell-kata-remote, found openshell-kata", out)

    def test_status_requires_additional_ca_configmap_when_asked(self):
        router = self.status_router(configmap=("", 1))
        argv = ["status", *BASE, "--expect-additional-ca"]
        code, out, _, _ = self.run_main(argv, router)
        self.assertEqual(code, 1)
        self.assertIn("FAIL: ConfigMap openshell-ingress-ca present", out)

    def test_status_netrefuse_denials_are_informational_not_failures(self):
        """Fix 4: NET:REFUSE/DENIED lines are policy denials, counted
        separately from NET:FAIL and never a failure (live: denied egress
        logged NET:REFUSE/NET:OPEN [MED] DENIED and zero NET:FAIL,
        B4-egress.txt:27-40)."""
        logs = (
            "NET:REFUSE [MED] DENIED example.com [reason:policy_dns_ineligible]\n"
            "NET:OPEN [MED] DENIED /usr/bin/bash(0) -> example.com:443 "
            "[reason:transparent_tcp_policy_denied]\n"
        )
        router = self.status_router(supervisor_logs=(logs, 0))
        code, out, _, _ = self.run_main(["status", *BASE], router)
        self.assertEqual(code, 0)
        self.assertIn("PASS: no NET:FAIL entries in supervisor logs", out)
        self.assertIn("NET:REFUSE [MED] DENIED example.com", out)
        self.assertIn("2 policy-denial line(s)", out)

    def test_status_netfail_still_fails_when_denials_also_present(self):
        logs = "NET:REFUSE [MED] DENIED example.com\nNET:FAIL [LOW] tls error\n"
        router = self.status_router(supervisor_logs=(logs, 0))
        code, out, _, _ = self.run_main(["status", *BASE], router)
        self.assertEqual(code, 1)
        self.assertIn("FAIL: no NET:FAIL entries in supervisor logs", out)
        self.assertIn("NET:FAIL [LOW] tls error", out)


class LifecycleTests(ValidateCase):
    def lifecycle_router(
        self, pod=None, cr_found=True, pvc="bound", workspace="default", gateway=None
    ):
        cr_name = f"{workspace}--validate-o13"
        pvc_name = f"workspace-{cr_name}"
        router = Router()
        router.on(
            route(
                openshell(
                    "--workspace",
                    workspace,
                    "sandbox",
                    "create",
                    "--name",
                    "validate-o13",
                    "--detach",
                    "--",
                    "sleep",
                    "900",
                    gateway=gateway,
                )
            ),
            ("", 0),
        )
        router.on(
            route(
                openshell(
                    "--workspace", workspace, "sandbox", "get", "validate-o13", "--output", "json",
                    gateway=gateway,
                )
            ),
            (sandbox_json_ready("validate-o13"), 0),
            ("", 1),
        )
        cr_json = (
            json.dumps({"metadata": {"name": cr_name, "uid": "cr-uid-1"}}) if cr_found else ""
        )
        router.on(
            route(kubectl("get", validate.SANDBOX_CRD, cr_name)),
            (cr_json, 0 if cr_found else 1),
        )
        router.on(
            route(kubectl("get", "pods")),
            (
                json.dumps(
                    pod_list(
                        pod or workload_pod(cr_name, scc="restricted-v2", uid="cr-uid-1")
                    )
                ),
                0,
            ),
        )
        pvc_responses = {
            "bound": (
                json.dumps({"metadata": {"name": pvc_name}, "status": {"phase": "Bound"}}),
                0,
            ),
            "pending": (
                json.dumps({"metadata": {"name": pvc_name}, "status": {"phase": "Pending"}}),
                0,
            ),
            "missing": ("", 1),
        }
        router.on(route(kubectl("get", "pvc", pvc_name)), pvc_responses[pvc])
        router.on(
            route(
                openshell(
                    "--workspace", workspace, "sandbox", "delete", "validate-o13",
                    gateway=gateway,
                )
            ),
            ("", 0),
        )
        return router

    def test_lifecycle_full_cycle_passes(self):
        code, out, _, mocked = self.run_main(["lifecycle", *BASE, "--yes"], self.lifecycle_router())
        self.assertEqual(code, 0)
        self.assertIn("PASS: sandbox validate-o13 reached the Ready phase", out)
        self.assertIn("PASS: workload pod runs under SCC restricted-v2", out)
        self.assertIn("PASS: workspace PVC present", out)
        self.assertIn("workspace-default--validate-o13 Bound", out)
        self.assertIn("PASS: sandbox validate-o13 is gone after delete", out)
        called = [call.args[0] for call in mocked.call_args_list]
        self.assertIn(
            openshell(
                "--workspace",
                "default",
                "sandbox",
                "create",
                "--name",
                "validate-o13",
                "--detach",
                "--",
                "sleep",
                "900",
            ),
            called,
        )
        self.assertIn(
            openshell("--workspace", "default", "sandbox", "delete", "validate-o13"), called
        )
        # The Sandbox CR is fetched first; its UID feeds the pod lookup.
        cr_prefix = kubectl("get", validate.SANDBOX_CRD, "default--validate-o13")
        self.assertTrue(
            [cmd for cmd in called if tuple(cmd[: len(cr_prefix)]) == tuple(cr_prefix)],
            "Sandbox CR not fetched before the pod lookup",
        )
        # The PVC is fetched by name (fix 2) and asks for JSON output.
        pvc_prefix = kubectl("get", "pvc", "workspace-default--validate-o13")
        pvc_cmds = [cmd for cmd in called if tuple(cmd[: len(pvc_prefix)]) == tuple(pvc_prefix)]
        self.assertTrue(pvc_cmds, "PVC not fetched by name")
        for cmd in pvc_cmds:
            self.assertEqual(cmd[-2:], ["-o", "json"], f"pvc get without -o json: {cmd}")
        for cmd in called:
            if "pvc" in cmd:
                self.assertNotIn("-l", cmd, f"label-selector PVC listing is back: {cmd}")

    def test_lifecycle_does_not_match_bare_pod_name(self):
        """Defect 1 regression: a pod still carrying the bare CLI name must
        not satisfy the SCC check — the pod is named
        <workspace>--<name> (live: default--validate-o13)."""
        router = self.lifecycle_router(pod=workload_pod("validate-o13", scc="restricted-v2"))
        code, out, _, _ = self.run_main(["lifecycle", *BASE, "--yes"], router)
        self.assertEqual(code, 1)
        self.assertIn("FAIL: workload pod SCC check", out)
        self.assertIn("default--validate-o13", out)

    def test_lifecycle_finds_pod_by_owner_uid_when_name_differs(self):
        pod = workload_pod("workload-5b6d7", scc="restricted-v2", uid="cr-uid-1")
        router = self.lifecycle_router(pod=pod)
        code, out, _, _ = self.run_main(["lifecycle", *BASE, "--yes"], router)
        self.assertEqual(code, 0)
        self.assertIn("PASS: workload pod runs under SCC restricted-v2", out)
        self.assertIn("workload-5b6d7", out)

    def test_lifecycle_skips_cr_lookup_and_still_finds_pod_by_name(self):
        router = self.lifecycle_router(cr_found=False)
        code, out, _, _ = self.run_main(["lifecycle", *BASE, "--yes"], router)
        self.assertEqual(code, 0)
        self.assertIn("SKIP: Sandbox CR default--validate-o13", out)
        self.assertIn("PASS: workload pod runs under SCC restricted-v2", out)

    def test_lifecycle_pvc_pending_fails(self):
        router = self.lifecycle_router(pvc="pending")
        code, out, _, _ = self.run_main(["lifecycle", *BASE, "--yes"], router)
        self.assertEqual(code, 1)
        self.assertIn("FAIL: workspace PVC present", out)
        self.assertIn("Pending", out)

    def test_lifecycle_pvc_missing_fails_without_allow_no_pvc(self):
        router = self.lifecycle_router(pvc="missing")
        code, out, _, _ = self.run_main(["lifecycle", *BASE, "--yes"], router)
        self.assertEqual(code, 1)
        self.assertIn("FAIL: workspace PVC present", out)
        self.assertIn("workspace-default--validate-o13 not found", out)

    def test_lifecycle_pvc_missing_skips_with_allow_no_pvc(self):
        router = self.lifecycle_router(pvc="missing")
        code, out, _, _ = self.run_main(
            ["lifecycle", *BASE, "--yes", "--allow-no-pvc"], router
        )
        self.assertEqual(code, 0)
        self.assertIn("SKIP: workspace PVC present", out)

    def test_lifecycle_nondefault_workspace_prefixes_cr_and_pvc_names(self):
        router = self.lifecycle_router(workspace="team-a")
        code, out, _, mocked = self.run_main(
            ["lifecycle", *BASE, "--yes", "--workspace", "team-a"], router
        )
        self.assertEqual(code, 0)
        self.assertIn("PASS: workload pod runs under SCC restricted-v2", out)
        self.assertIn("workspace-team-a--validate-o13 Bound", out)
        called = [call.args[0] for call in mocked.call_args_list]
        self.assertIn(
            openshell(
                "--workspace",
                "team-a",
                "sandbox",
                "create",
                "--name",
                "validate-o13",
                "--detach",
                "--",
                "sleep",
                "900",
            ),
            called,
        )
        cr_prefix = kubectl("get", validate.SANDBOX_CRD, "team-a--validate-o13")
        self.assertTrue(
            [cmd for cmd in called if tuple(cmd[: len(cr_prefix)]) == tuple(cr_prefix)],
            "Sandbox CR not fetched under the team-a workspace prefix",
        )

    def test_lifecycle_refuses_without_yes(self):
        code, out, errors, mocked = self.run_main(["lifecycle", *BASE], Router())
        self.assertEqual(code, 2)
        self.assertEqual(mocked.call_count, 0)
        self.assertIn("pass --yes", errors)
        self.assertNotIn("PASS", out)

    def test_gateway_pins_every_openshell_call(self):
        code, out, _, mocked = self.run_main(
            ["lifecycle", *BASE, "--gateway", "gw1", "--yes"],
            self.lifecycle_router(gateway="gw1"),
        )
        self.assertEqual(code, 0, out)
        assert_openshell_gateway(self, mocked)


class WriteGuardsTests(ValidateCase):
    def test_write_subcommands_refuse_without_yes(self):
        cases = {
            "lifecycle": [],
            "egress": ["--sandbox", "team-a", "--allow-url", "https://allowed.example.com"],
            "ca-trust": ["--sandbox", "team-a", "--url", "https://app.apps.example.com"],
            "maas": ["--sandbox", "team-a", "--model", "granite-3-8b"],
            "policy": ["--sandbox", "team-a"],
        }
        for command, extra in cases.items():
            with self.subTest(command=command):
                code, _, errors, mocked = self.run_main([command, *BASE, *extra], Router())
                self.assertEqual(code, 2)
                self.assertEqual(mocked.call_count, 0)
                self.assertIn("pass --yes", errors)


class EgressTests(ValidateCase):
    def egress_router(self, deny=("", 1), allow=("200\n", 0)):
        router = Router()
        router.on(
            route(openshell("sandbox", "get", "team-a", "--output", "json")),
            (sandbox_json_ready("team-a"), 0),
        )
        router.on(
            route(openshell("sandbox", "exec", "-n", "team-a", "--no-login-shell", "--")),
            deny,
            allow,
        )
        return router

    def run_egress(self, router, extra=()):
        argv = ["egress", *BASE, "--yes", "--sandbox", "team-a", *extra]
        return self.run_main(argv, router)

    def test_egress_deny_blocked_allow_reachable_passes(self):
        code, out, _, _ = self.run_egress(
            self.egress_router(),
            ("--deny-url", "https://blocked.example.com", "--allow-url", "https://allowed.example.com"),
        )
        self.assertEqual(code, 0)
        self.assertIn("PASS: deny target unreachable from sandbox", out)
        self.assertIn("PASS: allow target reachable from sandbox", out)

    def test_egress_fails_when_allow_target_is_blocked(self):
        router = self.egress_router(allow=("", 7))
        code, out, _, _ = self.run_egress(
            router,
            ("--deny-url", "https://blocked.example.com", "--allow-url", "https://allowed.example.com"),
        )
        self.assertEqual(code, 1)
        self.assertIn("FAIL: allow target reachable from sandbox", out)

    def test_egress_fails_when_deny_target_is_reachable(self):
        router = self.egress_router(deny=("200\n", 0))
        code, out, _, _ = self.run_egress(
            router,
            ("--deny-url", "https://blocked.example.com", "--allow-url", "https://allowed.example.com"),
        )
        self.assertEqual(code, 1)
        self.assertIn("FAIL: deny target unreachable from sandbox", out)

    def test_egress_deny_rc127_skips_and_never_passes(self):
        """Fix 3: rc=127 means the sandbox image has no curl — it must be
        SKIP with the --from hint, never a successful deny (live false PASS,
        B4-egress.txt:14,17-19)."""
        router = self.egress_router(
            deny=("/bin/bash: line 1: /usr/bin/curl: No such file or directory\n", 127)
        )
        code, out, _, _ = self.run_egress(
            router,
            ("--deny-url", "https://blocked.example.com", "--allow-url", "https://allowed.example.com"),
        )
        self.assertEqual(code, 0)
        self.assertIn("SKIP: deny target unreachable from sandbox", out)
        self.assertIn("sandbox image has no curl", out)
        self.assertNotIn("PASS: deny target unreachable from sandbox", out)

    def test_egress_allow_rc127_skips_and_never_fails(self):
        """Fix 3: the allow probe must SKIP on rc=127, not FAIL (live false
        negative, B4-egress.txt:15,17-19)."""
        router = self.egress_router(allow=("", 127))
        code, out, _, _ = self.run_egress(
            router,
            ("--deny-url", "https://blocked.example.com", "--allow-url", "https://allowed.example.com"),
        )
        self.assertEqual(code, 0)
        self.assertIn("SKIP: allow target reachable from sandbox", out)
        self.assertNotIn("FAIL: allow target reachable from sandbox", out)
        self.assertIn("PASS: deny target unreachable from sandbox", out)

    def test_egress_both_probes_rc127_skip_both(self):
        router = self.egress_router(deny=("", 127), allow=("", 127))
        code, out, _, _ = self.run_egress(
            router,
            ("--deny-url", "https://blocked.example.com", "--allow-url", "https://allowed.example.com"),
        )
        self.assertEqual(code, 0)
        self.assertEqual(out.count("SKIP:"), 2)
        self.assertNotIn("FAIL: ", out)


class CaTrustTests(ValidateCase):
    def catrust_router(self, response=("200\n", 0), after_logs="", gateway=None):
        router = Router()
        router.on(
            route(
                openshell(
                    "sandbox", "get", "team-a", "--output", "json", gateway=gateway
                )
            ),
            (sandbox_json_ready("team-a"), 0),
        )
        router.on(
            route(kubectl("get", "pods", "-l", validate.SUPERVISOR_COMPONENT_SELECTOR)),
            (json.dumps(pod_list(supervisor_pod())), 0),
            (json.dumps(pod_list(supervisor_pod())), 0),
        )
        router.on(
            route(kubectl("logs", "-c", validate.SUPERVISOR_CONTAINER, "os-supervisor-sb1")),
            ("INFO ok", 0),
            (after_logs, 0),
        )
        router.on(
            route(
                openshell(
                    "sandbox", "exec", "-n", "team-a", "--no-login-shell", "--",
                    gateway=gateway,
                )
            ),
            response,
        )
        return router

    def run_catrust(self, router):
        argv = ["ca-trust", *BASE, "--yes", "--sandbox", "team-a", "--url", "https://app.apps.example.com"]
        return self.run_main(argv, router)

    def test_ca_trust_passes_without_new_netfail(self):
        code, out, _, _ = self.run_catrust(self.catrust_router())
        self.assertEqual(code, 0)
        self.assertIn("PASS: HTTPS request from sandbox trusted the ingress CA", out)
        self.assertIn("PASS: no new NET:FAIL entries after the request", out)

    def test_ca_trust_fails_and_reports_new_netfail_lines(self):
        router = self.catrust_router(response=("", 60), after_logs="NET:FAIL [LOW] ca verify failed\n")
        code, out, _, _ = self.run_catrust(router)
        self.assertEqual(code, 1)
        self.assertIn("FAIL: HTTPS request from sandbox trusted the ingress CA", out)
        self.assertIn("NET:FAIL [LOW] ca verify failed", out)
        self.assertIn("FAIL: no new NET:FAIL entries after the request", out)

    def test_ca_trust_rc127_skips_instead_of_fail(self):
        """Fix 3: no curl in the sandbox image (rc 127) is a SKIP with the
        --from hint, not a CA-trust failure (live false negative,
        B3-ca-trust.txt:33,36-38)."""
        router = self.catrust_router(response=("", 127))
        code, out, _, _ = self.run_catrust(router)
        self.assertEqual(code, 0)
        self.assertIn("SKIP: HTTPS request from sandbox trusted the ingress CA", out)
        self.assertIn("sandbox image has no curl", out)
        self.assertNotIn("FAIL: ", out)
        self.assertNotIn("PASS: HTTPS request", out)

    def test_ca_trust_new_netrefuse_lines_are_informational(self):
        """Fix 4: NET:REFUSE/DENIED lines appearing after the request are
        reported as policy denials, separately from the NET:FAIL diff."""
        router = self.catrust_router(
            response=("200\n", 0),
            after_logs="NET:REFUSE [MED] DENIED example.com [reason:policy_dns_ineligible]\n",
        )
        code, out, _, _ = self.run_catrust(router)
        self.assertEqual(code, 0)
        self.assertIn("PASS: HTTPS request from sandbox trusted the ingress CA", out)
        self.assertIn("PASS: no new NET:FAIL entries after the request", out)
        self.assertIn("NET:REFUSE [MED] DENIED example.com", out)
        self.assertIn("1 new policy-denial line(s)", out)

    def test_gateway_pins_every_openshell_call(self):
        code, out, _, mocked = self.run_main(
            [
                "ca-trust", *BASE, "--gateway", "gw1", "--yes", "--sandbox", "team-a",
                "--url", "https://app.apps.example.com",
            ],
            self.catrust_router(gateway="gw1"),
        )
        self.assertEqual(code, 0, out)
        assert_openshell_gateway(self, mocked)


POLICY_FULL = {
    "status": "effective",
    "version": 7,
    "active_version": 7,
    "policy_source": "sandbox",
    "policy": {
        "filesystem_policy": {
            "include_workdir": True,
            "read_only": ["/bin", "/usr"],
            "read_write": ["/tmp"],
        },
        "landlock": {"compatibility": "best_effort"},
        "network_policies": {"r1": {}},
    },
}

PROBE_OK = (
    "Seccomp=2\nNoNewPrivs=1\n"
    "DENY_WRITE_MODE=drwxrwxrwt\nDENY_WRITE=denied\n"
    "DENY_READ_MODE=drwxr-xr-x\nDENY_READ=denied\n"
    "WORKDIR_MODE=drwxrwsr-x\nWORKDIR=allowed\n"
)


class PolicyTests(ValidateCase):
    def policy_router(self, policy=None, probe=(PROBE_OK, 0), gateway=None):
        router = Router()
        router.on(
            route(
                openshell(
                    "sandbox", "get", "team-a", "--output", "json", gateway=gateway
                )
            ),
            (sandbox_json_ready("team-a"), 0),
        )
        router.on(
            route(
                openshell(
                    "--workspace", "default", "policy", "get", "team-a", "--full",
                    "-o", "json", gateway=gateway,
                )
            ),
            (json.dumps(POLICY_FULL if policy is None else policy), 0),
        )
        router.on(
            route(
                openshell(
                    "--workspace", "default", "sandbox", "exec", "-n", "team-a",
                    "--no-login-shell", "--", "sh", "-c", gateway=gateway,
                )
            ),
            probe,
        )
        return router

    def run_policy(self, router, *extra):
        return self.run_main(["policy", *BASE, "--yes", "--sandbox", "team-a", *extra], router)

    def test_policy_passes_with_landlock_enforced(self):
        code, out, _, mocked = self.run_policy(self.policy_router())
        self.assertEqual(code, 0, out)
        self.assertIn("PASS: sandbox policy is effective", out)
        self.assertIn("PASS: seccomp filter mode active", out)
        self.assertIn("PASS: no_new_privs set", out)
        self.assertIn("PASS: write to /var/tmp denied", out)
        self.assertIn("PASS: listing /opt denied", out)
        self.assertIn("PASS: write to workdir /sandbox allowed", out)
        self.assertIn("INFO: landlock compatibility is 'best_effort'", out)
        exec_cmd = mocked.call_args_list[-1].args[0]
        self.assertEqual(exec_cmd[-3:], ["/var/tmp", "/opt", "/sandbox"])

    def test_gateway_pins_every_openshell_call(self):
        code, out, _, mocked = self.run_main(
            ["policy", *BASE, "--gateway", "gw1", "--yes", "--sandbox", "team-a"],
            self.policy_router(gateway="gw1"),
        )
        self.assertEqual(code, 0, out)
        assert_openshell_gateway(self, mocked)

    def test_policy_fails_when_world_writable_dir_is_writable(self):
        probe = PROBE_OK.replace("DENY_WRITE=denied", "DENY_WRITE=allowed")
        code, out, _, _ = self.run_policy(self.policy_router(probe=(probe, 0)))
        self.assertEqual(code, 1)
        self.assertIn("FAIL: write to /var/tmp denied", out)

    def test_policy_skips_probe_when_dir_not_world_writable(self):
        probe = PROBE_OK.replace("DENY_WRITE_MODE=drwxrwxrwt", "DENY_WRITE_MODE=drwxr-xr-x")
        code, out, _, _ = self.run_policy(self.policy_router(probe=(probe, 0)))
        self.assertEqual(code, 0)
        self.assertIn("SKIP: write to /var/tmp denied", out)

    def test_policy_skips_read_probe_when_dir_missing(self):
        probe = PROBE_OK.replace("DENY_READ_MODE=drwxr-xr-x", "DENY_READ_MODE=missing")
        code, out, _, _ = self.run_policy(self.policy_router(probe=(probe, 0)))
        self.assertEqual(code, 0)
        self.assertIn("SKIP: listing /opt denied", out)

    def test_policy_require_hard_landlock_fails_on_best_effort(self):
        code, out, _, _ = self.run_policy(self.policy_router(), "--require-hard-landlock")
        self.assertEqual(code, 1)
        self.assertIn("FAIL: landlock compatibility is hard_requirement", out)

    def test_policy_hard_landlock_passes(self):
        policy = json.loads(json.dumps(POLICY_FULL))
        policy["policy"]["landlock"]["compatibility"] = "hard_requirement"
        code, out, _, _ = self.run_policy(self.policy_router(policy=policy), "--require-hard-landlock")
        self.assertEqual(code, 0, out)

    def test_policy_fails_without_seccomp_or_nnp(self):
        probe = PROBE_OK.replace("Seccomp=2", "Seccomp=0").replace("NoNewPrivs=1", "NoNewPrivs=0")
        code, out, _, _ = self.run_policy(self.policy_router(probe=(probe, 0)))
        self.assertEqual(code, 1)
        self.assertIn("FAIL: seccomp filter mode active", out)
        self.assertIn("FAIL: no_new_privs set", out)

    def test_policy_fails_when_not_effective_or_no_filesystem_policy(self):
        policy = {"status": "pending", "policy": {}}
        code, out, _, _ = self.run_policy(self.policy_router(policy=policy))
        self.assertEqual(code, 1)
        self.assertIn("FAIL: sandbox policy is effective", out)
        self.assertIn("FAIL: policy has a filesystem_policy", out)

    def test_policy_skips_probes_without_shell(self):
        code, out, _, _ = self.run_policy(self.policy_router(probe=("", 127)))
        self.assertEqual(code, 0)
        self.assertIn("SKIP: in-sandbox policy probes", out)


class ProbePartsTests(unittest.TestCase):
    """probe_parts splits `curl -w '%{http_code}\\n'` output into
    (http_code, body). The glued-code fallback was added after a live MaaS
    run where curl appended the code directly to a single-line JSON body (no
    trailing newline), so no standalone digit line existed."""

    def test_glued_code_on_one_line_json_body(self):
        code, body = validate.probe_parts('{"choices":[]}200')
        self.assertEqual((code, body), (200, '{"choices":[]}'))

    def test_normal_multiline_case_still_works(self):
        code, body = validate.probe_parts('{"choices": []}\n200\n')
        self.assertEqual((code, body), (200, '{"choices": []}\n'))

    def test_body_ending_in_digits_with_separate_code_line_takes_the_code_line(self):
        """A body whose last line ends in digits (here even containing the
        code as a substring) must not shadow the separate code line."""
        code, body = validate.probe_parts("count: 200\n200\n")
        self.assertEqual((code, body), (200, "count: 200\n"))


class MaasTests(ValidateCase):
    CHAT_RESPONSE = '{"choices": [{"message": {"role": "assistant", "content": "ok"}}]}\n200\n'

    def maas_router(self, chat=None, env_scan=("0\n", 1), file_scan=("0\n", 0)):
        router = Router()
        router.on(
            route(openshell("sandbox", "get", "team-a", "--output", "json")),
            (sandbox_json_ready("team-a"), 0),
        )
        # In-sandbox /bin/sh -c probes (env scan, file scan, and the default
        # chat probe, which now runs curl through the sandbox shell so that
        # $OPENAI_API_KEY is expanded in-sandbox) are told apart by the first
        # word of the script. Register them before the generic exec route.
        def sh_probe(first_word):
            base = openshell(
                "sandbox", "exec", "-n", "team-a", "--no-login-shell", "--", "/bin/sh", "-c"
            )
            return lambda cmd: (
                tuple(cmd[: len(base)]) == tuple(base)
                and cmd[len(base)].split()[:1] == [first_word]
            )

        router.on(sh_probe("printenv"), env_scan)
        router.on(sh_probe("grep"), file_scan)
        # Generic exec route: the direct-argv chat probe (--placeholder
        # override path) and the fallback for any other in-sandbox probe.
        router.on(
            route(openshell("sandbox", "exec", "-n", "team-a", "--no-login-shell", "--")),
            chat or (self.CHAT_RESPONSE, 0),
        )
        return router

    def run_maas(self, router, extra=()):
        argv = ["maas", *BASE, "--yes", "--sandbox", "team-a", "--model", "granite-3-8b", *extra]
        return self.run_main(argv, router)

    def test_maas_choices_and_clean_scan_pass(self):
        code, out, _, _ = self.run_maas(self.maas_router())
        self.assertEqual(code, 0)
        self.assertIn("PASS: MaaS chat completion returned choices", out)
        self.assertIn("PASS: no real provider key inside sandbox", out)

    def test_maas_fails_when_response_has_no_choices(self):
        router = self.maas_router(chat=('{"error": "nope"}\n200\n', 0))
        code, out, _, _ = self.run_maas(router)
        self.assertEqual(code, 1)
        self.assertIn("FAIL: MaaS chat completion returned choices", out)
        self.assertIn("response body had no choices", out)

    def test_maas_chat_rc127_skips_and_key_scan_still_runs(self):
        """Fix 3: maas skips the curl-based chat probe on rc=127 with the
        --from hint; the /bin/sh key scan is curl-independent and runs."""
        router = self.maas_router(chat=("", 127))
        code, out, _, _ = self.run_maas(router)
        self.assertEqual(code, 0)
        self.assertIn("SKIP: MaaS chat completion returned choices", out)
        self.assertIn("sandbox image has no curl", out)
        self.assertIn("PASS: no real provider key inside sandbox", out)

    def test_maas_probe_defaults_to_sandbox_openai_api_key(self):
        """Default: the bearer is expanded inside the sandbox shell from the
        sandbox's own $OPENAI_API_KEY (the runtime injects a revisioned
        placeholder there); the probe command carries no hard-coded
        placeholder and prints no value."""
        code, out, _, mocked = self.run_maas(self.maas_router())
        self.assertEqual(code, 0)
        probes = [
            call.args[0]
            for call in mocked.call_args_list
            if "exec" in call.args[0]
            and any("authorization" in str(part) for part in call.args[0])
        ]
        self.assertEqual(len(probes), 1)
        cmd = probes[0]
        self.assertIn("/bin/sh", cmd)
        self.assertIn("Bearer $OPENAI_API_KEY", cmd[-1])
        self.assertNotIn("openshell:resolve:env:", cmd[-1])
        self.assertNotIn("Bearer $OPENAI_API_KEY", out)

    def test_maas_probe_placeholder_override_is_used_verbatim(self):
        """--placeholder overrides the in-sandbox $OPENAI_API_KEY expansion:
        the given value rides on the authorization header of the direct curl
        argv (no shell wrapper) and is never printed."""
        override = "openshell:resolve:env:v3_abc123"
        code, out, _, mocked = self.run_maas(
            self.maas_router(), extra=("--placeholder", override)
        )
        self.assertEqual(code, 0)
        probes = [
            call.args[0]
            for call in mocked.call_args_list
            if f"authorization: Bearer {override}" in call.args[0]
        ]
        self.assertEqual(len(probes), 1)
        cmd = probes[0]
        self.assertNotIn("/bin/sh", cmd)
        header_index = cmd.index(f"authorization: Bearer {override}")
        self.assertEqual(cmd[header_index - 1], "-H")
        self.assertNotIn(override, out)

    def test_maas_key_found_fails_without_printing_the_key(self):
        leaked = "sk-oai-supersecretvalue123"
        router = self.maas_router(
            env_scan=("2\n", 0),
            file_scan=("0\n", 0),
        )
        # Plant the key in scan stderr to prove the script never echoes it.
        def poisoned_run(cmd, **_kwargs):
            result = router.run(cmd)
            if "/bin/sh" in cmd:
                return subprocess.CompletedProcess(
                    cmd, result.returncode, stdout=result.stdout, stderr=f"grep: {leaked}"
                )
            return result

        output = io.StringIO()
        errors = io.StringIO()
        clock = Clock()
        with mock.patch.object(validate.subprocess, "run", side_effect=poisoned_run):
            with mock.patch.object(validate.time, "monotonic", side_effect=lambda: clock.now):
                with mock.patch.object(validate.time, "sleep", side_effect=clock.advance):
                    with redirect_stdout(output), redirect_stderr(errors):
                        code = validate.main(
                            ["maas", *BASE, "--yes", "--sandbox", "team-a", "--model", "granite-3-8b"]
                        )
        self.assertEqual(code, 1)
        self.assertIn("FAIL: no real provider key inside sandbox", out := output.getvalue())
        self.assertIn("2 match(es)", out)
        self.assertNotIn(leaked, out)
        self.assertNotIn(leaked, errors.getvalue())


class LeftoversTests(ValidateCase):
    def leftovers_router(self):
        core = {
            "items": [
                {"kind": "Secret", "metadata": {"name": "openshell-server-tls"}},
                {"kind": "ConfigMap", "metadata": {"name": "openshell-installer"}},
            ]
        }
        rbac = {
            "items": [
                {"kind": "Role", "metadata": {"name": "openshell-certgen"}},
                {"kind": "RoleBinding", "metadata": {"name": "openshell-certgen"}},
            ]
        }
        router = Router()
        router.on(
            route(kubectl("get", "serviceaccounts,configmaps,services,persistentvolumeclaims,secrets")),
            (json.dumps(core), 0),
        )
        router.on(route(kubectl("get", "roles,rolebindings")), (json.dumps(rbac), 0))
        router.on(
            route(kubectl("get", "networkpolicies")),
            ('{"items": [{"kind": "NetworkPolicy", "metadata": {"name": "openshell-sandbox-workloads"}}]}', 0),
        )
        router.on(route(kubectl("get", validate.SANDBOX_CRD)), ("", 1))
        router.on(route(kubectl("get", "pods", "-l", validate.MANAGED_BY_SELECTOR)), ('{"items": []}', 0))
        router.on(
            route(kubectl("get", "clusterrole,clusterrolebinding", "openshell-node-reader-openshell", ns=None)),
            ("", 1),
        )
        return router

    def test_leftovers_reports_present_and_absent_without_failing(self):
        code, out, _, mocked = self.run_main(["leftovers", *BASE], self.leftovers_router())
        self.assertEqual(code, 0)
        self.assertIn("PRESENT: secret (name only)/openshell-server-tls", out)
        self.assertIn("PRESENT: role/openshell-certgen", out)
        self.assertIn("absent: configmap/openshell-ingress-ca", out)
        self.assertIn("PRESENT: networkpolicy/openshell-sandbox-workloads", out)
        self.assertIn("absent: cluster-scoped openshell-node-reader-openshell", out)
        self.assertNotIn("FAIL", out)
        # Sandbox CR and managed-pod listings are parsed with json.loads, so
        # they must ask kubectl for JSON output.
        called = [call.args[0] for call in mocked.call_args_list]
        for prefix in (
            kubectl("get", validate.SANDBOX_CRD),
            kubectl("get", "pods", "-l", validate.MANAGED_BY_SELECTOR),
        ):
            matching = [cmd for cmd in called if tuple(cmd[: len(prefix)]) == tuple(prefix)]
            self.assertTrue(matching, f"no kubectl call matching {prefix}")
            for cmd in matching:
                self.assertEqual(cmd[-2:], ["-o", "json"], f"listing without -o json: {cmd}")


class TargetHeaderTests(ValidateCase):
    """The `target:` header, --kubeconfig pinning and the 401 fail-fast.

    Added after a worker's default KUBECONFIG pointed at another cluster
    (expired token) and validator calls went there silently as 401s
    (2026-12-10)."""

    KC = "/tmp/lab-kubeconfig"

    def test_gateway_environment_variable_is_the_default(self):
        with mock.patch.dict(
            validate.os.environ, {"OPENSHELL_GATEWAY": "env-gw"}, clear=True
        ):
            args = validate.build_parser().parse_args(["status", *BASE])
        self.assertEqual(args.gateway, "env-gw")

    def test_help_lists_kubeconfig_on_every_subcommand(self):
        for command in ("status", "lifecycle", "egress", "ca-trust", "maas", "leftovers"):
            with self.subTest(command=command):
                output = io.StringIO()
                with redirect_stdout(output):
                    with self.assertRaises(SystemExit) as caught:
                        validate.build_parser().parse_args([command, "--help"])
                self.assertEqual(caught.exception.code, 0)
                self.assertIn("--kubeconfig", output.getvalue())

    def test_header_prints_server_context_user_before_any_check(self):
        code, out, _, mocked = self.run_main(
            ["status", *BASE], StatusTests.status_router()
        )
        self.assertEqual(code, 0)
        self.assertIn(
            f"target: server={SERVER_URL} context=test user={WHOAMI_USER}", out
        )
        self.assertIn("openshell gateway: (CLI active gateway)", out)
        # The header probes are the first two subprocess calls of the run.
        first, second = (call.args[0] for call in mocked.call_args_list[:2])
        self.assertIn("config", first)
        self.assertIn("view", first)
        self.assertIn("whoami", second)

    def test_header_prints_selected_openshell_gateway(self):
        code, out, _, _ = self.run_main(
            ["status", *BASE, "--gateway", "gw1"], StatusTests.status_router()
        )
        self.assertEqual(code, 0)
        self.assertIn("openshell gateway: gw1", out)

    def test_kubeconfig_is_passed_to_every_kubectl_call(self):
        router = StatusTests.status_router(kc=self.KC)
        # The header probes are kubectl calls too, so they need the flag as
        # well; these explicit kc routes assert exactly that.
        router.on(
            route(kubectl("config", "view", "--minify", ns=None, kc=self.KC)),
            (SERVER_URL, 0),
        )
        router.on(
            route(kubectl("auth", "whoami", ns=None, kc=self.KC)), (WHOAMI_USER, 0)
        )
        code, _, _, mocked = self.run_main(
            ["status", *BASE, "--kubeconfig", self.KC], router
        )
        self.assertEqual(code, 0)
        kubectl_cmds = [
            call.args[0] for call in mocked.call_args_list if call.args[0][0] == "kubectl"
        ]
        self.assertTrue(kubectl_cmds)
        for cmd in kubectl_cmds:
            self.assertIn("--kubeconfig", cmd)
            self.assertEqual(cmd[cmd.index("--kubeconfig") + 1], self.KC)
        # The header probes are kubectl calls too, so they carry the flag.
        self.assertTrue(
            [cmd for cmd in kubectl_cmds if "config" in cmd and "view" in cmd]
        )
        self.assertTrue([cmd for cmd in kubectl_cmds if "whoami" in cmd])

    def test_no_kubeconfig_flag_is_added_when_not_given(self):
        code, _, _, mocked = self.run_main(
            ["status", *BASE], StatusTests.status_router()
        )
        self.assertEqual(code, 0)
        for call in mocked.call_args_list:
            self.assertNotIn("--kubeconfig", call.args[0])

    def test_whoami_unauthorized_fails_fast_before_checks(self):
        router = Router()
        router.on(
            route(kubectl("auth", "whoami", ns=None)),
            (
                "",
                1,
                "Error from server (Unauthorized): the server has asked for "
                "the client to provide credentials",
            ),
        )
        code, out, errors, mocked = self.run_main(["status", *BASE], router)
        self.assertEqual(code, 1)
        self.assertIn(f"kubectl cannot authenticate to {SERVER_URL}", errors)
        self.assertIn("(check --kubeconfig/--context; your default KUBECONFIG may point at another cluster)", errors)
        # The header still names the target, with user=unknown...
        self.assertIn(f"target: server={SERVER_URL} context=test user=unknown", out)
        # ...but no check ran: only the two header probes were spawned.
        self.assertNotIn("PASS:", out)
        self.assertNotIn("FAIL:", out)
        self.assertEqual(mocked.call_count, 2)

    def test_whoami_unsupported_falls_back_to_unknown_and_continues(self):
        """Old kubectl/CLI without `auth whoami` support is user=unknown, not
        a failure; only Unauthorized/401 aborts."""
        router = StatusTests.status_router()
        router.on(
            route(kubectl("auth", "whoami", ns=None)),
            ("", 1, "error: the server doesn't have a resource type SelfSubjectReview"),
        )
        code, out, _, _ = self.run_main(["status", *BASE], router)
        self.assertEqual(code, 0)
        self.assertIn(f"target: server={SERVER_URL} context=test user=unknown", out)
        self.assertIn("PASS: gateway statefulset ready", out)

    def test_header_line_contains_no_token_like_strings(self):
        code, out, _, _ = self.run_main(
            ["status", *BASE], StatusTests.status_router()
        )
        self.assertEqual(code, 0)
        header = next(line for line in out.splitlines() if line.startswith("target:"))
        for token_like in ("Bearer ", "eyJ", "BEGIN", "sha256~", "token=", "-----"):
            self.assertNotIn(token_like, header)


if __name__ == "__main__":
    unittest.main()
