# lachesis

[![CI](https://github.com/otakup0pe/lachesis/actions/workflows/ci.yml/badge.svg)](https://github.com/otakup0pe/lachesis/actions/workflows/ci.yml)
[![Maintenance](https://img.shields.io/maintenance/yes/2026.svg)](https://github.com/otakup0pe/lachesis)
[![Release](https://img.shields.io/github/v/release/otakup0pe/lachesis)](https://github.com/otakup0pe/lachesis/releases)
[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

Provider-neutral Erlang/OTP runtime for LLM APIs.

Applications call one orchestration facade and exchange the opaque
provider-neutral values owned by
[erl_llm](https://github.com/otakup0pe/erl_llm). Provider OTP applications
register independent backends for their wire protocol, authentication,
request/response translation, and provider errors.

The [API reference](https://otakup0pe.github.io/lachesis/) is published to GitHub Pages from release tags. Run `make docs` from a checkout and open `doc/index.html` to preview it locally.

## Getting started

Lachesis requires Erlang/OTP 27 or newer. Add a released Git tag from
[Lachesis releases](https://github.com/otakup0pe/lachesis/releases) to your
Rebar3 dependencies. Add the provider adapter too if you are using a separate one.
For the `0.1.0` release, add this entry to `deps` in `rebar.config`.

```erlang
{lachesis, {git, "https://github.com/otakup0pe/lachesis.git", {tag, "0.1.0"}}}
```

Add `lachesis` to your application's `applications` list. To try it without
credentials, save this adapter as `src/hello_backend.erl` in your application.

```erlang
-module(hello_backend).
-behaviour(erl_llm_backend).
-export([contract_version/0, id/0, capabilities/0, send_chat/2]).

contract_version() -> 2.
id() -> hello.
capabilities() -> [chat].

send_chat(_Messages, _Options) ->
    Reply = erl_llm:new_message(#{role => assistant, content => <<"Hello!">>}),
    Output = erl_llm:new_output(#{message => Reply, finish_reason => stop}),
    {ok, erl_llm:new_response(#{outputs => [Output]})}.
```

Run `rebar3 shell` and enter these expressions.

```erlang
{ok, _} = application:ensure_all_started(lachesis).
ok = lachesis:register_backend(hello, hello_backend).
Message = erl_llm:new_message(#{role => user, content => <<"Say hello">>}).
{ok, Response} = lachesis:chat([Message], #{provider => hello, model => <<"hello">>}).
[Output] = erl_llm:response_outputs(Response).
erl_llm:message_content(erl_llm:output_message(Output)).
```

The final expression returns `<<"Hello!">>`. For a live request, start a provider
application such as [erl_openrouter](https://github.com/otakup0pe/erl_openrouter)
or [erl_anthropic](https://github.com/otakup0pe/erl_anthropic) with its credentials.
Set `provider` to its ID and `model` to a model available to your account.

## Ownership

`lachesis` owns:

- orchestration over the neutral contract owned by `erl_llm`
- the supervised backend registry
- provider selection from the explicit `provider` option
- named profiles that validate provider, model, auth, and generation options
  before execution
- route identity, telemetry, rate limiting, and circuit breakers
- retry budgets and breaker accounting, using `erl_llm` for backoff
- the resilience envelope around EVERY verb, not just chat:
  `lachesis:invoke/2` applies capability admission, circuit breaking, the
  in-flight semaphore, rate limiting, retry, hold-open, result
  conformance and the request span to any operation a provider defines.
  `lachesis:chat/3` and `lachesis:embeddings/3` are callers of it.

Provider applications own:

- endpoints and authentication
- native request and streaming formats
- response and error normalization
- provider-specific options and capabilities
- exactly ONE upstream attempt per operation, plus the policy that
  operation runs under -- which capabilities the route must declare,
  whether its breaker is model- or route-scoped, whether it may be
  retried, and whether its health outcome is known when the attempt
  returns

Consumers own routing and fallback policy. Lachesis never infers a
provider from a model string and never silently crosses providers.

## Profiles

A profile is a named provider/model/default-options bundle. Construction
resolves the registered backend and runs its local validation, including
credential availability, so unsupported provider options fail before an
agent or network request starts.

```erlang
{ok, Profile} = lachesis:profile(#{
    name => <<"anthropic-fast">>,
    provider => anthropic,
    model => <<"claude-haiku-5-5">>,
    options => #{max_tokens => 256}
}),
anthropic = lachesis:profile_provider(Profile).
```

Applications own their profile tables. Lachesis supplies the opaque,
validated mechanism; it does not ship deployment policy or credentials.

## Route identity

The route config describes a provider, endpoint, credential scope, model,
and the adapter capabilities the route enables. `lachesis:route_id/1`
returns the provider, endpoint ID, and credential scope as a tuple.

Runtime buckets, in-flight limits, and the aggregate breaker use the
configured atom `id`. Model breakers also use the model and operation.
Assign a distinct `id` to each endpoint and credential scope that needs
independent limits and circuit state.

Use `credential_scope => default` for the adapter's configured credentials.
OpenRouter and Anthropic accept `default`. An adapter that supports
credential-free requests can accept `none`. For an explicit upstream URL,
set a binary `endpoint` and a distinct `endpoint_id`.

## Retries

Set `max_retries` to a non-negative integer. Zero permits one attempt.
Optional `backoff` keys are `base_ms`, `max_ms`, and `jitter`. A retry
honors an adapter's `retry_after_ms` when it exceeds the configured delay.

Errors classified by the adapter as `rate_limited` or `overloaded` can be
retried without counting as breaker failures. An unclassified upstream
`503` counts as a server failure.

## Capacity and quota

Two different things limit outbound work, and they are separate
primitives because upstreams differ in which one they enforce.

`rate_limiter_opts` is a per-route token bucket: quota over time.
`in_flight_opts` is a per-route semaphore: how many requests may be
open against that upstream at once, which is what slot-shaped hosts
admit on and what a bucket cannot express.

```erlang
{lachesis, [
    {in_flight_opts, #{
        max_in_flight => 8,
        per_route => #{featherless => #{max_in_flight => 2}}
    }}
]}.
```

A route with no configured cap runs uncapped. A request that has no
slot is refused with an `overloaded` error before it spends a token,
and it holds its slot for the whole request, retries included.

## Route state

Each route's bucket, semaphore and breakers are processes built on
first use, and each reads configuration only when it is built.

- `lachesis:route_state/1` reports them; a primitive that does not
  exist reads as `undefined` rather than being created to answer.
- `lachesis:reconfigure_route/2` changes the running processes without
  discarding what they have accounted for. Route identity -- provider,
  endpoint, credential scope -- is refused, because the bucket and the
  breakers are keyed on it.
- `lachesis:reset_route/1` discards one route's processes so the next
  request rebuilds them from current configuration.

## Development

Run `make test` for checkout-based development. Run `make test-locked` to
verify the released dependency pins with no `_checkouts` overrides. CI uses
that gate for EUnit, Dialyzer, and coverage.

## Note on AI Usage

This project has been developed with AI assistance. Contributions
making use of AI generated content are welcome, however they _must_ be
human reviewed prior to submission as pull requests, or issues. All
contributors must be able to fully explain and defend any AI generated
code, documentation, issues, or tests they submit. Contributions
making use of AI must have this explicitly declared in the pull
request or issue. This also applies to utilization of AI for reviewing
of pull requests.

## Feedback, bug-reports, requests, ...

Are all [welcome](https://github.com/otakup0pe/lachesis/issues)!

## License

Apache License 2.0. See [LICENSE](LICENSE).
