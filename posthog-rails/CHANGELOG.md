# posthog-rails

## 3.30.8

### Patch Changes

- Updated dependencies [6134f5a]
  - posthog-ruby@3.51.8

## 3.30.7

### Patch Changes

- Updated dependencies [6758db4]
  - posthog-ruby@3.51.7

## 3.30.6

### Patch Changes

- Updated dependencies [6cafa36]
  - posthog-ruby@3.51.6

## 3.30.5

### Patch Changes

- Updated dependencies [60ec148]
  - posthog-ruby@3.51.5

## 3.30.4

### Patch Changes

- Updated dependencies [24d9cb3]
  - posthog-ruby@3.51.4

## 3.30.3

### Patch Changes

- Updated dependencies [3b161f5]
  - posthog-ruby@3.51.3

## 3.30.2

### Patch Changes

- Updated dependencies [46a6907]
  - posthog-ruby@3.51.2

## 3.30.1

### Patch Changes

- Updated dependencies [4276db2]
  - posthog-ruby@3.51.1

## 3.30.0

### Minor Changes

- 76e3bd2: Send events still in the queue, for up to 5 seconds, when a Ruby process ends without calling `shutdown`. This also covers `exit`, SIGTERM and SIGINT. If PostHog can't be reached, a process with queued events can take up to 5 seconds longer to end. Call `shutdown` yourself to wait longer. `shutdown(timeout:)` now returns within its timeout instead of waiting up to one more second for the worker to stop.
  
  Set `test_mode: true` in your test suite. The exit flush runs after WebMock is turned off, so queued test events would otherwise be sent to PostHog.
  
  A forked child no longer sends events its parent queued before the fork, so they aren't sent twice. Call `flush` before `Process.daemon`, or before a fork when the parent then exits with `exit!`.
  
  Rails apps now wait at most 5 seconds in total for PostHog events when the process ends, however many clients they use. Before, an app that couldn't reach PostHog could hang for more than a minute. On a slow network, events not sent in that time are lost. Call `PostHog.flush` at the end of your script or job to wait for all of them.

### Patch Changes

- Updated dependencies [76e3bd2]
  - posthog-ruby@3.51.0

## 3.29.1

### Patch Changes

- Updated dependencies [a7f027e]
  - posthog-ruby@3.50.0

## 3.29.0

### Minor Changes

- 1c00ffa: `config.feature_flags_polling_interval` follows the new posthog-ruby rules. Values below 5, including negative values, are raised to 5 with a warning. `0` or an explicit `nil` disables automatic polling and logs a warning that definitions refresh only through `reload_feature_flags`, and leaving it unset keeps the 30-second default. The setter docs and the generated initializer describe these rules.
  
  Billing: with polling disabled, definitions refresh only when flag reads retry a failed initial load (backing off from 5 to 60 seconds) or when `reload_feature_flags` is called. Each retry and reload is a billed flag definitions request.
  
  **Breaking change:** `config.feature_flags_polling_interval = nil` used to mean the 30-second default and now disables polling. Leave the setting out, or set it to `30`, to keep the default.

### Patch Changes

- Updated dependencies [1c00ffa]
  - posthog-ruby@3.49.0

## 3.28.11

### Patch Changes

- Updated dependencies [eb96c13]
  - posthog-ruby@3.48.2

## 3.28.10

### Patch Changes

- Updated dependencies [808f87a]
  - posthog-ruby@3.48.1

## 3.28.9

### Patch Changes

- Updated dependencies [64eda07]
  - posthog-ruby@3.48.0

## 3.28.8

### Patch Changes

- Updated dependencies [70ada9a]
  - posthog-ruby@3.47.2

## 3.28.7

### Patch Changes

- Updated dependencies [38433ee]
  - posthog-ruby@3.47.1

## 3.28.6

### Patch Changes

- Updated dependencies [f15edd7]
  - posthog-ruby@3.47.0

## 3.28.5

### Patch Changes

- Updated dependencies [654fd24]
  - posthog-ruby@3.46.1

## 3.28.4

### Patch Changes

- Updated dependencies [b58b774]
  - posthog-ruby@3.46.0

## 3.28.3

### Patch Changes

- Updated dependencies [5f8deb1]
  - posthog-ruby@3.45.0

## 3.28.2

### Patch Changes

- Updated dependencies [05f8527]
- Updated dependencies [9ce7972]
  - posthog-ruby@3.44.0

## 3.28.1

### Patch Changes

- Updated dependencies [4965c2c]
  - posthog-ruby@3.43.1

## 3.28.0

### Minor Changes

- 548e33d: feat(error-tracking): add the `error_tracking: { release: }` option, which gives the release of captured exceptions as a name and version, such as a Git commit SHA, or as a PostHog release id. In Rails, set it with `config.error_tracking`. On `$exception` events, `POSTHOG_RELEASE_ID` is no longer added when the event already carries `$app_namespace` with `$app_version` or `$app_build`, or when the `error_tracking` release uses a name and version. Other events still get `POSTHOG_RELEASE_ID` as before.

### Patch Changes

- Updated dependencies [548e33d]
  - posthog-ruby@3.43.0

## 3.27.14

### Patch Changes

- Updated dependencies [adf6291]
- Updated dependencies [5c555c7]
  - posthog-ruby@3.42.0

## 3.27.13

### Patch Changes

- Updated dependencies [4de6ae3]
- Updated dependencies [4de6ae3]
- Updated dependencies [4de6ae3]
- Updated dependencies [4de6ae3]
- Updated dependencies [3d6193c]
  - posthog-ruby@3.41.0

## 3.27.12

### Patch Changes

- Updated dependencies [bdeb5a9]
- Updated dependencies [4afdc89]
  - posthog-ruby@3.40.0

## 3.27.11

### Patch Changes

- Updated dependencies [81dccb6]
  - posthog-ruby@3.39.0

## 3.27.10

### Patch Changes

- Updated dependencies [13468cb]
  - posthog-ruby@3.38.0

## 3.27.9

### Patch Changes

- Updated dependencies [8d096fb]
  - posthog-ruby@3.37.1

## 3.27.8

### Patch Changes

- 833051f: Allocate fewer objects on requests without PostHog tracing headers, by skipping Rack env keys that can't match a tracing header before normalizing them.

## 3.27.7

### Patch Changes

- Updated dependencies [4b319f5]
  - posthog-ruby@3.37.0

## 3.27.6

### Patch Changes

- Updated dependencies [3abe395]
- Updated dependencies [fbbe32c]
- Updated dependencies [2e4a46f]
  - posthog-ruby@3.36.0

## 3.27.5

### Patch Changes

- Updated dependencies [9532ddc]
  - posthog-ruby@3.35.5

## 3.27.4

### Patch Changes

- Updated dependencies [7351215]
- Updated dependencies [867628c]
  - posthog-ruby@3.35.4

## 3.27.3

### Patch Changes

- Updated dependencies [cc4ca9d]
  - posthog-ruby@3.35.3

## 3.27.2

### Patch Changes

- Updated dependencies [0586335]
  - posthog-ruby@3.35.2

## 3.27.1

### Patch Changes

- b0a7eab: `PostHog.evaluate_flags` is now defined on the Rails facade next to the other flag methods, instead of reaching the client only through `method_missing`. Use it in place of the deprecated `PostHog.is_feature_enabled` and `PostHog.get_feature_flag`.
- Updated dependencies [b0a7eab]
- Updated dependencies [b1135df]
  - posthog-ruby@3.35.1

## 3.27.0

### Minor Changes

- fa5f566: Require Ruby 3.2 or later. Ruby 3.0 and 3.1 are end-of-life and CI hasn't tested them. The changelog for 3.0.0 already listed Ruby 3.2 as the minimum, but the gemspec still allowed 3.0. Apps on Ruby 3.0 or 3.1 will keep resolving to the last posthog-rails release that allowed them.

### Patch Changes

- Updated dependencies [fa5f566]
  - posthog-ruby@3.35.0

## 3.26.7

### Patch Changes

- Updated dependencies [e8568ce]
  - posthog-ruby@3.34.4

## 3.26.6

### Patch Changes

- Updated dependencies [455e226]
  - posthog-ruby@3.34.3

## 3.26.5

### Patch Changes

- Updated dependencies [c5bedb3]
  - posthog-ruby@3.34.2

## 3.26.4

### Patch Changes

- Updated dependencies [26a4a18]
  - posthog-ruby@3.34.1

## 3.26.3

### Patch Changes

- Updated dependencies [b2551f0]
  - posthog-ruby@3.34.0

## 3.26.2

### Patch Changes

- Updated dependencies [20a9a33]
  - posthog-ruby@3.33.0

## 3.26.1

### Patch Changes

- Updated dependencies [1e29b54]
  - posthog-ruby@3.32.2

## 3.26.0

### Minor Changes

- 9262fee: Excluded exceptions now also match subclasses of a listed class and any exception whose cause chain contains one, for both `excluded_exceptions` and the built-in defaults. For example an error raised while rescuing `ActiveRecord::RecordNotFound` is no longer captured. ActiveJob captures now respect the exclusion list too.

## 3.25.0

### Minor Changes

- ec26ab8: Add an explicitly loaded Sidekiq integration with reporting policies for every failed attempt, terminal failure notifications, or dead-queue failures. The integration owns automatic job error reporting to prevent duplicate Rails and Active Job events. Requires Rails 7.1+ and Sidekiq 7.0.3+; older versions warn and keep existing reporting.

## 3.24.0

### Minor Changes

- ceb36ce: Add a private controller capture_exception helper with filtered request metadata, configured user identity, explicit argument precedence, and the existing exception capture pipeline. Manual reports work independently of automatic exception capture without initializing an unavailable client.
- 60ad7a7: Add opt-in `report_active_job_retries` reporting for Active Job retry failures, reusing job identity, filtered arguments, and core exception deduplication. The option defaults to false and requires `auto_instrument_active_job`. Retry reports support Rails 5.2 and honor exception exclusions across the serialized cause chain without changing terminal reporting.
- 6469130: Capture terminating Rails runner exceptions before SDK shutdown when automatic exception capture is enabled. Preserve exit status and error output, report deliberate nonzero exits as fatal runner failures, skip successful exits and signal termination, and respect exception exclusions and existing capture hooks without creating an uninitialized client. Retain the original Rails-reported error for inline conversions and preserve reporter identity and serialized context.

## 3.23.0

### Minor Changes

- 1ab206e: Add opt-in structured logs for controller, SQL, Active Job, and Action Mailer notifications through the existing logs pipeline. Notification records use allowlisted metadata, filtered parameter payloads, and the same severity threshold, scrubbing hook, rate cap, and context correlation as forwarded logs. Controller records reuse Rails' already-filtered parameters without rerunning custom filters. Job argument filtering preserves native Rails custom-filter key/value semantics, honors argument logging opt-outs, and omits mail delivery job arguments. Unsafe or oversized trees are redacted instead of exporting partial data. Empty parameter-filter lists redact keyed job payloads, and unencodable JSON payloads are redacted without dropping lifecycle records. Rescued Active Job enqueue errors are logged at error severity, and suppressed notification records skip parameter processing. Retry waits accept durations and are logged in seconds; error-bearing retry notifications report failed attempts at error severity even when retries remain.

## 3.22.0

### Minor Changes

- 419a8fe: Capture exceptions escaping Action Cable connection, channel lifecycle, and action boundaries when auto_capture_exceptions is enabled. Correlate events with isolated connection request context and include filtered channel details without attaching raw connection environments or authentication cookies.

### Patch Changes

- 071569a: Report Sidekiq retry failures using the original exception, preventing duplicate Active Job error events while honoring exclusions for both the wrapper and the original error.

## 3.21.0

### Minor Changes

- c08fd1b: Capture errors logged by ActionController::Live and ActionView streaming templates when automatic exception capture is enabled, preserving Rails logging and completion behavior and reusing existing filtering and duplicate prevention.

### Patch Changes

- 38a14da: Remove unstable numeric suffixes from Rails-generated template method names in exception frames when the name matches the template source path. Preserve filenames, line numbers, source context, frame classification, cause chains, and duplicate capture prevention.
- Updated dependencies [38a14da]
  - posthog-ruby@3.32.1

## 3.20.7

### Patch Changes

- Updated dependencies [d309582]
  - posthog-ruby@3.32.0

## 3.20.6

### Patch Changes

- Updated dependencies [3be40e8]
  - posthog-ruby@3.31.0

## 3.20.5

### Patch Changes

- Updated dependencies [eb7216a]
  - posthog-ruby@3.30.3

## 3.20.4

### Patch Changes

- 2cad6bc: Exclude client-only flag definitions from local evaluation warnings on API and shared-cache loads, while preserving local evaluation and warning again if their runtime changes back.
- Updated dependencies [2cad6bc]
  - posthog-ruby@3.30.2

## 3.20.3

### Patch Changes

- Updated dependencies [ff00d29]
  - posthog-ruby@3.30.1

## 3.20.2

### Patch Changes

- Updated dependencies [f71d774]
  - posthog-ruby@3.30.0

## 3.20.1

### Patch Changes

- Updated dependencies [aa3fcf9]
  - posthog-ruby@3.29.1

## 3.20.0

### Minor Changes

- 790d366: Carry session and person IDs from requests into Active Job execution when automatic job instrumentation is enabled.

### Patch Changes

- 3cf8079: Capture handled errors reported through `Rails.error` during web requests by replacing Rails-specific suppression with shared exception deduplication.
  
  For mutable exceptions, `capture_exception` now suppresses subsequent captures of the same exception object and its captured causes, including manual calls and calls through another client. The first successful capture wins; subsequent calls return `false` without merging context. Supply the required identity and context on the first report. Failed captures remain retryable.
  
  Remove `PostHog::Rails::IN_WEB_REQUEST_KEY` and the request-tracking and exception-marker helpers documented as private. Remove any application references to these integration internals.
- 85bbb40: Add an optional context span processor for application OpenTelemetry spans. Rails request context adds session and person IDs to the active recording request span and preserves explicit span attributes.
- Updated dependencies [f1aca86]
- Updated dependencies [4003bb2]
- Updated dependencies [306fcf3]
- Updated dependencies [3cf8079]
- Updated dependencies [85bbb40]
- Updated dependencies [790d366]
- Updated dependencies [7d6cbd6]
  - posthog-ruby@3.29.0

## 3.19.6

### Patch Changes

- Updated dependencies [1a2260c]
  - posthog-ruby@3.28.4

## 3.19.5

### Patch Changes

- 23134c3: Update the core SDK dependency so Rails events with numeric NaN or infinities serialize as JSON null instead of being lost.
- Updated dependencies [23134c3]
  - posthog-ruby@3.28.3

## 3.19.4

### Patch Changes

- 01f7d09: Fix local feature flag evaluation to stringify explicitly null properties as "null" instead of an empty string for contains, prefix, suffix, and regex operators (including their negations). Flag values or selected variants can change for explicitly null person or group properties; missing properties still allow remote evaluation fallback.
- Updated dependencies [01f7d09]
  - posthog-ruby@3.28.2

## 3.19.3

### Patch Changes

- Updated dependencies [5d3224e]
  - posthog-ruby@3.28.1

## 3.19.2

### Patch Changes

- Updated dependencies [1643b9d]
  - posthog-ruby@3.28.0

## 3.19.1

### Patch Changes

- Updated dependencies [6416934]
  - posthog-ruby@3.27.1

## 3.19.0

### Minor Changes

- f3eb5e3: Add `config.flag_definition_cache_provider` to the `PostHog.init` block so Rails apps can share feature flag definitions across processes via an external cache (for example Redis). The generated initializer now documents the option.

## 3.18.9

### Patch Changes

- Updated dependencies [bd2d976]
  - posthog-ruby@3.27.0

## 3.18.8

### Patch Changes

- 5adef1c: Fix feature flag and remote config response parsing with JSON 3, restoring remote flag evaluation and local definition loading.

## 3.18.7

### Patch Changes

- 2952fbf: Update the pinned `posthog-ruby` dependency from 3.23.7 to 3.26.2 to include the latest core SDK fixes and features.

## 3.18.6

### Patch Changes

- 6e2b0b0: Reset feature flag event deduplication when local flag definitions are refreshed or discarded, allowing the next flag access to emit a fresh event.

## 3.18.5

### Patch Changes

- e23b9f6: Attribute events and HTTP requests from the Rails integration to `posthog-rails` with the Rails integration version.

## 3.18.4

### Patch Changes

- 603bcbd: Align local `is_set` and `is_not_set` evaluation with partial property context.

## 3.18.3

### Patch Changes

- 0b0ee5d: Drop events when before_send callbacks raise exceptions.

## 3.18.2

### Patch Changes

- 18dba36: Normalize event timestamps to the equivalent UTC instant before serialization.

## 3.18.1

### Patch Changes

- a792b67: fix: stop capturing a second, context-free $exception for every unhandled web request exception. ActionDispatch::Executor reports to Rails.error after the response has unwound past CaptureExceptions, so ErrorSubscriber no longer saw it as a web request and re-captured it without $current_url, $request_path or $user_agent

## 3.18.0

### Minor Changes

- 13cb05b: feat: add optional `timeout:` argument to `Client#shutdown` and `Client#flush`, bounding how long they block waiting for the async queue to drain. Both methods now return a Boolean: `true` if everything pending was sent, `false` if the timeout elapsed first (for `shutdown`, events still queued at expiry are not sent). After this timeout, `shutdown` may wait up to one additional second for worker and transport cleanup, which may continue after it returns. Omitting the argument preserves the previous wait-indefinitely behavior. In sync mode the argument is accepted and ignored, returning `true`.

  Compatibility note: no-argument calls retain their previous flushing behavior, but their return value changes from `nil` to `true`. Callers that relied on the previous falsey return value may need updating.

## 3.17.1

### Patch Changes

- 5bdf777: fix: also send the request user agent as $raw_user_agent, the standardized property PostHog's server-side classification reads

## 3.17.0

### Minor Changes

- 5c21f66: Add `secret_key` config option and deprecate `personal_api_key`.

  `secret_key` is the new canonical credential for local feature flag evaluation and remote config. It accepts either a Personal API Key (`phx_...`) or a Project Secret API Key (`phs_...`). `personal_api_key` still works as a deprecated alias; when both are supplied, `secret_key` wins.

## 3.16.1

### Patch Changes

- 737acbc: Avoid double-capturing ActiveJob exceptions through the Rails error subscriber.

## 3.16.0

### Minor Changes

- 814c495: Improve error tracking capture signals:

  - `capture_exception` now walks the full `exception.cause` chain (outermost-first, cycle-safe, capped at 50) instead of reporting only the outermost exception; chained causes are tagged with a `chained` mechanism and parent linkage.
  - Exception mechanisms now reflect the capture source: manual captures stay `generic`/`handled: true`, while the Rails middleware, `Rails.error` subscriber, and ActiveJob integrations tag captures as `rails`/`rails_error_reporter`/`active_job` with the correct `handled` flag. `capture_exception` accepts a `mechanism:` keyword.

## 3.15.2

### Patch Changes

- fcc6205: Stop duplicating `distinct_id` inside `/flags` person properties.

## 3.15.1

### Patch Changes

- 1376f19: Retry remote feature flag requests after transient 502 and 504 responses.

## 3.15.0

### Minor Changes

- ffc872d: Enable gzip compression for batch uploads by default.

## 3.14.4

### Patch Changes

- 639d493: Retry feature flag requests on transient network errors (timeouts, connection resets) with backoff, so a one-off blip no longer surfaces a hard error to the caller. The retry count is configurable via the `feature_flag_request_max_retries` option (defaults to 1, set to 0 to opt out).

## 3.14.3

### Patch Changes

- 9300bdf: Stamp `telemetry.sdk.name = "posthog-ruby"` on forwarded logs so PostHog can attribute log volume to the Ruby SDK. Previously these records carried the OpenTelemetry SDK default (`opentelemetry`), so they could not be split out per-SDK the way the mobile SDKs are.

## 3.14.2

### Patch Changes

- 45996be: Clear the feature flag call dedupe cache on shutdown.

## 3.14.1

### Patch Changes

- 8008d60: Test separate package release workflow.

> Historical entries before the changelog split are copied from the shared repository changelog and may include changes that primarily affected `posthog-ruby`. New entries are package-specific.

## 3.14.0

### Minor Changes

- 6a39951: Add configurable flush interval for async event batching.

## 3.13.1

### Patch Changes

- 2f66b28: Handle missing Rails middleware insertion targets with safe fallbacks.

## 3.13.0

### Minor Changes

- 42cc569: Add Rails current user resolver configuration for exception capture.

## 3.12.3

### Patch Changes

- 256e276: Fix Rails initializer load order so `PostHog.init` is available when `posthog-rails` is required.
- 12c09b2: Make flush and shutdown safe for test mode clients with queued events.

## 3.12.2

### Patch Changes

- c051002: Stop sending ignored top-level batch metadata fields and always send event UUIDs, normalizing deprecated message IDs when valid.

## 3.12.1

### Patch Changes

- ae9bca8: Harden async worker, shutdown, queue, and feature flag cache behavior for threaded Ruby and Rails apps.

## 3.12.0

### Minor Changes

- cb50bfb: Add opt-in PostHog Logs support to posthog-rails: set `config.logs_enabled = true` to forward `Rails.logger` output to PostHog Logs over OpenTelemetry (OTLP), automatically correlated with the request's PostHog distinct ID and session ID (and active trace/span when OpenTelemetry tracing is present). Includes a configurable severity filter (`logs_level`), a rate cap (`logs_max_records_per_minute`, default 6,000/min), and a `logs_before_send` callback for scrubbing or dropping records. Relies on the optional OpenTelemetry gems; when they are absent the feature warns once and no-ops.

## 3.11.1

### Patch Changes

- babcd86: Send the canonical `posthog-ruby/<version>` User-Agent on feature flag API requests.

## 3.11.0

### Minor Changes

- 75d279c: Support the `early_exit` option in local feature flag evaluation. When a flag's `filters.early_exit` is `true`, evaluation stops and returns a definitive disabled result as soon as a condition group's property filters match (or it has none) but the rollout percentage excludes the user, instead of falling through to later condition groups. This mirrors the server-side evaluation engine (and posthog-node / posthog-python). Property-mismatch groups still fall through as before, and behavior is unchanged when `early_exit` is unset or `false`.

## 3.10.0

### Minor Changes

- fccb4af: Add a configurable `$is_server` event property (default `true`) so PostHog can identify server-side events. Set `is_server: false` when using posthog-ruby as a client/CLI so the device OS is attributed normally.

## 3.9.5

### Patch Changes

- 798a43b: posthog-rails: exclude `ActionDispatch::Http::MimeNegotiation::InvalidType` from captured exceptions by default. It is raised on malformed `Accept`/`Content-Type` headers (almost always scanner traffic) and mapped to a 406 by Rails, so it is noise rather than an app error.

## 3.9.4

### Patch Changes

- 80e2c13: No-op when the SDK is disabled or the Rails facade is used before initialization.

## 3.9.3

### Patch Changes

- 999bd1c: Initialize disabled no-op clients instead of raising or sending requests when the API key is missing or blank.

## 3.9.2

### Patch Changes

- 669a361: Include group context in the `$feature_flag_called` dedupe key so group-scoped flags fire a separate event for each group a user is evaluated under, instead of being dedup-ed against the first group context the same `(distinct_id, flag, response)` was seen under.

## 3.9.1

### Patch Changes

- d3ecc20: Reject semver values with leading zeros (e.g. `1.07.3`, `01.02.03`) during local feature flag evaluation, per semver 2.0.0 §2. Both override values and flag values are validated; invalid inputs raise `InconclusiveMatchError` so the condition does not match.

## 3.9.0

### Minor Changes

- e3ae2b4: Add internal request context support for Rails so request metadata is applied to captures and exception events during a request, with optional PostHog tracing header support for request-scoped identity/session context. Captures without an explicit distinct_id now use request context when available, otherwise they are sent as personless events with a generated UUID.

## 3.8.1

### Patch Changes

- 4b3c2a8: Accept symbol feature flag keys in flag APIs.

## 3.8.0

### Minor Changes

- fe7e453: feat(flags): support mixed targeting in local evaluation

## 3.7.0

### Minor Changes

- 1ad4f2b: Add `evaluate_flags(distinct_id, …)` returning a `FeatureFlagEvaluations` snapshot, and a `flags:` option on `capture` so a single `/flags` call can power both flag branching and event enrichment per request.

  ```ruby
  snapshot = posthog.evaluate_flags("user-1", flag_keys: ["checkout-redesign"])
  posthog.capture(distinct_id: "user-1", event: "checkout_started", flags: snapshot) if snapshot.enabled?("checkout-redesign")
  ```

  The snapshot exposes `enabled?`, `get_flag`, `get_flag_payload`, plus `only_accessed` / `only([keys])` filter helpers. `flag_keys:` scopes the underlying `/flags` request itself. `enabled?` and `get_flag` fire `$feature_flag_called` events with full metadata (`$feature_flag_id`, `$feature_flag_version`, `$feature_flag_reason`, `$feature_flag_request_id`), deduped through the existing per-distinct_id cache. `get_flag_payload` does not record access or fire an event.

  Deprecates `is_feature_enabled`, `get_feature_flag`, `get_feature_flag_result`, `get_feature_flag_payload`, and `capture(send_feature_flags:)`. They continue to work unchanged but now emit a one-time deprecation warning per method pointing at `evaluate_flags()`. Removal is planned for the next major version.

## 3.6.5

### Patch Changes

- 5546e4d: Trim whitespace from `api_key`, `personal_api_key`, and `host` config values, and default `host` to `https://us.i.posthog.com`.

## 3.6.4

### Patch Changes

- 8f9cf78: Trigger another patch release to verify the Ruby release workflow.

## 3.6.3

### Patch Changes

- d83df86: Simplify Ruby release token usage to retry the automated release flow.

## 3.6.2

### Patch Changes

- f69d97a: Switch the Ruby SDK to automated Changesets-based releases.
  - Multiple instances can cause dropped events and inconsistent behavior
  - Use `disable_singleton_warning: true` when intentionally creating multiple clients (e.g., for different projects)
  - Documentation updated with singleton best practices

## 3.5.5 - 2026-03-04

1. feat: Add semver comparison operators for local feature flag evaluation ([#107](https://github.com/PostHog/posthog-ruby/pull/107))
   - Supports `semver_eq`, `semver_neq`, `semver_gt`, `semver_gte`, `semver_lt`, `semver_lte` for direct comparisons
   - Supports `semver_tilde`, `semver_caret`, `semver_wildcard` for range matching
   - Handles v-prefix, pre-release suffixes, partial versions, and whitespace

## 3.5.4 - 2026-02-15

1. fix: Move Rails generator template to `lib/generators/posthog/templates/` to ensure it's included in the gem package ([#103](https://github.com/PostHog/posthog-ruby/issues/103))

## 3.5.3 - 2026-02-08

1. fix: Fix Railtie middleware insertion crashing on Rails initialization — changed `insert_middleware_after` from a class method to an instance method (matching how Rails executes initializer blocks via `instance_exec`), and removed the unsupported `include?` query on `MiddlewareStackProxy` ([#97](https://github.com/PostHog/posthog-ruby/issues/97))
2. fix: Prevent sending empty batches and handle non-JSON response bodies gracefully in transport layer ([#87](https://github.com/PostHog/posthog-ruby/issues/87))
3. fix: Use `$current_url` property (instead of `$request_url`) so exception URLs appear correctly in the PostHog UI
4. fix: Only include source context lines for in-app exception frames, avoiding unnecessary reads of gem source files ([#88](https://github.com/PostHog/posthog-ruby/issues/88))

## 3.5.2 - 2026-02-06

1. fix: Filter out failed flag evaluations to prevent cached values from being overwritten during transient server errors ([#96](https://github.com/PostHog/posthog-ruby/pull/96))

## 3.5.1 - 2026-02-06

1. Fix `posthog-rails` deployment

## 3.5.0 - 2026-02-05

1. feat: Add posthog-rails gem for automatic Rails exception tracking
   - Automatic capture of unhandled exceptions via Rails middleware
   - Automatic capture of rescued exceptions (configurable)
   - Automatic instrumentation of ActiveJob failures
   - Integration with Rails 7.0+ error reporter
   - Configurable exception exclusion list
   - User context capture from controllers

## 3.4.0 - 2025-12-04

1. feat: Add ETag support for feature flag definitions polling ([#84](https://github.com/PostHog/posthog-ruby/pull/84))

## 3.3.3 - 2025-10-22

1. fix: fallback to API for multi-condition flags with static cohorts ([#80](https://github.com/PostHog/posthog-ruby/pull/80))

## 3.3.2 - 2025-09-26

1. fix: don't sort condition sets with variant overrides to top ([#78](https://github.com/PostHog/posthog-ruby/pull/78))

## 3.3.1 - 2025-09-26

Not used

## 3.3.0 - 2025-09-23

1. feat: add exception capture ([#77](https://github.com/PostHog/posthog-ruby/pull/77))

## 3.2.0 - 2025-08-26

1. feat: Add support for local evaluation of flags that depend on other flags ([#75](https://github.com/PostHog/posthog-ruby/pull/75))

## 3.1.2 - 2025-08-26

1. fix: Add cohort evaluation support for local feature flag evaluation ([#74](https://github.com/PostHog/posthog-ruby/pull/74))

## 3.1.1 - 2025-08-06

1. fix: Pass project API key in `remote_config` requests ([#72](https://github.com/PostHog/posthog-ruby/pull/72))

## 3.1.0 - 2025-08-06

1. feat: make the `send_feature_flags` parameter more declarative and ergonomic

## 3.0.1 - 2025-05-20

1. fix: was warning on absent UUID when capturing ([#67](https://github.com/PostHog/posthog-ruby/pull/67))

## 3.0.0 - 2025-05-20

1. Drops support for Ruby 2.x ([#63](https://github.com/PostHog/posthog-ruby/pull/63))

Version 3.0 of the Ruby SDK drops support for Ruby 2.x. The minimum supported version is now Ruby 3.2.

In previous version `FeatureFlags` was added as a top-level class and was causing conflicts for other folk's applications.

In this change we have properly namespaced all classes within a `PostHog` module. See [#60](https://github.com/PostHog/posthog-ruby/issues/60)

## 2.11.0 – 2025-05-20

1. feat: add before_send function ([#64](https://github.com/PostHog/posthog-ruby/pull/64))

## 2.10.0 – 2025-05-20

1. chore: fix all rubocop errors ([#61](https://github.com/PostHog/posthog-ruby/pull/61))
2. fix: add UUID capture option to capture ([#58](https://github.com/PostHog/posthog-ruby/pull/58))

## 2.9.0 – 2025-04-30

1. Use new `/flags` service to power feature flag evaluation.

## 2.8.1 – 2025-04-18

1. Fix `condition_index` can be null in `/decide` requests

## 2.8.0 – 2025-04-07

1. Add more information to `$feature_flag_called` events for `/decide` requests such as flag id, version, reason, and the request id.

## 2.7.2 – 2025-03-14

1. Fix invocation of shell by ` character

## 2.7.0 – 2025-02-26

1. Add support for quota-limited feature flags

## 2.6.0 - 2025-02-13

1. Add method for fetching decrypted remote config flag payload

## 2.5.1 - 2024-12-19

1. Adds a new, optional `distinct_id` parameter to group identify calls which allows specifying the Distinct ID for the event.

## 2.5.0 - 2024-03-15

1. Adds a new `feature_flag_request_timeout_seconds` timeout parameter for feature flags which defaults to 3 seconds, updated from the default 10s for all other API calls.

## 2.4.3 - 2024-02-29

1. Fix memory leak in PostHog::Client.new

## 2.4.2 - 2024-01-26

1. Remove new relative date operators, combine into regular date operators

# 2.4.1 - 2024-01-09

1. Add default properties for feature flags local evaluation, to target flags by distinct id & group keys.

# 2.4.0 - 2024-01-09

1. Numeric property handling for feature flags now does the expected: When passed in a number, we do a numeric comparison. When passed in a string, we do a string comparison. Previously, we always did a string comparison.
2. Add support for relative date operators for local evaluation.

# 2.3.1 - 2023-08-14

1. Update option doc string to show personal API Key as an option

# 2.3.0 - 2023-02-15

1. Add support for feature flag payloads

# 2.2.0 - 2023-02-08

1. Remove concurrent gem dependency version limitation

# 2.1.0 - 2022-11-14

1. Add support for datetime operators for local feature flag evaluation
2. Add support for variant overrides for local feature flag evaluation

# 2.0.0 - 2022-08-12

Breaking changes:

1. Minimum PostHog version requirement: 1.38
2. Regular feature flag evaluation (i.e. by requesting from your PostHog servers) doesn't require a personal API key.
3. `Client` initialisation doesn't take the `api_host` parameter anymore. Instead, it takes the `host` parameter, which needs to be fully qualified. For example: `https://api.posthog.com` is valid, while `api.posthog.com` is not valid.
4. The log level by default is set to WARN. You can change it to DEBUG if you want to debug the client by running `client.logger.level = Logger::DEBUG`, where client is your initialized `PostHog::Client` instance.
5. Default polling interval for feature flags is now set at 30 seconds. If you don't want local evaluation, don't set a personal API key in the library.
6. Feature flag defaults are no more. Now, if a flag fails to compute for whatever reason, it will return `nil`. Otherwise, it returns either true or false. In case of `get_feature_flag`, it may also return a string variant value.

New Changes:

1. You can now evaluate feature flags locally (i.e. without sending a request to your PostHog servers) by setting a personal API key, and passing in groups and person properties to `is_feature_enabled` and `get_feature_flag` calls.
2. Introduces a `get_all_flags` method that returns all feature flags. This is useful for when you want to seed your frontend with some initial flags, given a user ID.

# 1.3.0 - 2022-06-24

- Add support for running the client in "No-op" mode for testing (https://github.com/PostHog/posthog-ruby/pull/15)

# 1.2.4 - 2022-05-30

- Fix `create_alias` call (https://github.com/PostHog/posthog-ruby/pull/14)

# 1.2.3 - 2022-01-18

- Fix `present?` call (https://github.com/PostHog/posthog-ruby/pull/12)

# 1.2.2 - 2021-11-22

- Add ability to disable SSL verification by passing `skip_ssl_verification` (https://github.com/PostHog/posthog-ruby/pull/11)

# 1.2.1 - 2021-11-19

- Add concurrent-ruby gem dependency (fixes #8)

# 1.1.0 - 2020-12-15

- Change default domain from `t.posthog.com` to `app.posthog.com`
