import argparse
import asyncio
from collections.abc import Sequence
from datetime import datetime, timezone
import json
from pathlib import Path
import sys

from .cache import Cache, CachedResult, classification_key
from .classifier import MAX_REASON_LENGTH, classify
from .config import load_config
from .mail import Message, find_paths, read_message
from .rules import matching_rule


def _diagnostic(exc: Exception) -> str:
    text = " ".join(str(exc).split()) or type(exc).__name__
    return text[:MAX_REASON_LENGTH]


def _emit(path: Path, message: Message | None, action: str, reason: str, source: str) -> None:
    print(json.dumps({
        "message_id": message.message_id if message else "",
        "path": str(path),
        "subject": message.subject if message else "",
        "action": action,
        "reason": reason,
        "source": source,
    }, ensure_ascii=False))


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Plan local Maildir cleanup")
    parser.add_argument(
        "--config", type=Path,
        default=Path("~/.config/mu-sieve/config.toml").expanduser(),
    )
    parser.add_argument("--clear-cache", action="store_true")
    args = parser.parse_args(argv)

    try:
        config = load_config(args.config.expanduser())
        if args.clear_cache:
            Cache(config.cache).clear()
            return 0
        paths = find_paths(config.query, config.max_messages)
    except Exception as exc:
        print(f"mu-sieve: {_diagnostic(exc)}", file=sys.stderr)
        return 2

    cache = None
    failed = False
    now = datetime.now(timezone.utc)
    for path in paths:
        message = None
        try:
            message = read_message(path, config.body_limit)
            rule = matching_rule(message, config.rules, now)
            if rule:
                _emit(path, message, "trash", rule, "rule")
                continue

            if cache is None:
                cache = Cache(config.cache)
            key = classification_key(message, config.model, config.policy)
            result = cache.get(key)
            source = "cache"
            if result is None:
                classified = asyncio.run(classify(
                    message, config.model, config.base_url, config.policy
                ))
                result = CachedResult(classified.action, classified.reason)
                cache.put(key, result)
                source = "llm"
            _emit(path, message, result.action, result.reason, source)
        except Exception as exc:
            failed = True
            _emit(path, message, "keep", _diagnostic(exc), "error")
    return 1 if failed else 0
