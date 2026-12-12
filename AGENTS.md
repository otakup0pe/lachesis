# AGENTS.md

## Project

Lachesis is the provider-neutral Erlang/OTP orchestration runtime for LLM
operations. It owns provider registration, profiles, resilience primitives,
route state, and telemetry over the neutral contract defined by erl_llm.

## Build and Test

Run the checkout-composed aggregate gate with `make test`. Before release,
run `make test-locked`; it hides `_checkouts` and resolves only the
dependencies pinned in `rebar.lock`.

Use `make dev-upgrade DEP=erl_llm` to advance a git dependency and verify
that its lock ref moved.

## Conventions

- OTP 27 or newer.
- `warnings_as_errors` remains enabled.
- `rebar.lock` is the shipped dependency source of truth.
- `_checkouts` is temporary local iteration state.
- Provider adapters perform one upstream attempt; orchestration policy stays
  in Lachesis.
- Never infer a provider from a model name or silently cross providers.
