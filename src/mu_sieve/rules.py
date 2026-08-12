from datetime import datetime, timezone

from mu_sieve.config import RuleConfig
from mu_sieve.mail import Message


def _utc(value: datetime) -> datetime:
    return value.replace(tzinfo=timezone.utc) if value.tzinfo is None else value.astimezone(timezone.utc)


def matching_rule(message: Message, rules: tuple[RuleConfig, ...], now: datetime) -> str | None:
    message_date = _utc(message.date)
    now = _utc(now)
    for rule in rules:
        checks = (
            rule.older_than is None or (message_date <= now and now - message_date >= rule.older_than),
            rule.subject is None or rule.subject.search(message.subject) is not None,
            rule.body is None or rule.body.search(message.body) is not None,
        )
        if all(checks):
            return rule.name
    return None
