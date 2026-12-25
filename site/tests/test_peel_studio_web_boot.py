"""Offline unit tests for site/ops/peel_studio_web_boot.py."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path
from typing import Any

# Allow importing the standalone script under site/ops/
OPS_DIR = Path(__file__).resolve().parent.parent / "ops"
if str(OPS_DIR) not in sys.path:
    sys.path.insert(0, str(OPS_DIR))

import peel_studio_web_boot as boot  # noqa: E402


def _proc(argv: list[str], *, returncode: int = 0, stdout: str = "", stderr: str = "") -> subprocess.CompletedProcess[str]:
    return subprocess.CompletedProcess(args=argv, returncode=returncode, stdout=stdout, stderr=stderr)


def _container_payload(
    *,
    name: str = "/peel-studio-web",
    status: str = "exited",
    health: str | None = None,
    host_ip: str = "100.64.0.10",
    host_port: str = "8080",
) -> str:
    state: dict[str, Any] = {"Status": status}
    if health is not None:
        state["Health"] = {"Status": health}
    payload = [
        {
            "Name": name,
            "State": state,
            "HostConfig": {
                "PortBindings": {
                    "8080/tcp": [{"HostIp": host_ip, "HostPort": host_port}],
                }
            },
        }
    ]
    return json.dumps(payload)


TAILSCALE_IP_OUT = "4: tailscale0    inet 100.64.0.10/32 scope global tailscale0\\       valid_lft forever preferred_lft forever\n"


def test_skips_cleanly_when_tailscale_not_ready() -> None:
    calls: list[list[str]] = []

    def runner(argv: list[str]) -> subprocess.CompletedProcess[str]:
        calls.append(argv)
        return _proc(argv, returncode=1, stdout="", stderr="Device does not exist")

    rc = boot.ensure_container_started(runner)
    assert rc == 0
    assert calls == [
        ["/usr/sbin/ip", "-4", "-o", "addr", "show", "dev", "tailscale0", "scope", "global"]
    ]


def test_skips_without_disruption_when_running_healthy_or_starting() -> None:
    for health in ("healthy", "starting"):
        calls: list[list[str]] = []

        def runner(argv: list[str], _h: str = health) -> subprocess.CompletedProcess[str]:
            calls.append(argv)
            if argv[0] == "/usr/sbin/ip":
                return _proc(argv, stdout=TAILSCALE_IP_OUT)
            if argv[:2] == ["/usr/bin/docker", "inspect"]:
                return _proc(argv, stdout=_container_payload(status="running", health=_h))
            raise AssertionError(f"Unexpected command: {argv}")

        rc = boot.ensure_container_started(runner)
        assert rc == 0
        assert calls == [
            ["/usr/sbin/ip", "-4", "-o", "addr", "show", "dev", "tailscale0", "scope", "global"],
            ["/usr/bin/docker", "inspect", "peel-studio-web"],
        ]


def test_starts_only_when_exited_or_created_and_port_matches_tailscale_ip() -> None:
    for initial_status in ("exited", "created"):
        calls: list[list[str]] = []

        def runner(argv: list[str], _s: str = initial_status) -> subprocess.CompletedProcess[str]:
            calls.append(argv)
            if argv[0] == "/usr/sbin/ip":
                return _proc(argv, stdout=TAILSCALE_IP_OUT)
            if argv[:2] == ["/usr/bin/docker", "inspect"]:
                return _proc(argv, stdout=_container_payload(status=_s))
            if argv == ["/usr/bin/docker", "start", "peel-studio-web"]:
                return _proc(argv, stdout="peel-studio-web\n")
            raise AssertionError(f"Unexpected command: {argv}")

        rc = boot.ensure_container_started(runner)
        assert rc == 0
        assert calls == [
            ["/usr/sbin/ip", "-4", "-o", "addr", "show", "dev", "tailscale0", "scope", "global"],
            ["/usr/bin/docker", "inspect", "peel-studio-web"],
            ["/usr/bin/docker", "start", "peel-studio-web"],
        ]


def test_refuses_to_start_when_port_binding_mismatches_live_tailscale_ip() -> None:
    for bad_ip in ("0.0.0.0", "", "100.64.0.99", "127.0.0.1"):
        calls: list[list[str]] = []

        def runner(argv: list[str], _ip: str = bad_ip) -> subprocess.CompletedProcess[str]:
            calls.append(argv)
            if argv[0] == "/usr/sbin/ip":
                return _proc(argv, stdout=TAILSCALE_IP_OUT)
            if argv[:2] == ["/usr/bin/docker", "inspect"]:
                return _proc(argv, stdout=_container_payload(status="exited", host_ip=_ip))
            raise AssertionError(f"Must not run start on mismatched IP: {argv}")

        rc = boot.ensure_container_started(runner)
        assert rc == 1
        assert len(calls) == 2


def test_refuses_to_recreate_missing_container() -> None:
    calls: list[list[str]] = []

    def runner(argv: list[str]) -> subprocess.CompletedProcess[str]:
        calls.append(argv)
        if argv[0] == "/usr/sbin/ip":
            return _proc(argv, stdout=TAILSCALE_IP_OUT)
        if argv[:2] == ["/usr/bin/docker", "inspect"]:
            return _proc(argv, returncode=1, stdout="[]", stderr="No such object")
        raise AssertionError(f"Must not attempt recreate/start: {argv}")

    rc = boot.ensure_container_started(runner)
    assert rc == 1
    assert len(calls) == 2
