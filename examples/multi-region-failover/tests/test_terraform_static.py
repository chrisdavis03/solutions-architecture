"""Static Terraform/OpenTofu checks for the single-root refactor.

These tests never require AWS credentials and never run plan/apply. They skip
cleanly when tofu/terraform is not installed, and they skip init+validate when
providers cannot be downloaded (no network / no plugin cache) rather than
failing on an environmental issue.
"""

from __future__ import annotations

import os
import shutil
import subprocess
from pathlib import Path

import pytest

EXAMPLE_ROOT = Path(__file__).resolve().parents[1]
TF_ROOT = EXAMPLE_ROOT / "terraform"

# Directories that must init+validate cleanly on their own.
VALIDATE_DIRS = [
    TF_ROOT / "env" / "dev",
    TF_ROOT / "modules" / "global-data",
    TF_ROOT / "modules" / "traffic",
    TF_ROOT / "modules" / "app-stack",
]

TIMEOUT = 180

NETWORK_MARKERS = (
    "failed to query available provider packages",
    "could not connect",
    "failed to install provider",
    "no available releases match",
    "connection refused",
    "connection timed out",
    "dial tcp",
    "i/o timeout",
    "temporary failure in name resolution",
    "no such host",
    "registry.terraform.io",
    "registry.opentofu.org",
    "network is unreachable",
    "tls handshake timeout",
    "context deadline exceeded",
)


def _tf_bin() -> str:
    binary = shutil.which("tofu") or shutil.which("terraform")
    if not binary:
        pytest.skip("tofu/terraform not installed; skipping static Terraform checks")
    return binary


def _run(cmd: list[str], *, cwd: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        cwd=str(cwd),
        capture_output=True,
        text=True,
        timeout=TIMEOUT,
        env={**os.environ, "TF_IN_AUTOMATION": "1"},
    )


def _format_cmd(cmd: list[str]) -> str:
    return " ".join(cmd)


def _assert_ok(result: subprocess.CompletedProcess[str], cmd: list[str], *, context: str = "") -> None:
    assert result.returncode == 0, (
        f"{context}command failed (exit {result.returncode}): {_format_cmd(cmd)}\n"
        f"--- stdout ---\n{result.stdout}\n--- stderr ---\n{result.stderr}"
    )


def _is_network_init_failure(result: subprocess.CompletedProcess[str]) -> bool:
    combined = f"{result.stdout}\n{result.stderr}".lower()
    return any(marker in combined for marker in NETWORK_MARKERS)


def _init_or_skip(tf: str, directory: Path) -> None:
    cmd = [tf, f"-chdir={directory}", "init", "-backend=false", "-input=false", "-no-color"]
    try:
        result = _run(cmd, cwd=EXAMPLE_ROOT)
    except subprocess.TimeoutExpired as exc:
        pytest.fail(
            f"init timed out after {TIMEOUT}s: {_format_cmd(cmd)}\n"
            f"--- stdout ---\n{exc.stdout}\n--- stderr ---\n{exc.stderr}"
        )
    if result.returncode == 0:
        return
    if _is_network_init_failure(result):
        pytest.skip(
            f"terraform init could not download providers (no network/plugin cache); "
            f"skipping validate for {directory.relative_to(EXAMPLE_ROOT)}.\n"
            f"--- stdout ---\n{result.stdout}\n--- stderr ---\n{result.stderr}"
        )
    _assert_ok(result, cmd, context=f"init failed for {directory.relative_to(EXAMPLE_ROOT)}: ")


def _validate(tf: str, directory: Path) -> None:
    cmd = [tf, f"-chdir={directory}", "validate", "-no-color"]
    try:
        result = _run(cmd, cwd=EXAMPLE_ROOT)
    except subprocess.TimeoutExpired as exc:
        pytest.fail(
            f"validate timed out after {TIMEOUT}s: {_format_cmd(cmd)}\n"
            f"--- stdout ---\n{exc.stdout}\n--- stderr ---\n{exc.stderr}"
        )
    _assert_ok(result, cmd, context=f"validate failed for {directory.relative_to(EXAMPLE_ROOT)}: ")


def test_terraform_fmt_check_recursive() -> None:
    tf = _tf_bin()
    cmd = [tf, "fmt", "-check", "-recursive", "terraform/"]
    try:
        result = _run(cmd, cwd=EXAMPLE_ROOT)
    except subprocess.TimeoutExpired as exc:
        pytest.fail(
            f"fmt timed out after {TIMEOUT}s: {_format_cmd(cmd)}\n"
            f"--- stdout ---\n{exc.stdout}\n--- stderr ---\n{exc.stderr}"
        )
    _assert_ok(result, cmd, context="terraform fmt check failed (run 'tofu fmt -recursive terraform/'): ")


@pytest.mark.parametrize("directory", VALIDATE_DIRS, ids=lambda p: str(p.relative_to(TF_ROOT)))
def test_terraform_validate(directory: Path) -> None:
    tf = _tf_bin()
    assert directory.is_dir(), f"expected terraform directory missing: {directory}"
    _init_or_skip(tf, directory)
    _validate(tf, directory)
