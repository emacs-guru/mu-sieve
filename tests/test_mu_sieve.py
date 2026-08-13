import asyncio
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from email.message import EmailMessage
import json
from pathlib import Path
import re
import subprocess
from types import SimpleNamespace
from unittest.mock import Mock

import pytest

from mu_sieve import classifier, cli, publication
from mu_sieve.cache import Cache, CachedResult, classification_key
from mu_sieve.classifier import Classification, build_input, parse_classification
from mu_sieve.config import Config, LabelConfig, RuleConfig, load_config, parse_duration
from mu_sieve.mail import Message, MuError, find_paths, read_message
from mu_sieve.publication import Result, make_row, make_run_id, publish, validate_publication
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


def test_label_config_defaults(tmp_path: Path):
    config = load_config(write_config(tmp_path, BASE_CONFIG))
    assert config.labels.enabled is False
    assert config.labels.prefix == "mu-sieve"
    assert config.labels.plan_dir.name == "plans"


def test_label_config_default_uses_xdg_state_home(tmp_path: Path, monkeypatch):
    state_home = tmp_path / "state"
    monkeypatch.setenv("XDG_STATE_HOME", str(state_home))
    config = load_config(write_config(tmp_path, BASE_CONFIG))
    assert config.labels.plan_dir == state_home / "mu-sieve/plans"
    assert LabelConfig().plan_dir == state_home / "mu-sieve/plans"


@pytest.mark.parametrize("xdg_state_home", [None, ""])
def test_label_config_default_falls_back_to_local_state(
    tmp_path: Path, monkeypatch, xdg_state_home: str | None
):
    if xdg_state_home is None:
        monkeypatch.delenv("XDG_STATE_HOME", raising=False)
    else:
        monkeypatch.setenv("XDG_STATE_HOME", xdg_state_home)
    monkeypatch.setenv("HOME", str(tmp_path))
    config = load_config(write_config(tmp_path, BASE_CONFIG))
    assert config.labels.plan_dir == tmp_path / ".local/state/mu-sieve/plans"


def test_label_config_expands_path(tmp_path: Path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path))
    config = load_config(write_config(tmp_path, BASE_CONFIG + '''
[labels]
enabled = true
prefix = "review"
plan_dir = "~/.state/review"
'''))
    assert config.labels == LabelConfig(True, "review", tmp_path / ".state/review")


def test_label_config_rejects_unknown_keys(tmp_path: Path):
    with pytest.raises(ValueError, match="unknown label keys"):
        load_config(write_config(tmp_path, BASE_CONFIG + '''
[labels]
unknown = true
'''))


@pytest.mark.parametrize("prefix", ["", "has space", "x/y", "x,y"])
def test_rejects_invalid_label_prefix(tmp_path: Path, prefix: str):
    with pytest.raises(ValueError, match="prefix"):
        load_config(write_config(tmp_path, BASE_CONFIG + f'\n[labels]\nprefix = "{prefix}"\n'))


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


def test_read_message_extracts_text_and_attachment_name_without_decoding_attachment(
    monkeypatch, tmp_path: Path
):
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

    get_content = EmailMessage.get_content

    def reject_attachment_decode(part, *args, **kwargs):
        if part.get_filename() == "code.txt":
            raise AssertionError("attachment payload decoded")
        return get_content(part, *args, **kwargs)

    monkeypatch.setattr(EmailMessage, "get_content", reject_attachment_decode)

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


@pytest.fixture
def config(tmp_path: Path) -> Config:
    return Config(
        query="maildir:/INBOX", model="qwen3.5:2b",
        base_url="http://127.0.0.1:11434/v1", policy="Trash stale mail.",
        max_messages=10, body_limit=1000, cache=tmp_path / "cache.sqlite3", rules=(),
    )


def test_main_uses_default_config_path(monkeypatch, tmp_path, config):
    loaded = []

    def load(path):
        loaded.append(path)
        return config

    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setattr(cli, "load_config", load)
    monkeypatch.setattr(cli, "find_paths", lambda query, limit: [])

    assert cli.main([]) == 0
    assert loaded == [tmp_path / ".config/mu-sieve/config.toml"]


def test_disabled_labels_do_not_validate_or_publish(monkeypatch, capsys, config, sample_message):
    validate = Mock()
    publish_rows = Mock()
    monkeypatch.setattr(cli, "load_config", lambda path: config)
    monkeypatch.setattr(cli, "find_paths", lambda query, limit: [sample_message.path])
    monkeypatch.setattr(cli, "read_message", lambda path, limit: sample_message)
    monkeypatch.setattr(cli, "matching_rule", lambda message, rules, now: "expired-2fa")
    monkeypatch.setattr(cli, "validate_publication", validate, raising=False)
    monkeypatch.setattr(cli, "publish", publish_rows, raising=False)

    assert cli.main(["--config", "config.toml"]) == 0
    assert json.loads(capsys.readouterr().out) == {
        "message_id": "<cache@example.com>", "path": "/mail/cache",
        "subject": "Your login code", "action": "trash",
        "reason": "expired-2fa", "source": "rule",
    }
    validate.assert_not_called()
    publish_rows.assert_not_called()


def test_enabled_labels_validate_before_query(monkeypatch, capsys, config):
    enabled = replace(config, labels=LabelConfig(True, "review", config.cache.parent / "plans"))
    monkeypatch.setattr(cli, "load_config", lambda path: enabled)
    monkeypatch.setattr(cli, "validate_publication", Mock(side_effect=RuntimeError("no mu")), raising=False)
    monkeypatch.setattr(cli, "find_paths", Mock(side_effect=AssertionError("query ran")))

    assert cli.main(["--config", "config.toml"]) == 2
    captured = capsys.readouterr()
    assert captured.out == ""
    assert "no mu" in captured.err


def test_enabled_empty_query_is_a_successful_no_op(monkeypatch, capsys, config):
    enabled = replace(config, labels=LabelConfig(True, "review", config.cache.parent / "plans"))
    validate = Mock()
    publish_rows = Mock()
    run_id = Mock()
    monkeypatch.setattr(cli, "load_config", lambda path: enabled)
    monkeypatch.setattr(cli, "validate_publication", validate)
    monkeypatch.setattr(cli, "find_paths", lambda query, limit: [])
    monkeypatch.setattr(cli, "make_run_id", run_id)
    monkeypatch.setattr(cli, "publish", publish_rows)

    assert cli.main(["--config", "config.toml"]) == 0
    assert capsys.readouterr().out == ""
    validate.assert_called_once_with(enabled.labels)
    run_id.assert_not_called()
    publish_rows.assert_not_called()


def test_enabled_run_emits_and_publishes_same_rows(monkeypatch, capsys, config, sample_message):
    enabled = replace(config, labels=LabelConfig(True, "review", config.cache.parent / "plans"))
    messages = [sample_message, replace(sample_message, path=Path("/mail/two"))]
    published = []
    monkeypatch.setattr(cli, "load_config", lambda path: enabled)
    monkeypatch.setattr(cli, "validate_publication", Mock(), raising=False)
    monkeypatch.setattr(cli, "find_paths", lambda query, limit: [message.path for message in messages])
    monkeypatch.setattr(cli, "read_message", lambda path, limit: next(message for message in messages if message.path == path))
    monkeypatch.setattr(cli, "matching_rule", lambda message, rules, now: "expired-2fa")
    run_id = Mock(return_value=PUBLISH_RUN_ID)
    monkeypatch.setattr(cli, "make_run_id", run_id, raising=False)
    monkeypatch.setattr(cli, "publish", lambda rows, labels: published.extend(rows), raising=False)

    assert cli.main(["--config", "config.toml"]) == 0
    rows = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert rows == published
    assert [row["path"] for row in rows] == ["/mail/cache", "/mail/two"]
    assert {row["schema_version"] for row in rows} == {1}
    assert {row["run_id"] for row in rows} == {PUBLISH_RUN_ID}
    run_id.assert_called_once_with()


def test_error_row_is_published_but_exit_is_one(monkeypatch, capsys, config, sample_message):
    enabled = replace(config, labels=LabelConfig(True, "review", config.cache.parent / "plans"))
    cache = Mock()
    cache.get.return_value = None
    published = []

    async def fail(*args):
        raise RuntimeError("offline")

    monkeypatch.setattr(cli, "load_config", lambda path: enabled)
    monkeypatch.setattr(cli, "validate_publication", Mock(), raising=False)
    monkeypatch.setattr(cli, "find_paths", lambda query, limit: [sample_message.path])
    monkeypatch.setattr(cli, "read_message", lambda path, limit: sample_message)
    monkeypatch.setattr(cli, "matching_rule", lambda message, rules, now: None)
    monkeypatch.setattr(cli, "Cache", lambda path: cache)
    monkeypatch.setattr(cli, "classify", fail)
    monkeypatch.setattr(cli, "make_run_id", lambda: PUBLISH_RUN_ID, raising=False)
    monkeypatch.setattr(cli, "publish", lambda rows, labels: published.extend(rows), raising=False)

    assert cli.main(["--config", "config.toml"]) == 1
    rows = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert rows == published
    assert rows[0]["source"] == "error"
    assert rows[0]["action"] == "keep"


def test_publication_failure_is_stderr_and_exit_one(monkeypatch, capsys, config, sample_message):
    enabled = replace(config, labels=LabelConfig(True, "review", config.cache.parent / "plans"))
    monkeypatch.setattr(cli, "load_config", lambda path: enabled)
    monkeypatch.setattr(cli, "validate_publication", Mock(), raising=False)
    monkeypatch.setattr(cli, "find_paths", lambda query, limit: [sample_message.path])
    monkeypatch.setattr(cli, "read_message", lambda path, limit: sample_message)
    monkeypatch.setattr(cli, "matching_rule", lambda message, rules, now: "expired-2fa")
    monkeypatch.setattr(cli, "make_run_id", lambda: PUBLISH_RUN_ID, raising=False)
    monkeypatch.setattr(cli, "publish", Mock(side_effect=RuntimeError("publish failed")), raising=False)

    assert cli.main(["--config", "config.toml"]) == 1
    captured = capsys.readouterr()
    assert [json.loads(line) for line in captured.out.splitlines()] == [{
        "schema_version": 1,
        "run_id": PUBLISH_RUN_ID,
        "message_id": "<cache@example.com>",
        "path": "/mail/cache",
        "subject": "Your login code",
        "action": "trash",
        "reason": "expired-2fa",
        "source": "rule",
    }]
    assert "publish failed" in captured.err


def test_rule_hit_emits_json_without_classifier(monkeypatch, capsys, config, sample_message):
    monkeypatch.setattr(cli, "load_config", lambda path: config)
    monkeypatch.setattr(cli, "find_paths", lambda query, limit: [sample_message.path])
    monkeypatch.setattr(cli, "read_message", lambda path, limit: sample_message)
    monkeypatch.setattr(cli, "matching_rule", lambda message, rules, now: "expired-2fa")
    monkeypatch.setattr(cli, "Cache", Mock(side_effect=AssertionError("cache constructed")))
    monkeypatch.setattr(cli, "classify", Mock(side_effect=AssertionError("classifier called")))

    assert cli.main(["--config", "config.toml"]) == 0
    assert capsys.readouterr().out == (
        '{"message_id": "<cache@example.com>", "path": "/mail/cache", '
        '"subject": "Your login code", "action": "trash", '
        '"reason": "expired-2fa", "source": "rule"}\n'
    )


def test_classifier_failure_keeps_message_and_exits_one(monkeypatch, capsys, config, sample_message):
    cache = Mock()
    cache.get.return_value = None

    async def fail(*args):
        raise RuntimeError("offline")

    monkeypatch.setattr(cli, "load_config", lambda path: config)
    monkeypatch.setattr(cli, "find_paths", lambda query, limit: [sample_message.path])
    monkeypatch.setattr(cli, "read_message", lambda path, limit: sample_message)
    monkeypatch.setattr(cli, "matching_rule", lambda message, rules, now: None)
    monkeypatch.setattr(cli, "Cache", lambda path: cache)
    monkeypatch.setattr(cli, "classify", fail)

    assert cli.main(["--config", "config.toml"]) == 1
    row = json.loads(capsys.readouterr().out)
    assert row["action"] == "keep"
    assert row["source"] == "error"
    assert "offline" in row["reason"]
    cache.put.assert_not_called()


def test_startup_failure_exits_two_without_stdout(monkeypatch, capsys):
    monkeypatch.setattr(cli, "load_config", Mock(side_effect=ValueError("bad config")))
    assert cli.main(["--config", "bad.toml"]) == 2
    captured = capsys.readouterr()
    assert captured.out == ""
    assert "bad config" in captured.err


def test_startup_diagnostic_is_one_line_and_truncated(monkeypatch, capsys):
    monkeypatch.setattr(
        cli, "load_config", Mock(side_effect=ValueError("bad\nconfig " + "x" * 600))
    )

    assert cli.main(["--config", "bad.toml"]) == 2
    captured = capsys.readouterr()
    assert captured.out == ""
    assert captured.err == "mu-sieve: bad config " + "x" * 489 + "\n"


def test_find_failure_exits_two_without_stdout(monkeypatch, capsys, config):
    monkeypatch.setattr(cli, "load_config", lambda path: config)
    monkeypatch.setattr(cli, "find_paths", Mock(side_effect=MuError("mu failed")))
    assert cli.main(["--config", "config.toml"]) == 2
    captured = capsys.readouterr()
    assert captured.out == ""
    assert "mu failed" in captured.err


def test_cache_hit_emits_cached_result(monkeypatch, capsys, config, sample_message):
    cache = Mock()
    cache.get.return_value = CachedResult("keep", "known sender")
    monkeypatch.setattr(cli, "load_config", lambda path: config)
    monkeypatch.setattr(cli, "find_paths", lambda query, limit: [sample_message.path])
    monkeypatch.setattr(cli, "read_message", lambda path, limit: sample_message)
    monkeypatch.setattr(cli, "matching_rule", lambda message, rules, now: None)
    monkeypatch.setattr(cli, "Cache", lambda path: cache)
    monkeypatch.setattr(cli, "classify", Mock(side_effect=AssertionError("classifier called")))

    assert cli.main(["--config", "config.toml"]) == 0
    row = json.loads(capsys.readouterr().out)
    assert (row["action"], row["reason"], row["source"]) == (
        "keep", "known sender", "cache"
    )


def test_llm_miss_is_stored_and_emitted(monkeypatch, capsys, config, sample_message):
    stored = []
    cache = Mock()
    cache.get.return_value = None
    cache.put.side_effect = lambda key, result: stored.append((key, result))

    async def classify_message(*args):
        return Classification("trash", "bulk mail")

    monkeypatch.setattr(cli, "load_config", lambda path: config)
    monkeypatch.setattr(cli, "find_paths", lambda query, limit: [sample_message.path])
    monkeypatch.setattr(cli, "read_message", lambda path, limit: sample_message)
    monkeypatch.setattr(cli, "matching_rule", lambda message, rules, now: None)
    monkeypatch.setattr(cli, "Cache", lambda path: cache)
    monkeypatch.setattr(cli, "classify", classify_message)

    assert cli.main(["--config", "config.toml"]) == 0
    row = json.loads(capsys.readouterr().out)
    assert (row["action"], row["reason"], row["source"]) == (
        "trash", "bulk mail", "llm"
    )
    assert stored == [(
        classification_key(sample_message, config.model, config.policy),
        CachedResult("trash", "bulk mail"),
    )]


def test_clear_cache_exits_zero_without_scanning_mail(monkeypatch, capsys, config):
    cache = Mock()
    monkeypatch.setattr(cli, "load_config", lambda path: config)
    monkeypatch.setattr(cli, "Cache", lambda path: cache)
    monkeypatch.setattr(cli, "find_paths", Mock(side_effect=AssertionError("mu called")))

    assert cli.main(["--config", "config.toml", "--clear-cache"]) == 0
    assert capsys.readouterr().out == ""
    cache.clear.assert_called_once_with()


def test_cache_failure_emits_error(monkeypatch, capsys, config, sample_message):
    cache = Mock()
    cache.get.side_effect = OSError("cache unavailable")
    monkeypatch.setattr(cli, "load_config", lambda path: config)
    monkeypatch.setattr(cli, "find_paths", lambda query, limit: [sample_message.path])
    monkeypatch.setattr(cli, "read_message", lambda path, limit: sample_message)
    monkeypatch.setattr(cli, "matching_rule", lambda message, rules, now: None)
    monkeypatch.setattr(cli, "Cache", lambda path: cache)

    assert cli.main(["--config", "config.toml"]) == 1
    row = json.loads(capsys.readouterr().out)
    assert (row["action"], row["source"]) == ("keep", "error")
    assert "cache unavailable" in row["reason"]


def test_message_error_emits_valid_json_and_continues(monkeypatch, capsys, config, sample_message):
    paths = [Path("/mail/broken"), Path("/mail/good")]

    def read(path, limit):
        if path == paths[0]:
            raise OSError("unreadable")
        return replace(sample_message, path=path)

    monkeypatch.setattr(cli, "load_config", lambda path: config)
    monkeypatch.setattr(cli, "find_paths", lambda query, limit: paths)
    monkeypatch.setattr(cli, "read_message", read)
    monkeypatch.setattr(cli, "matching_rule", lambda message, rules, now: "old")

    assert cli.main(["--config", "config.toml"]) == 1
    rows = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert rows[0] == {
        "message_id": "", "path": "/mail/broken", "subject": "",
        "action": "keep", "reason": "unreadable", "source": "error",
    }
    assert rows[1]["message_id"] == sample_message.message_id
    assert rows[1]["source"] == "rule"


def test_message_diagnostic_is_one_line_and_truncated(
    monkeypatch, capsys, config, sample_message
):
    monkeypatch.setattr(cli, "load_config", lambda path: config)
    monkeypatch.setattr(cli, "find_paths", lambda query, limit: [sample_message.path])
    monkeypatch.setattr(
        cli, "read_message",
        Mock(side_effect=OSError("unreadable\nmessage " + "x" * 600)),
    )

    assert cli.main(["--config", "config.toml"]) == 1
    output = capsys.readouterr().out
    assert len(output.splitlines()) == 1
    assert json.loads(output)["reason"] == "unreadable message " + "x" * 481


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
    assert parse_classification(
        '```json\n{"action":"trash","reason":"expired code"}\n```'
    ) == Classification("trash", "expired code")
    assert parse_classification(
        '```\n{"action":"keep","reason":"important"}\n```'
    ) == Classification("keep", "important")
    for value in (
        '{"action":"delete","reason":"bad"}',
        '{"action":"trash","reason":""}',
        '{"action":"trash","reason":"bad","extra":true}',
        '{"action":"keep","action":"trash","reason":"bad"}',
        'before\n```json\n{"action":"trash","reason":"bad"}\n```',
        '```python\n{"action":"trash","reason":"bad"}\n```',
        '```json\n{"action":"trash","reason":"bad"}\n```\nafter',
    ):
        with pytest.raises(ValueError):
            parse_classification(value)


def test_parse_classification_strips_reason():
    assert parse_classification(
        '{"action":"keep","reason":"  short diagnostic  "}'
    ) == Classification("keep", "short diagnostic")


@pytest.mark.parametrize("reason", [" \t ", "first\nsecond", "first\rsecond"])
def test_parse_classification_rejects_blank_or_multiline_reason(reason: str):
    with pytest.raises(ValueError):
        parse_classification(json.dumps({"action": "keep", "reason": reason}))


def test_parse_classification_enforces_reason_length_boundary():
    assert parse_classification(
        json.dumps({"action": "keep", "reason": "x" * 500})
    ) == Classification("keep", "x" * 500)
    with pytest.raises(ValueError):
        parse_classification(json.dumps({"action": "keep", "reason": "x" * 501}))


def test_classifier_disables_proxy_environment_and_redirects(monkeypatch, sample_message):
    for name in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"):
        monkeypatch.setenv(name, "http://127.0.0.1:9")
    monkeypatch.delenv("NO_PROXY", raising=False)
    captured = {}
    async_openai = classifier.AsyncOpenAI

    def capture_client(**kwargs):
        captured.update(kwargs)
        return async_openai(**kwargs)

    async def classify_without_network(agent, value):
        return SimpleNamespace(final_output='{"action":"keep","reason":"safe"}')

    monkeypatch.setattr(classifier, "AsyncOpenAI", capture_client)
    monkeypatch.setattr(classifier.Runner, "run", classify_without_network)

    assert asyncio.run(classifier.classify(
        sample_message, "qwen3.5:2b", "http://127.0.0.1:11434/v1", "Keep mail."
    )) == Classification("keep", "safe")
    http_client = captured["http_client"]
    assert http_client.trust_env is False
    assert http_client.follow_redirects is False
    assert http_client.is_closed


def test_classifier_disables_reasoning(monkeypatch, sample_message):
    captured = {}

    async def capture_run(agent, value):
        captured["effort"] = agent.model_settings.reasoning.effort
        return SimpleNamespace(final_output='{"action":"keep","reason":"safe"}')

    monkeypatch.setattr(classifier.Runner, "run", capture_run)

    assert asyncio.run(classifier.classify(
        sample_message, "qwen3.5:2b", "http://127.0.0.1:11434/v1", "Keep mail."
    )) == Classification("keep", "safe")
    assert captured["effort"] == "none"


def test_classifier_repairs_invalid_json_once(monkeypatch, sample_message):
    outputs = iter((
        "The message is promotional, so trash it.",
        '{"action":"trash","reason":"promotional campaign"}',
    ))
    inputs = []

    async def capture_run(agent, value):
        inputs.append(value)
        return SimpleNamespace(final_output=next(outputs))

    monkeypatch.setattr(classifier.Runner, "run", capture_run)

    assert asyncio.run(classifier.classify(
        sample_message, "qwen3.5:2b", "http://127.0.0.1:11434/v1", "Keep mail."
    )) == Classification("trash", "promotional campaign")
    assert len(inputs) == 2
    assert "The message is promotional, so trash it." in inputs[1]


def test_classifier_stops_after_failed_repair(monkeypatch, sample_message):
    calls = 0

    async def invalid_run(agent, value):
        nonlocal calls
        calls += 1
        return SimpleNamespace(final_output="not json")

    monkeypatch.setattr(classifier.Runner, "run", invalid_run)

    with pytest.raises(ValueError, match="classification must be JSON"):
        asyncio.run(classifier.classify(
            sample_message, "qwen3.5:2b", "http://127.0.0.1:11434/v1", "Keep mail."
        ))
    assert calls == 2


def test_build_input_contains_filename_but_not_attachment_payload(sample_message: Message):
    value = build_input(replace(sample_message, attachments=("invoice.pdf",)))
    assert "invoice.pdf" in value
    assert "attachment secret" not in value


def _mu_ok(stdout: str = "") -> subprocess.CompletedProcess[str]:
    return subprocess.CompletedProcess([], 0, stdout=stdout, stderr="")


def _labels(tmp_path: Path, prefix: str = "review") -> LabelConfig:
    return LabelConfig(True, prefix, tmp_path / "plans")


PUBLISH_RUN_ID = "20260812T030000Z-7f31"


def test_make_run_id_is_utc_and_stable():
    now = datetime(2026, 8, 12, 3, tzinfo=timezone.utc)
    assert make_run_id(now, "7f31") == "20260812T030000Z-7f31"


def test_make_row_has_schema_and_run_identity(sample_message: Message):
    row = make_row("run-1", sample_message, Result("trash", "stale", "rule"))
    assert row == {
        "schema_version": 1,
        "run_id": "run-1",
        "message_id": "<cache@example.com>",
        "path": "/mail/cache",
        "subject": "Your login code",
        "action": "trash",
        "reason": "stale",
        "source": "rule",
    }


def test_validate_publication_rejects_old_mu(monkeypatch, tmp_path: Path):
    monkeypatch.setattr(
        "mu_sieve.publication._mu", lambda *args: _mu_ok("mu 1.12.12\n")
    )
    with pytest.raises(RuntimeError, match="1.12.13"):
        validate_publication(_labels(tmp_path))


def test_validate_publication_accepts_supported_mu_and_dry_runs_probe(monkeypatch, tmp_path: Path):
    calls = []

    def mu(*args: str):
        calls.append(args)
        return _mu_ok("mu 1.12.15\n" if args == ("--version",) else "")

    monkeypatch.setattr("mu_sieve.publication._mu", mu)
    config = _labels(tmp_path)
    validate_publication(config)
    assert calls[:2] == [("--version",), ("labels", "import", "--help")]
    assert calls[2] == (
        "labels", "update", "--dry-run", "path:/__mu_sieve_nonexistent_probe__",
        "--labels=+review-probe",
    )
    assert not list((config.plan_dir / "pending").iterdir())


def test_validate_publication_rejects_missing_import_support(monkeypatch, tmp_path: Path):
    def mu(*args: str):
        return _mu_ok("mu 1.12.15\n") if args == ("--version",) else subprocess.CompletedProcess([], 1, "", "missing")

    monkeypatch.setattr("mu_sieve.publication._mu", mu)
    with pytest.raises(RuntimeError, match="labels import"):
        validate_publication(_labels(tmp_path))


def test_validate_publication_rejects_failed_prefix_probe(monkeypatch, tmp_path: Path):
    def mu(*args: str):
        if args == ("--version",):
            return _mu_ok("mu 1.12.15\n")
        if args == ("labels", "import", "--help"):
            return _mu_ok()
        return _mu_ok("IMPORT FAILED: bad label")

    monkeypatch.setattr("mu_sieve.publication._mu", mu)
    with pytest.raises(RuntimeError, match="prefix"):
        validate_publication(_labels(tmp_path))


def test_validate_publication_rejects_unwritable_plan_directory(monkeypatch, tmp_path: Path):
    monkeypatch.setattr(
        "mu_sieve.publication.tempfile.NamedTemporaryFile",
        Mock(side_effect=OSError("permission denied")),
    )
    with pytest.raises(RuntimeError, match="plan directory"):
        validate_publication(_labels(tmp_path))


def test_publish_writes_verified_plan_and_additive_labels(monkeypatch, tmp_path: Path, sample_message: Message):
    calls = []
    config = _labels(tmp_path)
    rows = [
        make_row(PUBLISH_RUN_ID, sample_message, Result("trash", "old", "rule")),
        make_row(PUBLISH_RUN_ID, replace(sample_message, path=Path("/mail/error")), Result("keep", "bad", "error")),
        make_row(PUBLISH_RUN_ID, replace(sample_message, path=Path("/mail/keep")), Result("keep", "wanted", "llm")),
    ]

    def mu(*args: str):
        calls.append(args)
        if args[:3] == ("labels", "import", "--dry-run"):
            content = Path(args[3]).read_text(encoding="utf-8")
            assert "path:/mail/cache" in content
            assert "message-id:<cache@example.com>" in content
            assert f"labels:review-run-{PUBLISH_RUN_ID},review-run-{PUBLISH_RUN_ID}-trash" in content
            assert f"labels:review-run-{PUBLISH_RUN_ID},review-run-{PUBLISH_RUN_ID}-error" in content
            assert f"labels:review-run-{PUBLISH_RUN_ID},review-run-{PUBLISH_RUN_ID}-keep" in content
            return _mu_ok()
        if args[:2] == ("labels", "import"):
            return _mu_ok()
        assert not (config.plan_dir / "pending" / f"{PUBLISH_RUN_ID}.jsonl").exists()
        return _mu_ok('[{":path":"/mail/cache"},{"path":"/mail/error"},{"path":"/mail/keep"}]')

    monkeypatch.setattr("mu_sieve.publication._mu", mu)
    path = publish(rows, config)
    assert [call[:3] for call in calls] == [
        ("labels", "import", "--dry-run"),
        ("labels", "import", str(calls[1][2])),
        ("find", "--format=json", f"label:review-run-{PUBLISH_RUN_ID}"),
    ]
    assert path == config.plan_dir / "pending" / f"{PUBLISH_RUN_ID}.jsonl"
    assert [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()] == rows
    assert not [item for item in path.parent.iterdir() if item != path]


@pytest.mark.parametrize(
    ("stage", "failure", "match"),
    [
        ("import", lambda: subprocess.CompletedProcess([], 1, "", "broken"), "import failed"),
        ("import", lambda: _mu_ok("import failed: broken"), "import failed"),
        ("find", lambda: _mu_ok('[{":path":"/mail/other"}]'), "verification"),
        ("find", lambda: _mu_ok('[{":path":"/mail/cache"},{":path":"/mail/other"}]'), "verification"),
    ],
)
def test_publish_rolls_back_only_this_run_after_import_failure(
    monkeypatch, tmp_path: Path, sample_message: Message, stage: str, failure, match: str
):
    calls = []

    def mu(*args: str):
        calls.append(args)
        if args[:3] == ("labels", "import", "--dry-run"):
            return _mu_ok()
        if args[:2] == ("labels", "import"):
            return failure() if stage == "import" else _mu_ok()
        if args[:2] == ("find", "--format=json"):
            return failure() if stage == "find" else _mu_ok()
        return _mu_ok()

    monkeypatch.setattr("mu_sieve.publication._mu", mu)
    with pytest.raises(RuntimeError, match=match):
        publish([make_row(PUBLISH_RUN_ID, sample_message, Result("trash", "old", "rule"))], _labels(tmp_path))
    rollback = calls[-1]
    assert rollback == (
        "labels", "update", f"label:review-run-{PUBLISH_RUN_ID}",
        f"--labels=-review-run-{PUBLISH_RUN_ID},-review-run-{PUBLISH_RUN_ID}-trash,-review-run-{PUBLISH_RUN_ID}-keep,-review-run-{PUBLISH_RUN_ID}-error",
    )
    assert "clear" not in rollback


def test_publish_reports_rollback_failure(monkeypatch, tmp_path: Path, sample_message: Message):
    def mu(*args: str):
        if args[:3] == ("labels", "import", "--dry-run"):
            return _mu_ok()
        if args[:2] == ("labels", "import"):
            return subprocess.CompletedProcess([], 1, "", "import broken")
        return subprocess.CompletedProcess([], 1, "", "rollback broken")

    monkeypatch.setattr("mu_sieve.publication._mu", mu)
    with pytest.raises(RuntimeError, match="import failed.*rollback failed"):
        publish([make_row(PUBLISH_RUN_ID, sample_message, Result("trash", "old", "rule"))], _labels(tmp_path))


def test_publish_rejects_duplicate_paths_before_mu(monkeypatch, tmp_path: Path, sample_message: Message):
    mu = Mock()
    monkeypatch.setattr("mu_sieve.publication._mu", mu)
    row = make_row(PUBLISH_RUN_ID, sample_message, Result("trash", "old", "rule"))
    with pytest.raises(ValueError, match="duplicate"):
        publish([row, row], _labels(tmp_path))
    mu.assert_not_called()


@pytest.mark.parametrize(
    "run_id",
    [
        "run-1",
        "../escape",
        "20260812T030000Z-7f31\nnext",
        "２０２６０８１２T０３００００Z-7f31",
    ],
)
def test_publish_rejects_unsafe_run_id_before_mu(monkeypatch, tmp_path: Path, sample_message: Message, run_id: str):
    mu = Mock()
    monkeypatch.setattr("mu_sieve.publication._mu", mu)
    with pytest.raises(ValueError, match="run ID"):
        publish([make_row(run_id, sample_message, Result("trash", "old", "rule"))], _labels(tmp_path))
    mu.assert_not_called()


@pytest.mark.parametrize(
    ("field", "value"),
    [("path", "/mail/cache\nlabels:injected"), ("message_id", "<cache@example.com>\r\nlabels:injected")],
)
def test_publish_rejects_line_injection_before_mu(
    monkeypatch, tmp_path: Path, sample_message: Message, field: str, value: str
):
    mu = Mock()
    monkeypatch.setattr("mu_sieve.publication._mu", mu)
    row = make_row(PUBLISH_RUN_ID, sample_message, Result("trash", "old", "rule"))
    row[field] = value
    with pytest.raises(ValueError, match="line"):
        publish([row], _labels(tmp_path))
    mu.assert_not_called()


def test_publish_rejects_line_injected_label_prefix_before_mu(monkeypatch, tmp_path: Path, sample_message: Message):
    mu = Mock()
    monkeypatch.setattr("mu_sieve.publication._mu", mu)
    row = make_row(PUBLISH_RUN_ID, sample_message, Result("trash", "old", "rule"))
    with pytest.raises(ValueError, match="prefix"):
        publish([row], _labels(tmp_path, "review\nlabels:injected"))
    mu.assert_not_called()


def test_write_temp_removes_partial_file_after_fsync_failure(monkeypatch, tmp_path: Path):
    pending = tmp_path / "pending"
    pending.mkdir()
    monkeypatch.setattr("mu_sieve.publication.os.fsync", Mock(side_effect=OSError("disk full")))
    with pytest.raises(RuntimeError, match="plan directory"):
        publication._write_temp(pending, "partial")
    assert not list(pending.iterdir())


def test_publish_rolls_back_after_keyboard_interrupt(monkeypatch, tmp_path: Path, sample_message: Message):
    calls = []

    def mu(*args: str):
        calls.append(args)
        if args[:3] == ("labels", "import", "--dry-run"):
            return _mu_ok()
        if args[:2] == ("labels", "import"):
            return _mu_ok()
        if args[:2] == ("find", "--format=json"):
            raise KeyboardInterrupt
        return _mu_ok()

    monkeypatch.setattr("mu_sieve.publication._mu", mu)
    with pytest.raises(KeyboardInterrupt):
        publish([make_row(PUBLISH_RUN_ID, sample_message, Result("trash", "old", "rule"))], _labels(tmp_path))
    assert calls[-1] == (
        "labels", "update", f"label:review-run-{PUBLISH_RUN_ID}",
        f"--labels=-review-run-{PUBLISH_RUN_ID},-review-run-{PUBLISH_RUN_ID}-trash,-review-run-{PUBLISH_RUN_ID}-keep,-review-run-{PUBLISH_RUN_ID}-error",
    )
