from dataclasses import replace
from datetime import datetime, timedelta, timezone
from email.message import EmailMessage
from pathlib import Path
import re
import subprocess

import pytest

from mu_sieve.cache import Cache, CachedResult, classification_key
from mu_sieve.classifier import Classification, build_input, parse_classification
from mu_sieve.config import RuleConfig, load_config, parse_duration
from mu_sieve.mail import Message, MuError, find_paths, read_message
from mu_sieve.rules import matching_rule


BASE_CONFIG = '''
query = "maildir:/INBOX"
model = "qwen3.5:2b"
base_url = "http://127.0.0.1:11434/v1"
policy = "Trash stale disposable mail."
'''


def write_config(tmp_path: Path, text: str = BASE_CONFIG) -> Path:
    path = tmp_path / "config.toml"
    path.write_text(text, encoding="utf-8")
    return path


def test_load_config_defaults_and_rule(tmp_path: Path):
    config = load_config(write_config(tmp_path, BASE_CONFIG + '''
[[rules]]
name = "expired-2fa"
older_than = "1d"
subject = "(?i)code"
body = "\\\\b\\\\d{6}\\\\b"
'''))
    assert config.max_messages == 100
    assert config.body_limit == 8000
    assert config.rules[0].name == "expired-2fa"
    assert config.rules[0].older_than == parse_duration("1d")


@pytest.mark.parametrize("value", ["", "0d", "1w", "day", "-1h"])
def test_rejects_invalid_duration(value: str):
    with pytest.raises(ValueError):
        parse_duration(value)


@pytest.mark.parametrize(
    "endpoint",
    [
        "https://example.com/v1",
        "http://example.com/v1",
        "http://user:pass@127.0.0.1:11434/v1",
        "http://localhost/v1",
        "http://127.0.0.1:not-a-port/v1",
    ],
)
def test_rejects_unsafe_endpoint(tmp_path: Path, endpoint: str):
    text = BASE_CONFIG.replace("http://127.0.0.1:11434/v1", endpoint)
    with pytest.raises(ValueError):
        load_config(write_config(tmp_path, text))


@pytest.mark.parametrize(
    "extra",
    [
        "max_messages = 0\n",
        "max_messages = true\n",
        '[[rules]]\nname = "empty"\n',
        '[[rules]]\nname = "bad"\nsubject = "["\n',
        "unknown = true\n",
        '[[rules]]\nname = "unknown"\nsubject = "x"\nunknown = true\n',
        '[[rules]]\nname = "same"\nsubject = "x"\n[[rules]]\nname = "same"\nbody = "x"\n',
    ],
)
def test_rejects_invalid_values(tmp_path: Path, extra: str):
    with pytest.raises(ValueError):
        load_config(write_config(tmp_path, BASE_CONFIG + extra))


def test_find_paths_reads_colon_prefixed_mu_json(monkeypatch):
    completed = subprocess.CompletedProcess(
        [], 0, stdout='[{":path":"/mail/one",":subject":"Code"}]', stderr=""
    )
    monkeypatch.setattr(subprocess, "run", lambda *args, **kwargs: completed)
    assert find_paths("maildir:/INBOX", 5) == [Path("/mail/one")]


@pytest.mark.parametrize(
    "completed",
    [
        subprocess.CompletedProcess([], 1, stdout="", stderr="mu failed"),
        subprocess.CompletedProcess([], 0, stdout="not json", stderr=""),
        subprocess.CompletedProcess([], 0, stdout='{"path":"/mail/one"}', stderr=""),
        subprocess.CompletedProcess([], 0, stdout="[{}]", stderr=""),
    ],
)
def test_find_paths_rejects_failed_or_invalid_mu_output(monkeypatch, completed):
    monkeypatch.setattr(subprocess, "run", lambda *args, **kwargs: completed)
    with pytest.raises(MuError):
        find_paths("maildir:/INBOX", 5)


def test_read_message_extracts_text_and_attachment_name(tmp_path: Path):
    raw = EmailMessage()
    raw["Message-ID"] = "<one@example.com>"
    raw["From"] = "sender@example.com"
    raw["To"] = "me@example.com"
    raw["Date"] = "Tue, 12 Aug 2026 12:00:00 -0400"
    raw["Subject"] = "Your login code"
    raw.set_content("Code 123456 and text that will be truncated")
    raw.add_attachment(b"secret", maintype="application", subtype="octet-stream", filename="code.txt")
    path = tmp_path / "message"
    path.write_bytes(raw.as_bytes())

    message = read_message(path, body_limit=20)
    assert message.message_id == "<one@example.com>"
    assert message.body == "Code 123456 and text"
    assert message.attachments == ("code.txt",)


def test_read_message_uses_empty_body_when_no_text_part(tmp_path: Path):
    raw = EmailMessage()
    raw["Date"] = "Tue, 12 Aug 2026 12:00:00 -0400"
    raw.add_attachment(b"secret", maintype="application", subtype="octet-stream", filename="code.txt")
    path = tmp_path / "message"
    path.write_bytes(raw.as_bytes())

    assert read_message(path, body_limit=20).body == ""


def test_read_message_skips_unnamed_text_attachments(tmp_path: Path):
    raw = EmailMessage()
    raw["Date"] = "Tue, 12 Aug 2026 12:00:00 -0400"
    raw.add_attachment("secret attachment")
    path = tmp_path / "message"
    path.write_bytes(raw.as_bytes())

    assert read_message(path, body_limit=20).body == ""


def test_rules_require_every_present_condition():
    message = Message(
        message_id="<one@example.com>", path=Path("/mail/one"),
        sender="sender@example.com", to="me@example.com",
        date=datetime(2026, 8, 10, tzinfo=timezone.utc),
        subject="Your login code", body="Code 123456", attachments=(),
    )
    rule = RuleConfig(
        name="expired-2fa", older_than=timedelta(days=1),
        subject=re.compile("code", re.I), body=re.compile(r"\b\d{6}\b"),
    )
    now = datetime(2026, 8, 12, tzinfo=timezone.utc)
    assert matching_rule(message, (rule,), now) == "expired-2fa"
    assert matching_rule(replace(message, body="no digits"), (rule,), now) is None


def test_future_message_never_matches_an_age_rule():
    message = Message(
        message_id="<one@example.com>", path=Path("/mail/one"),
        sender="sender@example.com", to="me@example.com",
        date=datetime(2026, 8, 13), subject="", body="", attachments=(),
    )
    rule = RuleConfig(name="old", older_than=timedelta(days=1))
    assert matching_rule(message, (rule,), datetime(2026, 8, 12, tzinfo=timezone.utc)) is None


@pytest.fixture
def sample_message() -> Message:
    return Message(
        message_id="<cache@example.com>", path=Path("/mail/cache"),
        sender="sender@example.com", to="me@example.com",
        date=datetime(2026, 8, 10, tzinfo=timezone.utc),
        subject="Your login code", body="Code 123456", attachments=("code.txt",),
    )


def test_cache_round_trip_and_invalidation(tmp_path: Path, sample_message: Message):
    cache = Cache(tmp_path / "cache.sqlite3")
    key = classification_key(sample_message, "qwen3.5:2b", "policy one")
    assert cache.get(key) is None
    cache.put(key, CachedResult("trash", "stale promotion"))
    assert cache.get(key) == CachedResult("trash", "stale promotion")
    assert classification_key(sample_message, "qwen3.5:2b", "policy two") != key
    assert classification_key(
        replace(sample_message, body="different body"), "qwen3.5:2b", "policy one"
    ) != key
    assert classification_key(
        replace(sample_message, attachments=("different.txt",)), "qwen3.5:2b", "policy one"
    ) != key
    assert classification_key(sample_message, "different-model", "policy one") != key
    raw_cache = (tmp_path / "cache.sqlite3").read_bytes()
    assert sample_message.body.encode() not in raw_cache
    assert sample_message.attachments[0].encode() not in raw_cache
    cache.clear()
    assert cache.get(key) is None


def test_parse_classification_accepts_only_expected_json():
    assert parse_classification('{"action":"trash","reason":"expired code"}') == Classification(
        "trash", "expired code"
    )
    for value in (
        '{"action":"delete","reason":"bad"}',
        '{"action":"trash","reason":""}',
        '{"action":"trash","reason":"bad","extra":true}',
        '{"action":"keep","action":"trash","reason":"bad"}',
        "```json\\n{\\\"action\\\":\\\"trash\\\",\\\"reason\\\":\\\"bad\\\"}\\n```",
    ):
        with pytest.raises(ValueError):
            parse_classification(value)


def test_build_input_contains_filename_but_not_attachment_payload(sample_message: Message):
    value = build_input(replace(sample_message, attachments=("invoice.pdf",)))
    assert "invoice.pdf" in value
    assert "attachment secret" not in value
