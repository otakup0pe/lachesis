# Changelog

Notable changes to Lachesis are recorded here. This project follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

- Route chat and embeddings through registered `erl_llm` backends.
- Validate named profiles and explicit routes before dispatch.
- Apply quotas, concurrency limits, and circuit breaking per route.
- Expose live route state, reconfiguration, and telemetry.
- Publish the API reference from release tags on GitHub Pages.

- Validate retry budgets before dispatch and use shared `erl_llm` backoff.
- Keep provider rate limits and overload out of breaker failure counts.
