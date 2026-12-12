# Changelog

## 0.4.0 - 2026-12-12

### Added

- Provider traffic can go through an HTTP proxy, for gateways whose outbound traffic must pass an egress proxy. Set `outbound_proxy` (TOML: `routing.outbound_proxy`), or let LLMProxy use `HTTPS_PROXY` and `HTTP_PROXY`; `outbound_no_proxy` or `NO_PROXY` lists hosts that connect directly. It covers the built-in providers, ReqLLM-backed providers, provider usage polling and OpenAI Codex OAuth. Proxied OpenAI Codex streams use server-sent events instead of a WebSocket, which cannot use a proxy (#36).

### Changed

- Require llm_db 2026.11 for current model metadata and pricing, and ReqLLM 1.32, which it requires. ReqLLM 1.32 also brings Finch 0.24, which proxied ReqLLM streams need.

### Fixed

- Streaming requests through the built-in Anthropic and OpenAI-compatible providers work again. They failed with a 502 after the upstream had already answered, because the heartbeat worker read a response body that only the requesting process may read; clients that retried were billed by the provider for each attempt without the usage being recorded (#35).
- When a streaming request gets an error status, the error returned to the client carries the provider's message, and rate limits are classified from the provider's error body, instead of a generic "Upstream provider request failed".
- The bundled migrations run on PostgreSQL and other databases besides SQLite and QuackDB. `20260726000001_widen_token_counters` stopped with a `CaseClauseError` on them; it now widens the API key token counters to `bigint` there too (#34).

## 0.3.1 - 2026-10-23

### Security

- Update ReqLLM to 1.29.0, which verifies TLS certificates and hostnames for secure WebSocket connections. Earlier ReqLLM versions did not verify certificates for OpenAI Codex WebSocket sessions, which the proxy uses for streaming Codex requests ([GHSA-6vww-5m28-f26v](https://github.com/agentjido/req_llm/security/advisories/GHSA-6vww-5m28-f26v)).

## 0.3.0 - 2026-10-03

### Breaking changes

- Custom adapters must apply cooldown policy through `Provider`/`Execution` or `Providers.RateLimit.record/1` with the provider and model context. HTTP and adapter error-conversion helpers no longer persist cooldowns themselves.
- `TokenPool.Server.mark_rate_limited/1` now uses the provider's short throttling fallback instead of four hours. Subscription integrations must explicitly classify quota exhaustion rather than rely on that default.

### Added

- Provider-specific `rate_limit_cooldown_ms` and `quota_cooldown_ms` fallback settings in application configuration and standalone TOML.

### Changed

- Explicit Codex subscription quota exhaustion uses an account-wide cooldown until the reported reset, or the quota fallback when no usable reset is available. Ordinary throttling remains model-scoped when the model is known. Existing persisted cooldowns are not reset during upgrades.

### Deprecated

- The global `token_cooldown_ms` setting is deprecated in favor of provider-specific settings. An explicit legacy value warns when used and supplies only the quota fallback when no provider override is configured.

### Fixed

- Ordinary API throttling, including a bare Codex 429, defaults to a 30-second cooldown instead of a four-hour subscription cooldown.
- Buffered ReqLLM errors retain `Retry-After` headers. Valid upstream retry/reset hints take precedence over fallback durations, HTTP-date retry hints are supported, and zero or elapsed hints create no new cooldown.
- Cooldowns respect the configured provider when routes share a credential pool, and HTTP error rendering no longer applies a second cooldown. Pre-stream HTTP errors include the selected `Retry-After` delay.
- Authentication, billing, and insufficient-credit errors do not acquire an invented temporary cooldown.

## 0.2.2 - 2026-09-30

### Added

- The ReqLLM `:llm_proxy` provider streams in-process. `ReqLLM.stream_text/3` and related calls run through LLMProxy routing, guardrails, accounting, telemetry, fallback handling, and concurrency leases without an HTTP request, and cancelling the stream releases its lease.

### Fixed

- ReqLLM messages and tools are encoded as OpenAI wire data before routing, so normalized `ReqLLM.Context` requests parse like HTTP requests instead of failing on message structs.
- OpenAI Codex Chat and Responses requests forward stable `prompt_cache_key` and session/thread identities scoped to the authenticated API key.
- OpenAI Codex quota errors keep their upstream status when the error is nested in a WebSocket frame, and status-less quota codes with a future `resets_at` now set the model-token cooldown and retry delay.
- OpenAI cached input tokens are normalized once before accounting; raw ReqLLM usage maps are no longer counted twice.
- Provider-usage refresh no longer fails before dispatch because of an incompatible Finch and connect-options combination in the HTTP builder.

## 0.2.1 - 2026-09-04

### Added

- GPT-6 Astra model metadata and pricing, with OpenAI Codex support through the updated provider catalog.

### Fixed

- Buffered OpenAI Codex requests now use HTTP-compatible connection and pool timeouts instead of failing with an upstream error before dispatch.

## 0.2.0 - 2026-08-26

### Breaking changes

- Standalone non-secret runtime settings now come from TOML instead of
  environment variables. `PORT`, `PUBLIC_URL`, `DATABASE_PATH`, `QUACKDB_URI`,
  `QUACKDB_ENDPOINT`, `LLM_PROXY_RPC_SOCKET`, `LLM_PROXY_BODY_LIMIT_BYTES`,
  `LLM_PROXY_PROVIDER_CONNECT_TIMEOUT_MS`, `LLM_MAX_RETRIES`,
  `LLM_FALLBACKS`, and `OTEL_EXPORTER_OTLP_ENDPOINT` are no longer read.
  Configure the corresponding `[server]`, `[storage]`, `[routing]`,
  `[telemetry]`, provider, and model-route settings in the standalone TOML file.
- Standalone `OPENAI_API_KEYS`, `ANTHROPIC_API_KEYS`, `OPENROUTER_API_KEYS`, and
  `OPENAI_CODEX_TOKENS` bootstrapping has been removed. Seed API-key pools with
  the secret `LLM_PROXY_PROVIDER_KEYS` JSON object. Provision Codex OAuth through
  the admin login flow and preserve its stored token rows in backups.
- Standalone TOML is now strict and rejects unknown sections, unknown keys, and
  provider credentials. Library mode remains configured through ordinary Elixir
  application configuration and may source secrets however the host chooses.
- Storage upgrades add provider-token priority, API-key lifecycle state, and
  content-capture policy. Existing provider tokens receive priority `0`, existing
  API keys remain enabled, and trace-enabled keys retain content capture. Other
  existing keys stop automatic message and cache capture after migration;
  operators must apply the bundled migrations and enforce their retention policy
  for content stored before this release.

### Added

- Catalog models can use latency-aware routing within each configured order tier.
  The supervised node-local tracker explores cold deployments, retains bounded
  fresh samples, ranks buffered calls by median attempt duration, and ranks
  streams only by median time to first observable output.
- Token selection now skips accounts only while fresh provider-usage snapshots
  prove exhaustion, waits for every exhausted window to reset, and persists
  account- or model-scoped rate-limit cooldowns across restarts without storing
  raw model IDs.
- A supervised provider-usage tracker now reports each configured OpenAI Codex
  or GLM Coding Plan account separately. The optional Incant admin surface shows
  live upstream windows, availability, reset times, freshness, and safe errors,
  with bounded automatic refresh and manual refresh actions. Provider payloads
  use strict JSONCodec boundaries, response sizes are capped, and malformed or
  out-of-scope refresh results fail atomically.
- Provider-token pools support affinity or fill-first selection. Fill-first
  orders healthy tokens within the existing OAuth-first/API-key-fallback
  boundary by persisted non-negative priority and stable token ID.
- An optional public-model allowlist keeps HTTP discovery, setup helpers,
  SafeRPC status, and request admission aligned. Standalone deployments
  configure visible aliases through `catalog.public_models` in strict TOML;
  library hosts use normal application configuration.
- API keys can be disabled and re-enabled without deleting their limits, usage,
  or audit history. Disabled keys receive the normal invalid-key response.
- Provider API keys and OAuth tokens can use a pluggable at-rest codec with a
  versioned AES-256-GCM keyring, explicit migration, verification, rotation,
  and controlled plaintext rollback tasks.
- API keys can now set an in-memory concurrent-request limit with stream-safe,
  process-monitored leases across in-process, ReqLLM, SafeRPC, and HTTP
  generation or moderation calls.
- API keys now expose an explicit `capture_content` policy for message, trace-body,
  and deterministic response-cache storage.

### Changed

- The bundled DuckDB storage dependency now requires QuackDB 0.5.20 so timestamped
  Ecto migrations can roll back without overflowing migration versions.
- Content capture is disabled by default for new API keys. Usage, cost, latency,
  and content-free trace metadata remain available, while message extraction,
  trace-body serialization, and cache access require explicit capture consent.
- Provider fallback now has a strict attempt budget and replays only proven-safe
  failures by default. Timeouts and 5xx responses require the explicit
  `:allow_uncertain` compatibility policy, and visible streams are never
  replayed.

### Fixed

- Active-work leases are released when their owning client process disconnects,
  preventing stale activity counts from blocking drains.

### Security

- Provider-token encryption uses a keyring separate from the API master key,
  creates redacted request-scoped credentials only after token selection, and
  fails closed when an encrypted credential is selected without its keyring.
- Sensitive Incant fields are redacted before local rendering or remote SafeRPC
  transport.

## 0.1.1 - 2026-08-01

### Fixed

- Streaming endpoints now wait for the first upstream event before committing HTTP 200, return immediate lazy-stream failures as HTTP errors, and render sanitized protocol error events when providers fail after streaming begins.
- OpenAI Codex stream failures now preserve safe upstream reasons, while trace-correlated diagnostics distinguish upstream failures from local storage errors without exposing request, query, or credential data.
- Token counters now use 64-bit database columns, and accounting exceptions are reported internally without turning a completed model stream into a client failure.
- OpenAI-compatible provider failures now return one normalized error object, forwarding structured upstream fields without duplicate `details.error` wrappers or inspected Elixir terms.
- Public HTTP and SSE errors now use protocol-native OpenAI or Anthropic envelopes across authentication, quotas, JSON parsing, draining, guardrails, moderation, routing, and provider failures; only bounded safe fields reach clients.
- Release deployment drains now work from clean release-eval VMs, advertise their bounded SafeRPC atom vocabulary, and restore request acceptance when a drain deadline expires.
- OpenAI Codex WebSockets now use a finite connection deadline with no default established-stream receive deadline, and timeout or handshake failures retain safe phase/status diagnostics.
- Named tool choices and function tool definitions now normalize across OpenAI Chat, OpenAI Responses, and Anthropic Messages routing boundaries.
- ReqLLM now uses the released Hex package at v1.18, replacing the temporary Git pin; Cowboy/Cowlib were updated to versions that resolve the newly published memory-exhaustion advisories.

### Security

- Require SafeRPC 0.1.15 or later for bounded frames, strict request validation, executable ETF rejection, and isolated listener failures.

## 0.1.0 - 2026-07-22

### Added

- In-process execution through `LLMProxy.Provider` and `LLMProxy.chat/2`.
- ReqLLM provider registration as `:llm_proxy`, including remote BEAM calls.
- Model catalog with aliases, ordered or shuffled deployments, per-deployment
  timeouts, circuit breakers, retries, and fallback across providers and models.
- Direct providers for OpenAI, Anthropic, OpenRouter, OpenAI Codex, and Kimi
  Code, plus an OpenAI-compatible provider helper for custom upstreams.
- Reasoning effort levels forwarded to models that support them.
- OpenAI Chat Completions (`/v1/chat/completions`) with streaming.
- Anthropic Messages (`/v1/messages`) with streaming.
- OpenAI Responses (`/v1/responses`) with streaming.
- OpenAI Moderations (`/v1/moderations`).
- Streaming heartbeats during upstream silence, bounded connection capacity,
  and terminal-failure classification.
- Configurable request body limits with authentication before body parsing.
- API key management with per-key token, message, and cache quotas plus
  composable budget limits.
- Provider token pools with stable user pinning and `Retry-After` cooldowns.
- Usage tracking for input, output, and cache tokens plus estimated USD cost.
- Request metadata and tags for cost attribution.
- Trace logging with request and response bodies, latency, and a feedback API.
- Guardrail hooks for request, response, and stream policy without a bundled
  policy engine.
- Deterministic cache hooks for pluggable non-stream response caching.
- Embeddable storage migrations with SQLite and DuckDB (QuackDB) adapters.
- Optional Incant admin surfaces for API keys, provider tokens, traces, and
  messages, plus an operations dashboard.
- OpenTelemetry instrumentation for HTTP, Ecto, and Req.
- Drain support for graceful deployments.

### Compatibility

- Requires Elixir 1.17 or later.
- Incant integration is optional and supports Incant 0.1.x.
