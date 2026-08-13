from dataclasses import dataclass
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import tempfile

from .config import LabelConfig
from .mail import Message


SCHEMA_VERSION = 1
_MIN_MU_VERSION = (1, 12, 13)
_PREFIX = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
_RUN_ID = re.compile(r"[0-9]{8}T[0-9]{6}Z-[0-9a-f]+")


@dataclass(frozen=True)
class Result:
    action: str
    reason: str
    source: str


def _mu(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(["mu", *args], text=True, capture_output=True, check=False)


def make_run_id(now: datetime | None = None, entropy: str | None = None) -> str:
    timestamp = now or datetime.now(timezone.utc)
    timestamp = timestamp.replace(tzinfo=timezone.utc) if timestamp.tzinfo is None else timestamp.astimezone(timezone.utc)
    return f"{timestamp:%Y%m%dT%H%M%SZ}-{entropy if entropy is not None else secrets.token_hex(4)}"


def make_row(run_id: str, message: Message, result: Result) -> dict[str, object]:
    return {
        "schema_version": SCHEMA_VERSION,
        "run_id": run_id,
        "message_id": message.message_id,
        "path": str(message.path),
        "subject": message.subject,
        "action": result.action,
        "reason": result.reason,
        "source": result.source,
    }


def _output(completed: subprocess.CompletedProcess[str]) -> str:
    return "\n".join(part for part in (completed.stdout, completed.stderr) if part)


def _require_success(completed: subprocess.CompletedProcess[str], operation: str) -> None:
    output = _output(completed)
    if completed.returncode or "import failed:" in output.lower():
        detail = output.strip() or str(completed.returncode)
        raise RuntimeError(f"{operation} failed: {detail}")


def _run_mu(operation: str, *args: str) -> subprocess.CompletedProcess[str]:
    try:
        completed = _mu(*args)
    except OSError as exc:
        raise RuntimeError(f"{operation} failed: {exc}") from exc
    _require_success(completed, operation)
    return completed


def _directories(plan_dir: Path) -> Path:
    try:
        for directory in (plan_dir / "pending", plan_dir / "completed", plan_dir / "dismissed"):
            directory.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        raise RuntimeError(f"plan directory is not writable: {exc}") from exc
    return plan_dir / "pending"


def _labels(prefix: str, run_id: str) -> tuple[str, str, str, str]:
    if not isinstance(prefix, str) or not _PREFIX.fullmatch(prefix):
        raise ValueError("publication has an invalid label prefix")
    run = f"{prefix}-run-{run_id}"
    return run, f"{run}-trash", f"{run}-keep", f"{run}-error"


def _write_temp(pending: Path, contents: str) -> Path:
    path: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", delete=False, dir=pending
        ) as file:
            path = Path(file.name)
            file.write(contents)
            file.flush()
            os.fsync(file.fileno())
            return path
    except BaseException as exc:
        if path is not None:
            try:
                path.unlink(missing_ok=True)
            except OSError:
                pass
        if isinstance(exc, OSError):
            raise RuntimeError(f"plan directory is not writable: {exc}") from exc
        raise


def validate_publication(config: LabelConfig) -> None:
    pending = _directories(config.plan_dir)
    _labels(config.prefix, "20260812T030000Z-7f31")
    probe = _write_temp(
        pending,
        "path:/__mu_sieve_nonexistent_probe__\n"
        "message-id:<mu-sieve-probe@invalid>\n"
        f"labels:{config.prefix}-probe\n\n",
    )
    try:
        version = _run_mu("mu --version", "--version")
        match = re.search(r"\b(\d+)\.(\d+)\.(\d+)\b", _output(version))
        if not match or tuple(map(int, match.groups())) < _MIN_MU_VERSION:
            raise RuntimeError("mu 1.12.13 or newer is required for label publication")
        _run_mu("mu labels import --help", "labels", "import", "--help")
        _run_mu(
            "mu label prefix probe",
            "labels", "update", "--dry-run", "path:/__mu_sieve_nonexistent_probe__",
            f"--labels=+{config.prefix}-probe",
        )
    finally:
        probe.unlink(missing_ok=True)


def _rows(rows: list[dict[str, object]]) -> tuple[str, set[str]]:
    if not rows:
        raise ValueError("publication requires at least one row")
    paths: set[str] = set()
    run_id = ""
    for row in rows:
        if row.get("schema_version") != SCHEMA_VERSION:
            raise ValueError("publication row has an unsupported schema")
        value = row.get("run_id")
        path = row.get("path")
        action = row.get("action")
        source = row.get("source")
        message_id = row.get("message_id")
        if not isinstance(value, str) or not _RUN_ID.fullmatch(value):
            raise ValueError("publication row has an invalid run ID")
        if run_id and value != run_id:
            raise ValueError("publication rows must share a run ID")
        run_id = value
        if not isinstance(path, str) or "\r" in path or "\n" in path:
            raise ValueError("publication row has an invalid path line")
        if not Path(path).is_absolute():
            raise ValueError("publication row has a non-absolute path")
        if path in paths:
            raise ValueError("publication rows have duplicate paths")
        paths.add(path)
        if action not in {"keep", "trash"} or source not in {"rule", "llm", "cache", "error"}:
            raise ValueError("publication row has an invalid action or source")
        if not isinstance(message_id, str) or "\r" in message_id or "\n" in message_id:
            raise ValueError("publication row has an invalid message ID line")
    return run_id, paths


def _find_paths(completed: subprocess.CompletedProcess[str]) -> set[str]:
    _require_success(completed, "mu find")
    decoder = json.JSONDecoder()
    index = 0
    found: set[str] = set()
    text = completed.stdout
    try:
        while index < len(text):
            while index < len(text) and text[index].isspace():
                index += 1
            if index == len(text):
                break
            value, index = decoder.raw_decode(text, index)
            values = value if isinstance(value, list) else [value]
            for item in values:
                path = item.get(":path", item.get("path")) if isinstance(item, dict) else None
                if not isinstance(path, str):
                    raise ValueError("invalid path")
                found.add(path)
    except (json.JSONDecodeError, ValueError) as exc:
        raise RuntimeError("verification failed: mu find returned invalid JSON paths") from exc
    return found


def _rollback(run: str, labels: tuple[str, str, str, str]) -> None:
    _run_mu(
        "rollback",
        "labels",
        "update",
        f"label:{run}",
        "--labels=" + ",".join(f"-{label}" for label in labels),
    )


def publish(rows: list[dict[str, object]], config: LabelConfig) -> Path:
    run_id, paths = _rows(rows)
    pending = _directories(config.plan_dir)
    labels = _labels(config.prefix, run_id)
    run, trash, keep, error = labels
    import_text = "\n".join(
        f"path:{row['path']}\nmessage-id:{row['message_id']}\n"
        f"labels:{run},{error if row['source'] == 'error' else trash if row['action'] == 'trash' else keep}\n"
        for row in rows
    )
    jsonl = "".join(json.dumps(row, ensure_ascii=False, separators=(",", ":")) + "\n" for row in rows)
    temp_jsonl: Path | None = None
    temp_import: Path | None = None
    import_started = False
    try:
        temp_jsonl = _write_temp(pending, jsonl)
        temp_import = _write_temp(pending, import_text)
        _run_mu("dry-run import", "labels", "import", "--dry-run", str(temp_import))
        import_started = True
        _run_mu("import", "labels", "import", str(temp_import))
        found = _find_paths(_run_mu("mu find", "find", "--format=json", f"label:{run}"))
        if found != paths:
            raise RuntimeError("verification failed: run label paths do not match the plan")
        final_path = pending / f"{run_id}.jsonl"
        os.replace(temp_jsonl, final_path)
        return final_path
    except BaseException as exc:
        if import_started:
            try:
                _rollback(run, labels)
            except Exception as rollback_exc:
                raise RuntimeError(f"{exc}; rollback failed: {rollback_exc}") from exc
        raise
    finally:
        if temp_jsonl is not None:
            temp_jsonl.unlink(missing_ok=True)
        if temp_import is not None:
            temp_import.unlink(missing_ok=True)
