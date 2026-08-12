from pathlib import Path

import pytest

from mu_sieve.config import load_config, parse_duration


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


def test_rejects_remote_endpoint(tmp_path: Path):
    text = BASE_CONFIG.replace("http://127.0.0.1:11434/v1", "https://example.com/v1")
    with pytest.raises(ValueError):
        load_config(write_config(tmp_path, text))


@pytest.mark.parametrize(
    "extra",
    [
        "max_messages = 0\n",
        '[[rules]]\nname = "empty"\n',
        '[[rules]]\nname = "bad"\nsubject = "["\n',
    ],
)
def test_rejects_invalid_values(tmp_path: Path, extra: str):
    with pytest.raises(ValueError):
        load_config(write_config(tmp_path, BASE_CONFIG + extra))
