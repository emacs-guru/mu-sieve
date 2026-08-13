from dataclasses import dataclass, field
from datetime import timedelta
import ipaddress
import os
from pathlib import Path
import re
import tomllib
from urllib.parse import urlsplit


@dataclass(frozen=True)
class RuleConfig:
    name: str
    older_than: timedelta | None = None
    subject: re.Pattern[str] | None = None
    body: re.Pattern[str] | None = None


def default_plan_dir() -> Path:
    state_home = os.environ.get("XDG_STATE_HOME")
    return (Path(state_home) if state_home else Path.home() / ".local/state") / "mu-sieve/plans"


@dataclass(frozen=True)
class LabelConfig:
    enabled: bool = False
    prefix: str = "mu-sieve"
    plan_dir: Path = field(default_factory=default_plan_dir)


@dataclass(frozen=True)
class Config:
    query: str
    model: str
    base_url: str
    policy: str
    max_messages: int
    body_limit: int
    cache: Path
    rules: tuple[RuleConfig, ...]
    labels: LabelConfig = field(default_factory=LabelConfig)


def parse_duration(value: str) -> timedelta:
    if not isinstance(value, str):
        raise ValueError("duration must be a string")
    match = re.fullmatch(r"[1-9][0-9]*[mhd]", value)
    if not match:
        raise ValueError("duration must match [1-9][0-9]*[mhd]")
    amount, unit = int(value[:-1]), value[-1]
    return timedelta(**{"minutes": amount} if unit == "m" else {"hours": amount} if unit == "h" else {"days": amount})


def load_config(path: Path) -> Config:
    data = tomllib.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise ValueError("configuration must be a TOML table")
    allowed = {
        "query", "model", "base_url", "policy", "max_messages", "body_limit", "cache", "rules", "labels",
    }
    unknown = set(data) - allowed
    if unknown:
        raise ValueError(f"unknown configuration keys: {', '.join(sorted(unknown))}")

    required = {}
    for key in ("query", "model", "base_url", "policy"):
        value = data.get(key)
        if not isinstance(value, str) or not value.strip():
            raise ValueError(f"{key} must be a non-empty string")
        required[key] = value

    base_url = required["base_url"]
    try:
        endpoint = urlsplit(base_url)
        host = endpoint.hostname
        port = endpoint.port
    except ValueError as exc:
        raise ValueError("base_url must be a valid local HTTP endpoint") from exc
    if endpoint.scheme != "http" or endpoint.username or endpoint.password or not host or port is None or not 1 <= port <= 65535:
        raise ValueError("base_url must be an HTTP loopback endpoint with a valid port")
    try:
        is_loopback = ipaddress.ip_address(host).is_loopback
    except ValueError:
        is_loopback = host.lower() == "localhost"
    if not is_loopback:
        raise ValueError("base_url hostname must be localhost or a loopback IP")

    def positive_int(key: str, default: int) -> int:
        value = data.get(key, default)
        if isinstance(value, bool) or not isinstance(value, int) or value <= 0:
            raise ValueError(f"{key} must be a positive integer")
        return value

    cache_value = data.get("cache", "~/.cache/mu-sieve/cache.sqlite3")
    if not isinstance(cache_value, str) or not cache_value.strip():
        raise ValueError("cache must be a non-empty string")

    labels_data = data.get("labels", {})
    if not isinstance(labels_data, dict):
        raise ValueError("labels must be a table")
    unknown_labels = set(labels_data) - {"enabled", "prefix", "plan_dir"}
    if unknown_labels:
        raise ValueError(f"unknown label keys: {', '.join(sorted(unknown_labels))}")
    enabled = labels_data.get("enabled", False)
    if not isinstance(enabled, bool):
        raise ValueError("labels.enabled must be a boolean")
    prefix = labels_data.get("prefix", "mu-sieve")
    if not isinstance(prefix, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", prefix):
        raise ValueError("labels.prefix must match [A-Za-z0-9][A-Za-z0-9._-]*")
    plan_dir = labels_data.get("plan_dir", str(default_plan_dir()))
    if not isinstance(plan_dir, str) or not plan_dir.strip():
        raise ValueError("labels.plan_dir must be a non-empty string")

    rules_data = data.get("rules", [])
    if not isinstance(rules_data, list):
        raise ValueError("rules must be an array of tables")
    rules = []
    names = set()
    allowed_rule = {"name", "older_than", "subject", "body"}
    for raw in rules_data:
        if not isinstance(raw, dict):
            raise ValueError("each rule must be a table")
        unknown = set(raw) - allowed_rule
        if unknown:
            raise ValueError(f"unknown rule keys: {', '.join(sorted(unknown))}")
        name = raw.get("name")
        if not isinstance(name, str) or not name.strip() or name in names:
            raise ValueError("rule names must be non-empty and unique")
        names.add(name)
        older_than = parse_duration(raw["older_than"]) if "older_than" in raw else None
        try:
            subject = re.compile(raw["subject"]) if "subject" in raw and isinstance(raw["subject"], str) else None
            body = re.compile(raw["body"]) if "body" in raw and isinstance(raw["body"], str) else None
        except re.error as exc:
            raise ValueError("rule patterns must be valid regular expressions") from exc
        if ("subject" in raw and subject is None) or ("body" in raw and body is None):
            raise ValueError("rule patterns must be strings")
        if older_than is None and subject is None and body is None:
            raise ValueError("each rule needs a condition")
        rules.append(RuleConfig(name, older_than, subject, body))

    return Config(
        query=required["query"],
        model=required["model"],
        base_url=base_url,
        policy=required["policy"],
        max_messages=positive_int("max_messages", 100),
        body_limit=positive_int("body_limit", 8000),
        cache=Path(cache_value).expanduser(),
        rules=tuple(rules),
        labels=LabelConfig(enabled, prefix, Path(plan_dir).expanduser()),
    )
