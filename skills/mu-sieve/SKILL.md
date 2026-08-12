---
name: mu-sieve
description: Use when the user asks to triage, sieve, clean, or identify disposable Maildir email with mu-sieve.
---

# mu-sieve

mu-sieve v1 only produces a local JSONL keep/trash recommendation plan. It does not change Maildir messages.

## Preflight

From the project root, confirm `mu`, `uv`, and `ollama` are available; confirm the config file exists; and confirm the exact `model` configured there appears in `ollama list`. Use the config path explicitly when it is not the default:

```bash
command -v mu uv ollama
test -f ~/.config/mu-sieve/config.toml
ollama list
uv run mu-sieve --config ~/.config/mu-sieve/config.toml
```

## Run and report

Run `uv run mu-sieve --config <path>` from the project root. Treat stdout as JSON Lines: count recommendations by `action` and `source`, then report any rows whose `source` is `error` and the command exit status.

`action: "trash"` is a recommendation only. Never say that a message was moved or deleted: v1 has no mutation command and produces a plan only.

Use `uv run mu-sieve --config <path> --clear-cache` only to invalidate cached classifications; it also does not alter Maildir messages.
