from dataclasses import dataclass
from datetime import datetime, timezone
from email import policy
from email.parser import BytesParser
from email.utils import parsedate_to_datetime
import json
from pathlib import Path
import subprocess


class MuError(RuntimeError):
    pass


@dataclass(frozen=True)
class Message:
    message_id: str
    path: Path
    sender: str
    to: str
    date: datetime
    subject: str
    body: str
    attachments: tuple[str, ...]


def find_paths(query: str, max_messages: int) -> list[Path]:
    try:
        completed = subprocess.run(
            ["mu", "find", "--format=json", "--maxnum", str(max_messages), query],
            text=True,
            capture_output=True,
            check=False,
        )
    except FileNotFoundError as exc:
        raise MuError("mu executable not found") from exc
    if completed.returncode:
        raise MuError(f"mu find failed: {completed.stderr.strip() or completed.returncode}")
    try:
        results = json.loads(completed.stdout)
    except json.JSONDecodeError as exc:
        raise MuError("mu find returned invalid JSON") from exc
    if not isinstance(results, list):
        raise MuError("mu find returned a non-list JSON value")
    paths = []
    for result in results:
        path = result.get(":path") if isinstance(result, dict) else None
        if not isinstance(path, str):
            raise MuError("mu find result has an invalid :path")
        paths.append(Path(path))
    return paths


def read_message(path: Path, body_limit: int) -> Message:
    with path.open("rb") as source:
        email = BytesParser(policy=policy.default).parse(source)
    date_header = str(email["Date"] or "")
    try:
        date = parsedate_to_datetime(date_header)
    except (TypeError, ValueError) as exc:
        raise MuError("message has an invalid Date header") from exc
    if date is None:
        raise MuError("message has no Date header")
    if date.tzinfo is None:
        date = date.replace(tzinfo=timezone.utc)
    else:
        date = date.astimezone(timezone.utc)

    attachments = []
    text_parts = []
    for part in email.walk():
        if part.is_multipart():
            continue
        filename = part.get_filename()
        if filename:
            attachments.append(filename)
        elif part.get_content_disposition() != "attachment" and part.get_content_type() == "text/plain":
            text_parts.append(part.get_content())
    return Message(
        message_id=str(email["Message-ID"] or ""),
        path=path,
        sender=str(email["From"] or ""),
        to=str(email["To"] or ""),
        date=date,
        subject=str(email["Subject"] or ""),
        body="\n".join(text_parts)[:body_limit],
        attachments=tuple(attachments),
    )
