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


def real_mu4e_commands(executable: str) -> tuple[str, Path]:
    emacs = shutil.which("emacs")
    mu4e = Path(executable).resolve().parents[1] / "share/emacs/site-lisp/mu4e"
    if emacs is None or not (mu4e / "mu4e.el").is_file():
        pytest.skip("matching Emacs mu4e installation is required")
    return emacs, mu4e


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


def run_real_mu4e(
    emacs: str,
    mu4e: Path,
    executable: str,
    muhome: Path,
    plan_dir: Path,
    plan: Path,
    destination: str,
    execute: bool,
) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    env.update(
        {
            "MUHOME": str(muhome),
            "MU_SIEVE_MU": executable,
            "MU_SIEVE_MUHOME": str(muhome),
            "MU_SIEVE_PLAN_DIRECTORY": str(plan_dir),
            "MU_SIEVE_PLAN": str(plan),
            "MU_SIEVE_DESTINATION": destination,
            "MU_SIEVE_EXECUTE": "1" if execute else "0",
        }
    )
    root = Path(__file__).resolve().parents[1]
    return subprocess.run(
        [
            emacs,
            "-Q",
            "--batch",
            "-L",
            str(mu4e),
            "-L",
            str(root / "emacs"),
            "-l",
            str(root / "emacs/test-mu-sieve-integration.el"),
            "-f",
            "ert-run-tests-batch-and-exit",
        ],
        env=env,
        text=True,
        capture_output=True,
        check=False,
    )


@pytest.mark.integration
def test_real_mu_publication_and_scoped_cleanup_preserve_maildir(
    tmp_path: Path, monkeypatch, capsys
):
    executable = supported_mu()
    emacs, mu4e = real_mu4e_commands(executable)
    muhome = tmp_path / "muhome"
    maildir = tmp_path / "maildir"
    for name in ("cur", "new", "tmp"):
        (maildir / name).mkdir(parents=True)
        (maildir / "Trash" / name).mkdir(parents=True)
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
    unrelated = "integration-unrelated"
    run_mu(
        executable,
        "labels",
        "update",
        "maildir:/",
        f"--labels=+{unrelated}",
    )
    assert labeled_paths(executable, unrelated) == expected_paths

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

    def publish_and_check() -> tuple[Path, str, tuple[str, str, str]]:
        capsys.readouterr()
        assert cli.main(["--config", str(config)]) == 0
        rows = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
        assert {row["path"] for row in rows} == expected_paths
        assert {(row["action"], row["source"]) for row in rows} == {
            ("trash", "rule")
        }
        assert len({row["run_id"] for row in rows}) == 1
        run_id = rows[0]["run_id"]
        pending = plan_dir / "pending" / f"{run_id}.jsonl"
        plan_rows = [
            json.loads(line)
            for line in pending.read_text(encoding="utf-8").splitlines()
        ]
        assert plan_rows == rows
        run = f"integration-run-{run_id}"
        action_labels = (f"{run}-trash", f"{run}-keep", f"{run}-error")
        assert labeled_paths(executable, run) == expected_paths
        assert labeled_paths(executable, action_labels[0]) == expected_paths
        assert labeled_paths(executable, action_labels[1]) == set()
        assert labeled_paths(executable, action_labels[2]) == set()
        assert labeled_paths(executable, unrelated) == expected_paths
        return pending, run, action_labels

    pending, run, action_labels = publish_and_check()
    dismissed = run_real_mu4e(
        emacs, mu4e, executable, muhome, plan_dir, pending, "dismissed", False
    )
    assert dismissed.returncode == 0, dismissed.stdout + dismissed.stderr
    assert not pending.exists()
    assert (plan_dir / "dismissed" / pending.name).is_file()
    assert labeled_paths(executable, run) == set()
    assert all(labeled_paths(executable, label) == set() for label in action_labels)
    assert labeled_paths(executable, unrelated) == expected_paths

    after_dismiss = maildir_snapshot(maildir)
    assert after_dismiss == before

    pending, run, action_labels = publish_and_check()
    completed = run_real_mu4e(
        emacs, mu4e, executable, muhome, plan_dir, pending, "completed", True
    )
    assert completed.returncode == 0, completed.stdout + completed.stderr
    assert not pending.exists()
    assert (plan_dir / "completed" / pending.name).is_file()
    assert labeled_paths(executable, run) == set()
    assert all(labeled_paths(executable, label) == set() for label in action_labels)
    unrelated_paths = labeled_paths(executable, unrelated)
    assert len(unrelated_paths) == len(expected_paths)
    assert {Path(path).read_bytes() for path in unrelated_paths} == set(messages.values())

    after_execute = maildir_snapshot(maildir)
    print("maildir-sha256-before=" + json.dumps(before, sort_keys=True))
    print("maildir-sha256-after-dismiss=" + json.dumps(after_dismiss, sort_keys=True))
    print("maildir-sha256-after-x=" + json.dumps(after_execute, sort_keys=True))
    assert after_execute != before
    assert not expected_paths & {str(path) for path in maildir.rglob("*")}
    assert sorted(after_execute.values()) == sorted(before.values())
