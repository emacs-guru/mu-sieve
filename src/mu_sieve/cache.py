from dataclasses import dataclass
from datetime import timezone
import hashlib
import json
from pathlib import Path
import sqlite3
from typing import Literal

from .mail import Message


PROMPT_SCHEMA_VERSION = 1


@dataclass(frozen=True)
class CachedResult:
    action: Literal["keep", "trash"]
    reason: str


def classification_key(message: Message, model: str, policy: str) -> str:
    date = message.date
    if date.tzinfo is None:
        date = date.replace(tzinfo=timezone.utc)
    else:
        date = date.astimezone(timezone.utc)
    payload = {
        "prompt_schema_version": PROMPT_SCHEMA_VERSION,
        "message_id": message.message_id,
        "path": str(message.path),
        "sender": message.sender,
        "to": message.to,
        "date": date.isoformat(),
        "subject": message.subject,
        "body": message.body,
        "attachments": list(message.attachments),
        "model": model,
        "policy": policy,
    }
    serialized = json.dumps(
        payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False
    )
    return hashlib.sha256(serialized.encode("utf-8")).hexdigest()


class Cache:
    def __init__(self, path: Path):
        self.path = path
        self.path.parent.mkdir(parents=True, exist_ok=True)
        with sqlite3.connect(self.path) as connection:
            connection.execute(
                """
                CREATE TABLE IF NOT EXISTS classifications (
                    key TEXT PRIMARY KEY,
                    action TEXT NOT NULL CHECK (action IN ('keep', 'trash')),
                    reason TEXT NOT NULL
                )
                """
            )

    def get(self, key: str) -> CachedResult | None:
        with sqlite3.connect(self.path) as connection:
            row = connection.execute(
                "SELECT action, reason FROM classifications WHERE key = ?", (key,)
            ).fetchone()
        return CachedResult(row[0], row[1]) if row else None

    def put(self, key: str, result: CachedResult) -> None:
        with sqlite3.connect(self.path) as connection:
            connection.execute(
                "INSERT OR REPLACE INTO classifications (key, action, reason) VALUES (?, ?, ?)",
                (key, result.action, result.reason),
            )

    def clear(self) -> None:
        with sqlite3.connect(self.path) as connection:
            connection.execute("DELETE FROM classifications")
