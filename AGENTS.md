# mu-sieve development guide

## Project

- Python 3.11+ project managed with `uv` and a `src/` layout.
- Run the CLI with `uv run mu-sieve`.
- Run the full test suite with `uv run pytest -q`.
- Compile-check with `uv run python -m compileall -q src`.

## Safety invariants

- Version 1 produces `keep`/`trash` JSONL recommendations only; it must never move, delete, or modify Maildir messages.
- Model traffic must remain local to a validated loopback Ollama endpoint.
- Keep OpenAI tracing, environment proxies, and HTTP redirects disabled.
- Send only message headers, truncated plain-text body, and attachment filenames to the model; never decode attachment payloads.
- Classification or parsing failures must fail safe to `keep` with `source: "error"`.
- Keep stdout as JSON Lines only and send diagnostics to stderr.

## Change discipline

- Use test-driven development for behavior changes.
- Preserve deterministic rule-first evaluation before cache and LLM classification.
- Run the full test suite before completing a change.
