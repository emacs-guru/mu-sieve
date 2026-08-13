import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess

import pytest

from mu_sieve import cli


MIN_MU_VERSION = (1, 12, 13)


def supported_mu() -> str:
    executable = shutil.which("mu")
    if executable is None:
        pytest.skip("mu is not installed")
    completed = subprocess.run(
        [executable, "--version"], text=True, capture_output=True, check=False
    )
    match = re.search(
        r"\b([0-9]+)\.([0-9]+)\.([0-9]+)\b",
        completed.stdout + completed.stderr,
    )
    if completed.returncode or not match or tuple(map(int, match.groups())) < MIN_MU_VERSION:
        pytest.skip("mu 1.12.13 or newer is required")
    return executable


def run_mu(executable: str, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [executable, *args], text=True, capture_output=True, check=True
    )


def labeled_paths(executable: str, label: str) -> set[str]:
    completed = subprocess.run(
        [executable, "find", "--format=json", f"label:{label}"],
        text=True,
        capture_output=True,
        check=False,
    )
    no_matches = (completed.stdout + completed.stderr).strip()
    if completed.returncode == 2 and no_matches == "no matches for search expression":
        return set()
    completed.check_returncode()
    rows = json.loads(completed.stdout)
    return {
        row.get(":path", row.get("path"))
        for row in rows
        if isinstance(row, dict)
    }


def maildir_snapshot(maildir: Path) -> dict[str, str]:
    return {
        str(path.relative_to(maildir)): hashlib.sha256(path.read_bytes()).hexdigest()
        for path in sorted(maildir.rglob("*"))
        if path.is_file()
    }


@pytest.mark.integration
def test_real_mu_publication_and_scoped_cleanup_preserve_maildir(
    tmp_path: Path, monkeypatch, capsys
):
    executable = supported_mu()
    muhome = tmp_path / "muhome"
    maildir = tmp_path / "maildir"
    for name in ("cur", "new", "tmp"):
        (maildir / name).mkdir(parents=True)
    messages = {
        "new/one": (
            b"From: sender@example.com\r\nTo: me@example.com\r\n"
            b"Date: Mon, 10 Aug 2026 12:00:00 -0400\r\n"
            b"Message-ID: <one@integration.invalid>\r\n"
            b"Subject: Integration message one\r\n\r\nFirst body.\r\n"
        ),
        "new/two": (
            b"From: sender@example.com\r\nTo: me@example.com\r\n"
            b"Date: Tue, 11 Aug 2026 12:00:00 -0400\r\n"
            b"Message-ID: <two@integration.invalid>\r\n"
            b"Subject: Integration message two\r\n\r\nSecond body.\r\n"
        ),
    }
    for relative, contents in messages.items():
        (maildir / relative).write_bytes(contents)
    before = maildir_snapshot(maildir)
    expected_paths = {str(maildir / relative) for relative in messages}

    monkeypatch.setenv("MUHOME", str(muhome))
    monkeypatch.setenv(
        "PATH", f"{Path(executable).parent}{os.pathsep}{os.environ.get('PATH', '')}"
    )
    run_mu(executable, "init", "--maildir", str(maildir))
    run_mu(executable, "index")

    plan_dir = tmp_path / "plans"
    config = tmp_path / "config.toml"
    config.write_text(
        f'''query = "maildir:/"
model = "unused"
base_url = "http://127.0.0.1:11434/v1"
policy = "unused because deterministic rules match every message"
cache = "{tmp_path / 'cache.sqlite3'}"

[labels]
enabled = true
prefix = "integration"
plan_dir = "{plan_dir}"

[[rules]]
name = "integration-fixture"
subject = "Integration message"
''',
        encoding="utf-8",
    )

    async def reject_ollama(*_args):
        raise AssertionError("Ollama must not be contacted by this test")

    monkeypatch.setattr(cli, "classify", reject_ollama)
    assert cli.main(["--config", str(config)]) == 0
    rows = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert {row["path"] for row in rows} == expected_paths
    assert {(row["action"], row["source"]) for row in rows} == {("trash", "rule")}
    assert len({row["run_id"] for row in rows}) == 1

    run_id = rows[0]["run_id"]
    pending = plan_dir / "pending" / f"{run_id}.jsonl"
    plan_rows = [
        json.loads(line) for line in pending.read_text(encoding="utf-8").splitlines()
    ]
    assert plan_rows == rows

    run = f"integration-run-{run_id}"
    action_labels = (f"{run}-trash", f"{run}-keep", f"{run}-error")
    assert labeled_paths(executable, run) == expected_paths
    assert labeled_paths(executable, action_labels[0]) == expected_paths
    assert labeled_paths(executable, action_labels[1]) == set()
    assert labeled_paths(executable, action_labels[2]) == set()

    run_mu(
        executable,
        "labels",
        "update",
        f"label:{run}",
        "--labels=" + ",".join(f"-{label}" for label in (run, *action_labels)),
    )
    assert labeled_paths(executable, run) == set()
    assert all(labeled_paths(executable, label) == set() for label in action_labels)

    after = maildir_snapshot(maildir)
    print("maildir-sha256-before=" + json.dumps(before, sort_keys=True))
    print("maildir-sha256-after=" + json.dumps(after, sort_keys=True))
    assert set(after) == set(before) == set(messages)
    assert after == before
