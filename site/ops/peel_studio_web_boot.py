#!/usr/bin/python3 -I
"""Idempotent boot helper for starting the peel-studio-web Docker container.

Checks live tailscale0 global IPv4 readiness, inspects only the exact
`peel-studio-web` container, verifies all published HostConfig port bindings
match the live tailscale0 IPv4, skips cleanly when already running, and runs
`docker start peel-studio-web` only when the container is `exited` or `created`.

Zero credentials, zero hardcoded host IPs, never recreates containers.
"""

from __future__ import annotations

import ipaddress
import json
import subprocess
import sys
from typing import Any, Callable

IP_BIN = "/usr/sbin/ip"
DOCKER_BIN = "/usr/bin/docker"
TAILSCALE_DEV = "tailscale0"
CONTAINER_NAME = "peel-studio-web"
CMD_TIMEOUT_SECONDS = 15

CommandRunner = Callable[[list[str]], subprocess.CompletedProcess[str]]


def _default_runner(argv: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        argv,
        capture_output=True,
        text=True,
        check=False,
        timeout=CMD_TIMEOUT_SECONDS,
    )


def get_tailscale_ipv4(runner: CommandRunner = _default_runner) -> str | None:
    """Return the live global IPv4 address on tailscale0, or None if not ready."""
    try:
        result = runner(
            [IP_BIN, "-4", "-o", "addr", "show", "dev", TAILSCALE_DEV, "scope", "global"]
        )
    except (OSError, subprocess.SubprocessError):
        return None

    if result.returncode != 0 or not result.stdout:
        return None

    for line in result.stdout.splitlines():
        tokens = line.split()
        for idx, token in enumerate(tokens):
            if token == "inet" and idx + 1 < len(tokens):
                cidr = tokens[idx + 1]
                ip_str = cidr.split("/", 1)[0]
                try:
                    addr = ipaddress.IPv4Address(ip_str)
                except ValueError:
                    continue
                return str(addr)
    return None


def inspect_container(runner: CommandRunner = _default_runner) -> dict[str, Any] | None:
    """Inspect only the exact `peel-studio-web` Docker container."""
    try:
        result = runner([DOCKER_BIN, "inspect", CONTAINER_NAME])
    except (OSError, subprocess.SubprocessError):
        return None

    if result.returncode != 0 or not result.stdout:
        return None

    try:
        payload = json.loads(result.stdout)
    except ValueError:
        return None

    if not isinstance(payload, list) or len(payload) != 1:
        return None

    container = payload[0]
    if not isinstance(container, dict):
        return None

    name = container.get("Name")
    if not isinstance(name, str) or name.lstrip("/") != CONTAINER_NAME:
        return None

    return container


def port_bindings_match_ip(container: dict[str, Any], tailscale_ipv4: str) -> bool:
    """Verify at least one published port exists and every HostIp matches tailscale_ipv4."""
    host_config = container.get("HostConfig")
    if not isinstance(host_config, dict):
        return False

    port_bindings = host_config.get("PortBindings")
    if not isinstance(port_bindings, dict) or not port_bindings:
        return False

    found_binding = False
    for bindings in port_bindings.values():
        if not isinstance(bindings, list) or not bindings:
            return False
        for entry in bindings:
            if not isinstance(entry, dict):
                return False
            host_ip = entry.get("HostIp")
            host_port = entry.get("HostPort")
            if not isinstance(host_ip, str) or not isinstance(host_port, str) or not host_port.strip():
                return False
            if host_ip.strip() != tailscale_ipv4:
                return False
            found_binding = True

    return found_binding


def ensure_container_started(runner: CommandRunner = _default_runner) -> int:
    """Run one idempotent readiness check and start `peel-studio-web` only if needed."""
    tailscale_ipv4 = get_tailscale_ipv4(runner)
    if tailscale_ipv4 is None:
        print("tailscale0 global IPv4 not ready; skipping.", file=sys.stderr)
        return 0

    container = inspect_container(runner)
    if container is None:
        print(f"Container {CONTAINER_NAME} not found or inspect failed; refusing to recreate.", file=sys.stderr)
        return 1

    if not port_bindings_match_ip(container, tailscale_ipv4):
        print(
            f"Container {CONTAINER_NAME} published port bindings do not match live tailscale0 IPv4; refusing to start.",
            file=sys.stderr,
        )
        return 1

    state = container.get("State")
    if not isinstance(state, dict):
        print(f"Container {CONTAINER_NAME} state missing.", file=sys.stderr)
        return 1

    status = str(state.get("Status", "")).strip().lower()
    if status == "running":
        return 0

    if status == "restarting":
        return 0

    if status in ("exited", "created"):
        try:
            start_result = runner([DOCKER_BIN, "start", CONTAINER_NAME])
        except (OSError, subprocess.SubprocessError):
            print(f"Failed to invoke docker start for {CONTAINER_NAME}.", file=sys.stderr)
            return 1
        if start_result.returncode != 0:
            print(f"docker start {CONTAINER_NAME} failed with exit code {start_result.returncode}.", file=sys.stderr)
            return 1
        return 0

    print(f"Container {CONTAINER_NAME} in unexpected state '{status}'; skipping.", file=sys.stderr)
    return 1


def main() -> int:
    return ensure_container_started()


if __name__ == "__main__":
    raise SystemExit(main())
