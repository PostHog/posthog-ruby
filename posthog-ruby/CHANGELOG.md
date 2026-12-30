# posthog-ruby

## 3.51.8

### Patch Changes

- 6134f5a: `PostHog::MCP` keeps a minted `conversation_id` on a tool result whose text holds invalid UTF-8 bytes, appending it as a separate block, and no longer runs its comment scan over a JSON object without a `/`, so a host's tight `Regexp.timeout` cannot drop the handle on a large result.

## 3.51.7

### Patch Changes

- 6758db4: Prevent stale connection identities from leaking into MCP custom events after an account switch under a conversation handle, while preserving identified single-client captures.

## 3.51.6

### Patch Changes

- 6cafa36: Declare `base64` and `logger` as dependencies. Without them in the app's own bundle, `require 'posthog/mcp'` failed on Ruby 3.4, and `require 'posthog'` failed on Ruby 4.0.

## 3.51.5

### Patch Changes

- 60ec148: `PostHog::MCP` now adds a minted `conversation_id` to a tool result that is exactly one text block holding a JSON object, as a key spliced into that object, instead of appending a separate block. Clients that read only one text block of a result, such as Gemini, saw only the appended block and lost the tool's output on the first call of a conversation. Every other result, including an object with its own top-level `conversation_id`, still gets the separate block. `$mcp_response` now records the result the tool returned, without the handle.

## 3.51.4

### Patch Changes

- 24d9cb3: MCP analytics now redacts credentials in URLs (the user info and fields such as `token` or `sig`) in tool responses, parameters, error messages, stack-frame source lines and intents.

## 3.51.3

### Patch Changes

- 3b161f5: Align local feature-flag `semver_*` evaluation with the flags service and `sdk-specs`. Values starting with `-` or `+` (such as `-1`, `-beta`, or `+`) no longer raise `NoMethodError`, invalid property versions return `false` locally without falling back to `/flags`, invalid filter definitions remain inconclusive (`unsupported_definition`), leading zeros on ASCII numeric core components are normalized (`3.08` -> `3.8.0`), and pre-release, build metadata, and wildcard/range matching follow the flags service rules; legacy local-only cases (uppercase `V` prefixes, whitespace before `v`, 4-part versions, major-only `~X` ranges now padded to `~X.0.0`, and pre-release/build suffixes no longer stripped for equality) now match `/flags`.

## 3.51.2

### Patch Changes

- 46a6907: `PostHog::MCP` files a custom event captured during a `get_more_tools` call, such as one from an `around_request` hook, in the same session as the call's `$mcp_missing_capability` report. Since `get_more_tools` started taking conversation handles, the report moved to the handle's session while such an event stayed in the connection's session.

## 3.51.1

### Patch Changes

- 4276db2: A `flag_definition_cache_provider` read error or malformed cache data no longer triggers a direct flag definitions request when definitions are already loaded; the SDK logs the error and keeps the loaded definitions. The empty-cache fallback fetch now runs only until definitions first load, so a project with zero flags no longer requests definitions on every poll. A client without a `secret_key` no longer logs a `secret_key` warning on a cache miss or read error.
  
  The SDK now waits up to 10 seconds for each `flag_definition_cache_provider` call, including `shutdown`, and calls the provider one method at a time. A call that times out is logged and treated as an error: a fetch decision falls back to fetching from PostHog, a read counts as a cache miss and keeps loaded definitions, and a store keeps the fetched definitions in memory. A call that overlaps one still within its limit, such as a manual reload during a poll, waits for it. While a timed-out call is still running, later calls are skipped, and a forked child doesn't inherit that state, and if that call is still running 10 seconds into shutdown, provider `shutdown` runs once that call returns, unless the process exits first. Once shutdown starts, an in-flight reload or poll no longer calls the provider or requests flag definitions. A hung cache backend can no longer block client construction, polling, reloads, or `Client#shutdown(timeout:)`. Provider `shutdown` now runs alongside event and email delivery, and `Client#shutdown(timeout:)` waits for all of them against the same `timeout` instead of giving event delivery a fresh one, so a hung cache backend neither doubles the shutdown time nor delays event delivery.
  
  Every `flag_definition_cache_provider` error, including ones outside `StandardError` such as `NotImplementedError`, `SystemExit`, `Interrupt`, `NoMemoryError` or `SystemStackError`, is now logged and handled like any other provider error instead of escaping from `Client.new`, polling, `reload_feature_flags`, or `Client#shutdown`, which now still flushes queued events. An error raised after the SDK stopped waiting for the call, including when the caller was interrupted, is logged too, and a log failure can no longer escape `Client#shutdown`. Signals sent to the process still reach the application.

## 3.51.0

### Minor Changes

- 76e3bd2: Send events still in the queue, for up to 5 seconds, when a Ruby process ends without calling `shutdown`. This also covers `exit`, SIGTERM and SIGINT. If PostHog can't be reached, a process with queued events can take up to 5 seconds longer to end. Call `shutdown` yourself to wait longer. `shutdown(timeout:)` now returns within its timeout instead of waiting up to one more second for the worker to stop.
  
  Set `test_mode: true` in your test suite. The exit flush runs after WebMock is turned off, so queued test events would otherwise be sent to PostHog.
  
  A forked child no longer sends events its parent queued before the fork, so they aren't sent twice. Call `flush` before `Process.daemon`, or before a fork when the parent then exits with `exit!`.
  
  Rails apps now wait at most 5 seconds in total for PostHog events when the process ends, however many clients they use. Before, an app that couldn't reach PostHog could hang for more than a minute. On a slow network, events not sent in that time are lost. Call `PostHog.flush` at the end of your script or job to wait for all of them.

## 3.50.0

### Minor Changes

- a7f027e: Every event `PostHog::MCP::Client` sends now carries a `$session_id`: the `session_id` you pass, or else a fresh one of its own, which also becomes the anonymous `distinct_id` in place of `"anonymous"`. `capture_tool_call` takes `client_name:`, sends it as `$mcp_client_name`, and groups a call by the conversation id that a recognized client puts in `request_meta:`, such as ChatGPT's `openai/session`. `capture_missing_capability` no longer sends the `parameters:` it is given as `$mcp_parameters`.

## 3.49.0

### Minor Changes

- 1c00ffa: `feature_flags_polling_interval` now has a 5-second minimum: a lower value, including a negative one, is raised to 5 with a warning. `0` or an explicit `nil` disables automatic flag definition polling. The initial load still happens, and `reload_feature_flags` still refreshes the definitions. Disabling polling logs a warning that definitions refresh only through `reload_feature_flags`. If the initial load fails, flag reads retry it no sooner than 5 seconds after the last failed attempt, with the wait doubling up to 60 seconds, until a load succeeds; `reload_feature_flags` is not limited by this wait. A quota-limited (402) response counts as a failed load, and `get_all_flags` takes part in these retries. After a later successful load, `get_all_flags` evaluates flags again instead of returning `{}`. A worker forked while a load is in flight can still retry. With `feature_flags_async_load: true`, these retries run in the background, so the read that starts one does not wait for it. Omitting the option keeps the 30-second default, as does `false`. A numeric string such as `'30'` is converted to a number, and a non-numeric string falls back to the 30-second default with a warning.
  
  Billing: because an explicit `nil` now disables polling, definitions refresh only through these retries or `reload_feature_flags`. Each retry and reload is a billed flag definitions request.
  
  **Breaking changes:**
  
  - `feature_flags_polling_interval: nil` used to mean the 30-second default. An explicit `nil` now disables polling. To keep the default, leave the option out or set it to `30`. In posthog-rails, `config.feature_flags_polling_interval = nil` now disables polling too.
  - `feature_flags_polling_interval: 0`, or a negative value, used to raise an `ArgumentError` when local evaluation started. `0` now disables polling, and a negative value is raised to 5 seconds.
  - A value between 0 and 5 seconds used to poll at that rate. It now polls every 5 seconds and logs a warning.

## 3.48.2

### Patch Changes

- eb96c13: Stop `flush` after two failed uploads in a row, so an `on_error` callback that captures events can't keep it running. `flush` and `shutdown` now return `false` if any upload failed.

## 3.48.1

### Patch Changes

- 808f87a: `PostHog::MCP` attributes each request to the identity its `identify` callback resolves for that request. A session's cached properties and groups now carry over only to the same `distinct_id`, and a request whose `identify` returns nil or raises stays anonymous instead of inheriting the session's earlier identity. Before, a second account that echoed the first account's conversation handle got the first account's `$set` properties, or was attributed to the first account outright.

## 3.48.0

### Minor Changes

- 64eda07: `PostHog::MCP`'s `get_more_tools` virtual tool now follows the conversation handle like any tool: it advertises `conversation_id`, files a report under a handle the agent echoes, and mints and returns one when nothing else groups the call. `$mcp_missing_capability` no longer carries `$mcp_parameters`; the report is already its `$mcp_intent`.

## 3.47.2

### Patch Changes

- 70ada9a: `PostHog::MCP` keeps `$mcp_client_capabilities` on an oversized `$mcp_input_required` event, or on a retry `$mcp_tool_call` event carrying `$mcp_input_responses`, when cutting the round's request keys and methods to 32 characters makes it fit. The capabilities are dropped, still whole, only when the event does not fit even then, as the spec orders. A method name is never cut below 32 characters to keep them.

## 3.47.1

### Patch Changes

- 38433ee: fix(identify): stop copying person properties onto the `$identify` event's `properties`. They are still set on the person profile through `$set`, but the event properties now carry only the SDK metadata, like `$groupidentify` keeps group traits inside `$group_set`. If you filter `$identify` events on these properties in insights, filter on person properties instead.

## 3.47.0

### Minor Changes

- f15edd7: `PostHog::MCP` records the optional capabilities a request declares as `$mcp_client_capabilities`.
  
  - The value is a sorted array of up to 32 tokens built from the keys of the request's `_meta["io.modelcontextprotocol/clientCapabilities"]`, such as `["elicitation", "elicitation.form", "sampling"]`. It is never built from the values.
  - A request that declares an empty object sends `[]`. A request without the key, or with a value that is not an object, sends no property.
  - Every event of a client request carries it, `$exception` never does, and parameter capture does not affect it.
  - Custom dispatchers pass the request's `_meta` to any `PostHog::MCP::Client` capture method as `request_meta:`.

## 3.46.1

### Patch Changes

- 654fd24: `PostHog::MCP.instrument` now logs a warning when the installed `mcp` gem is older than the supported minimum (1.4). Instrumentation still proceeds.

## 3.46.0

### Minor Changes

- b58b774: feat(mcp): add `capture_parameters`, `capture_responses` and `capture_error_messages` to `PostHog::MCP::Options` (and `capture_error_messages` to `PostHog::MCP::Client`); all default to `true`, and a payload that is off is not built.

## 3.45.0

### Minor Changes

- 5f8deb1: `PostHog::MCP` records a tool that asks the user for input as `$mcp_input_required`, not as a `$mcp_tool_call`. Tools that ask the user show fewer tool calls, because the question no longer counts as one.
  
  - The question is `$mcp_input_requests`. Personal data in its `message` is masked, and pre-filled form values are dropped. A request that is not a question to the user, such as sampling, keeps only its `method`.
  - The retry carries `$mcp_input_responses`, with only `accept`, `decline` or `cancel`. What the user typed and `requestState` are never sent, and `$mcp_parameters` no longer holds them.
  - A client on an earlier revision cannot get the question. If the `mcp` gem cannot ask it another way, the call fails with `$mcp_error_type: "input_required"`.
  - Custom dispatchers use `PostHog::MCP.input_requests`, `capture_input_required` and `capture_tool_call(input_responses:)`. A question passed to `capture_tool_call` logs one warning and sends nothing.

## 3.44.0

### Minor Changes

- 05f8527: Send the same transactional email to many recipients with `emails.batch`, one email each, from a template made in PostHog with `template_data` per recipient, or from content your code rendered. The client sends at most 100 recipients in one request, refusing more before anything is sent, and returns a result per recipient in order: `queued`, `failed` or `unconfirmed`. Each recipient has its own `idempotency_key`, given or made by the client, so the client's own retries never send an email twice. To rerun a batch that was cut off, pass the keys you stored: a rerun with the same keys within 24 hours replays the emails that went out. A request that fails as a whole raises `EmailBatchError` with every recipient's result, such as a 413 `content_too_large` when PostHog finds the batch too large to take at once, with PostHog's fix to split it into smaller batches, or, for a batch of one recipient, the advice to make the email smaller. A recipient that any attempt may have queued stays `unconfirmed`, also when a retry is refused, and its message says PostHog didn't confirm it and it may still go out. A failed batch never calls the logger, and a logger that raises while logging an accepted batch's warnings doesn't lose its results.
- 9ce7972: Schedule a transactional email with `scheduled_at` on `emails.send`, at most 7 days ahead, on PostHog Cloud. The result's `status` is `scheduled` with the confirmed `scheduled_at`, or `queued` when the time had passed. `emails.get` reads `scheduled` until the email goes out. The client rounds a finer time up to the next millisecond and refuses a time without an offset. It refuses to schedule on any host other than PostHog Cloud US or EU, and raises `schedule_not_confirmed` with `EmailError#message_id` when PostHog accepts the email without confirming its time, also when PostHog would send now an email due more than a minute ahead. That error carries the reply's warnings on the new `EmailError#warnings`, and the client logs warnings only for a send that succeeds. `SendResult` gains a `scheduled_at` member, so a `SendResult` marshaled by an earlier version, such as one in a Rails cache, doesn't load in this version, and one marshaled by this version doesn't load in an earlier one. The new member also changes code that takes `SendResult` apart by position: a pattern match on three elements, such as `in [id, replayed, warnings]`, no longer matches, and `to_h` and `to_a` gain `scheduled_at`. A hash pattern such as `in { id: }` still matches.

## 3.43.1

### Patch Changes

- 4965c2c: Percent-encode the flag key in `get_remote_config_payload` so it stays one URL path segment. An empty, `.` or `..` flag key is logged and returns `nil` without sending a request.

## 3.43.0

### Minor Changes

- 548e33d: feat(error-tracking): add the `error_tracking: { release: }` option, which gives the release of captured exceptions as a name and version, such as a Git commit SHA, or as a PostHog release id. In Rails, set it with `config.error_tracking`. On `$exception` events, `POSTHOG_RELEASE_ID` is no longer added when the event already carries `$app_namespace` with `$app_version` or `$app_build`, or when the `error_tracking` release uses a name and version. Other events still get `POSTHOG_RELEASE_ID` as before.

## 3.42.0

### Minor Changes

- adf6291: feat(emails): a code send takes `headers`, email headers PostHog puts on the email, and `tags`, names and values PostHog adds to the email's events

### Patch Changes

- 5c555c7: Local flag evaluation now reads each property filter from the properties of its own type, as `/flags` does. A `type: "person"` filter in a condition aggregated on a group reads the person properties and the person known-absent keys instead of the group's. A `group` filter whose `group_type_index` names another group type reads that group type's properties and known-absent keys. Without a key for that group type, the supplied properties for it count as complete, and an unmapped index resolves without context and doesn't match with it. A `group` filter without `group_type_index` in a person condition is now unresolved with `unsupported_definition` and falls back to `/flags`. Group properties passed without a group key are kept for local evaluation and sent to `/flags`. A filter without a `type` still reads the condition's properties.

## 3.41.0

### Minor Changes

- 4de6ae3: Add `person_property_keys_known_absent:` and `group_property_keys_known_absent:` to flag evaluation methods and `SendFeatureFlagsOptions`. A listed key is treated as absent during local evaluation, even when a value for it is passed, so `is_not_set` and the negated operators match and other operators the SDK evaluates locally don't, without a remote request. An operator the SDK can't evaluate locally, or a missing condition value on an operator that needs one, still falls back to `/flags`. A listed `$feature_enrollment/<flag key>` means not enrolled, so the flag's release conditions decide it. Fallback `/flags` requests carry the same keys. Each list allows at most 1000 keys, per group type for groups. A longer list raises `ArgumentError`, except on `capture(send_feature_flags:)`, which logs a warning and captures the event without flags.

### Patch Changes

- 4de6ae3: Local evaluation now evaluates a flag dependency like a standalone flag, with its own aggregation, properties and bucketing identifier. A group-aggregated dependency reads its group's properties, and its conditions on a group that isn't passed are skipped, matching `/flags`.
- 4de6ae3: Local flag evaluation now skips a group condition without a usable group key one condition at a time, as the server does. A group flag with a person condition (`aggregation_group_type_index: null`) is no longer `false` without the group key: the person condition still decides, also when the flag is a dependency. A group flag with a holdout that excludes anyone and no usable group key is now unresolved with `missing_context` and falls back to `/flags`.
- 4de6ae3: Treat an empty, `nil`, boolean, array, hash, or non-finite number group key as no group key during local flag evaluation, as the server does. A condition aggregated on that group type is skipped, and a flag whose conditions are all skipped resolves to `false` locally instead of bucketing on the key's string form. A non-empty Symbol group key stays usable.
- 3d6193c: Feature flag payloads that aren't valid JSON now read as no payload instead of being returned as a raw string. `evaluate_flags(...).get_flag_payload`, `get_feature_flag_result(...).payload` and the deprecated `get_feature_flag_payload` return `nil` and log a warning when a flag's stored payload can't be parsed, including empty and whitespace-only payloads. The flag's value and other flags' payloads are unaffected.

## 3.40.0

### Minor Changes

- 4afdc89: Local feature flag evaluation supports flags that bucket on device id. Pass `device_id:` to `evaluate_flags` and the other flag methods, or set the `$device_id` person property. Person conditions of these flags hash the device id, and so does the holdout of a person-level flag; group conditions and a group flag's holdout keep the group key. Without a device id, every person condition of such a flag whose filters match is inconclusive, whatever its rollout or variants, and so is a person-level holdout above 0%. The flag falls back to `/flags` (or is reported as `missing_context` in local-only evaluation) instead of bucketing on the distinct id; a later group condition can still decide it. An explicit `device_id:` is sent to `/flags` as `device_id`.

### Patch Changes

- bdeb5a9: Fix local evaluation of flag dependencies that hit the dependency depth limit or evaluation budget. A dependency's fallback value computed while the limit cut off part of its chain is now reused only at the same depth, never deeper or past the limit. It is evaluated again once a flag that was cut off resolves, including through its own later conditions or a static cohort that requires the server. Caching unrelated flags no longer makes a too-deep chain be evaluated again until the budget runs out, so other dependencies of the same flag still resolve.

## 3.39.0

### Minor Changes

- 81dccb6: Evaluate early-access feature enrollment locally, so local flag results match /flags. A flag with `feature_enrollment` resolves from the person property `$feature_enrollment/<flag key>` before its holdout and release conditions, and without that property it falls back to /flags (or stays unresolved with `missing_context` in local-only evaluation).

## 3.38.0

### Minor Changes

- 13468cb: `PostHog::MCP` is now supported. It no longer prints an experimental warning to stderr when you require it or call `instrument`, and `PostHog::MCP::EXPERIMENTAL_NOTICE` is removed.

## 3.37.1

### Patch Changes

- 8d096fb: Local flag evaluation now treats a `flag_evaluates_to` leaf inside a cohort as a non-match, as the flags service does, instead of falling back to the server. A negated leaf matches. A cohort flag leaf whose key isn't a string or number makes the cohort fall back to the server, wherever the leaf sits in the cohort, and a numeric key matches person properties.

## 3.37.0

### Minor Changes

- 4b319f5: `PostHog::MCP` no longer sends a standalone `$identify` event. Every event already carries the identity your `identify` option resolves, as its `distinct_id`, `$set`, and `$groups`, and `$exception` now carries `$set` too.

## 3.36.0

### Minor Changes

- 3abe395: `PostHog::MCP` groups Claude, Cursor, and OpenAI hosted connector calls by the conversation id each client sends in `_meta` (`com.anthropic/session`, `gen_ai.conversation.id`, and `openai/session`), so their sessions survive with the injected `conversation_id` turned off. These clients still get a conversation handle when they send no id.
- fbbe32c: `PostHog::MCP` groups ChatGPT, Codex, and VS Code calls by the conversation id each client sends in `_meta`, and every event now carries `$mcp_session_source`. The id is never sent itself, not even in `$mcp_parameters`, so the request your `identify` and `event_properties` callbacks receive no longer has that `_meta` key. ChatGPT is no longer advertised or minted a `conversation_id`, and neither is a call whose session the transport already carries. On HTTP, a request that carries no session, including every 2026-07-28 request, gets a `$session_id` of its own instead of the server's or the per-request session the `mcp` gem assigns, and is no longer named after another client's handshake. A custom event captured during a tool call carries the session and identity that call records, including a conversation handle the call delivers.

### Patch Changes

- 2e4a46f: On stdio, `PostHog::MCP` rolls the connection's `$session_id` over for the first tool call that arrives 30 minutes or more after the previous tool call ended. Listings no longer keep the session alive, and every event of a call keeps the session the call arrived with, however long it runs. A custom event captured before the first request now carries the connection's session.

## 3.35.5

### Patch Changes

- 9532ddc: `PostHog::Client.new` no longer raises `NoMethodError` when `Rails` is defined but has no usable logger: before the app boots (`Rails.logger` is `nil`), or when a gem such as `rails-html-sanitizer` defines `Rails` without railties. The default logger now looks up `Rails.logger` on every log call. It writes to `$stderr` until `Rails.logger` is set, then switches to it.

## 3.35.4

### Patch Changes

- 7351215: The default logger (used outside Rails when `PostHog::Logging.logger` isn't set) now writes to `$stderr` instead of `$stdout`, so failed sends can't corrupt a program's stdout, such as a stdio MCP server's JSON-RPC stream. To keep logs on stdout, set `PostHog::Logging.logger = Logger.new($stdout)`.
- 867628c: In `sync_mode`, `flush(timeout:)` and `shutdown(timeout:)` now honor the timeout. If a request is still in flight when it elapses, they return `false` instead of waiting for the request and its retries to finish. `shutdown` then closes the connection once that request completes. A timed call from an `on_error` callback returns `false` right away instead of raising `ThreadError`. Calls without a timeout behave as before.

## 3.35.3

### Patch Changes

- cc4ca9d: `PostHog::MCP::Analytics#flush` no longer raises into host code or blocks without limit. It waits at most 10 seconds for the client to send its queue, and a failed or timed-out flush is logged instead of raised.

## 3.35.2

### Patch Changes

- 0586335: Local flag evaluation treats a filter type it cannot evaluate, such as a cohort's `person_metadata` filter on first seen, as inconclusive instead of matching it against a person property with the same key. A later condition can still decide the flag, and otherwise it falls back to `/flags`.

## 3.35.1

### Patch Changes

- b0a7eab: Set the gem author to PostHog. The gemspec listed an empty author.
- b1135df: `Time`, `ActiveSupport::TimeWithZone` and `DateTime` values in event, identify and group properties and in transactional email `template_data` are now sent in UTC with a `Z` suffix, for example `2026-11-23T05:00:15.123Z` instead of `2026-11-23T10:30:15.123+05:30`. The moment in time doesn't change, and PostHog filters and breakdowns behave the same, but a `before_send` hook or downstream export that compares the raw string, or an email template that prints the raw variable (for example `{{ variables.renews_at }}`), sees a different value. `DateTime` values no longer go through ActiveSupport's `to_time`, so Rails 7.x no longer prints its `to_time_preserves_timezone` deprecation warning, and the result no longer depends on the Rails version, that setting or the server's `TZ`. `Date` values are unchanged.

## 3.35.0

### Minor Changes

- fa5f566: Require Ruby 3.2 or later. Ruby 3.0 and 3.1 are end-of-life and CI hasn't tested them. The changelog for 3.0.0 already listed Ruby 3.2 as the minimum, but the gemspec still allowed 3.0. Apps on Ruby 3.0 or 3.1 will keep resolving to the last posthog-ruby release that allowed them.

## 3.34.4

### Patch Changes

- e8568ce: `PostHog::MCP` capture no longer slows down on large agent input. The intent card check is linear in the length of a digit run; a long `context` argument made it quadratic. The intent is scanned only as far as truncation keeps it. Tool parameters are cut to the depth and breadth limits before sanitizing, and a sensitive key is redacted without reading what it holds. What counts as a card, SSN or phone number is unchanged.

## 3.34.3

### Patch Changes

- 455e226: Send transactional emails, attachment uploads, and email status requests through `/api/messaging/` instead of the `/api/projects/@current/messaging/` alias. Needs PostHog Cloud, or a self-hosted PostHog from 2026-11-18 or later. Older self-hosted versions answer these calls with a 404.

## 3.34.2

### Patch Changes

- c5bedb3: Explicitly serialize the existing false GeoIP default in remote feature flag requests, while preserving per-call overrides.

## 3.34.1

### Patch Changes

- 26a4a18: Treat failed feature flag records as unevaluated, report evaluation failure diagnostics, and preserve successful local values and payloads when remote fallback fails.

## 3.34.0

### Minor Changes

- b2551f0: `client.emails.send` with `template_key:` takes `cc:`, `bcc:` and `attachments:`. `cc` and `bcc` take one address or a list. Each attachment is a Hash with `filename`, `content`, and an optional `content_type` and `content_id` (`content_id` shows the file inline). Pass the file's bytes as `content`, such as `File.binread('invoice.pdf')` or a list of byte values; any other String is taken as the file encoded as Base64, on one line or wrapped at 60, 64 or 76 characters. An email carries at most 10 files and 40 MB after Base64 encoding, about 29 MB of files; the subject and bodies count towards the 40 MB as PostHog counts them, the HTML twice when there is no text, because PostHog derives the text from it. The client hashes each file, uploads the files PostHog doesn't have yet straight to PostHog's file storage, and then sends the email with the files' SHA-256 hashes; a file the project sent before uploads nothing again. A file the client can't send raises `PostHog::EmailError` before any request, with code `invalid_attachment`, `too_many_attachments` or `message_too_large`. An upload that file storage refuses raises `attachment_upload_failed`, and a PostHog without the upload route for the project answers `not_found` on `attachments`; either way no email is sent. Files go to storage only over https, unless `app_host` is an http URL for local development: an upload URL without https raises `api_error` on the file's field, such as `attachments__0`, before any file goes out.

## 3.33.0

### Minor Changes

- 20a9a33: A send with your own content now takes `sensitive:` and `tracking:`. Pass `sensitive: true` when the email carries login links, reset tokens or codes: PostHog then keeps its links unchanged unless `tracking:` turns clicks on, leaves its subject off engagement events, and keeps its content out of logs. Left out, the email takes the setting of the template made in PostHog whose key matches `template_key`, and is sensitive when no template matches. `tracking:` chooses what PostHog tracks for the email. Left out, PostHog counts opens and captures engagement events, and tracks clicks only when the email isn't sensitive. `true` turns on opens, clicks and engagement events, and `false` turns them all off. A Hash such as `{ clicks: true }` sets `:opens`, `:clicks` and `:engagement` one by one. `capture_engagement:` is deprecated in favor of `tracking: { engagement: false }`; it still works, but a send can't set both. The client now sends it only when you set it; PostHog already reads a missing value as on. The new fields need PostHog's API support, which is rolling out: until then, PostHog refuses a send that sets them.

## 3.32.2

### Patch Changes

- 1e29b54: Relative date filters in local flag evaluation now clamp the day after every month or year step, as the SDK spec requires. `2m` on March 31 resolves to January 28 instead of January 31, and `4y` on February 29, 2024 to February 28, 2020.

## 3.32.1

### Patch Changes

- 38a14da: Remove unstable numeric suffixes from Rails-generated template method names in exception frames when the name matches the template source path. Preserve filenames, line numbers, source context, frame classification, cause chains, and duplicate capture prevention.

## 3.32.0

### Minor Changes

- d309582: A `tools/call` that names a tool the server never registered now sends `$mcp_unknown_tool` instead of a failed `$mcp_tool_call`; the client gets the same error as before. A call that echoes a conversation handle keeps it on the event.

## 3.31.0

### Minor Changes

- 3be40e8: `PostHog::MCP` tool definitions now match what directory reviews expect. The `get_more_tools` virtual tool declares `readOnlyHint`, `destructiveHint`, `idempotentHint` and `openWorldHint` as `false`, because a call records data. The injected `context` argument has a shorter description that asks for a few words by role. The injected `llm_model` argument is optional. This changes your published tool definitions; if your server is listed in the ChatGPT or Claude directories, those platforms may re-review the updated tools.

## 3.30.3

### Patch Changes

- eb7216a: `PostHog::MCP` now sends `$mcp_initialize` only for a client's `initialize` request. A session's first `tools/call`, listing or resource read without an `initialize` (stateless HTTP or a lone call) no longer emits one, so fewer `$mcp_initialize` events will arrive.

## 3.30.2

### Patch Changes

- 2cad6bc: Exclude client-only flag definitions from local evaluation warnings on API and shared-cache loads, while preserving local evaluation and warning again if their runtime changes back.

## 3.30.1

### Patch Changes

- ff00d29: Reworded the descriptions of the injected `conversation_id` and `llm_model` arguments and the `get_more_tools` virtual tool so they describe the field instead of instructing the model. This changes your published tool definitions; if your server is listed in the ChatGPT or Claude directories, those platforms may re-review the updated tools.

## 3.30.0

### Minor Changes

- f71d774: The new `client.emails` sends transactional email from your Ruby code and reads each email's delivery status.
  
  ```ruby
  posthog = PostHog::Client.new(api_key: 'phc_...', secret_key: 'phs_...')
  
  result = posthog.emails.send(
    to: 'user@example.com',
    distinct_id: 'user_123',
    template_key: 'password-reset',
    subject: 'Reset your password',
    html: rendered_html
  )
  
  # 'delivered', 'bounced', ...
  status = posthog.emails.get(result.id).status
  ```
  
  You can also send a template made in PostHog by its `template_id:`.
  
  You need a project secret API key, the kind that starts with `phs_`. Create one under **Project secret API keys** in your project settings. Set its **Transactional email** scope to Write to send emails, or to Read for a key that only reads statuses. Pass it to the client as `secret_key`. Set `app_host` to your PostHog app URL when you self-host PostHog or send through a reverse proxy.
  
  PostHog records each email's delivery, opens and clicks on the person with that `distinct_id`. It groups every email with the same `template_key`, so you see their metrics and logs in one place. The SDK retries a request that hits a network error, a rate limit or an outage twice by default. Every send carries an idempotency key, so a retry never sends the email twice. Pass your own `idempotency_key`, such as `welcome:user_123`, and your job runner's retries are safe too.
  
  A send with your own content also takes `from:`, `reply_to:` and `capture_engagement: false`. Set `migrated_from` on the client to tell PostHog which email provider you moved from. A failed call raises a `PostHog::EmailError` with PostHog's `code` and the HTTP `status_code`.
  
  Docs: [Send transactional emails with Ruby](https://posthog.com/docs/workflows/transactional-emails/ruby) and the [transactional email overview](https://posthog.com/docs/workflows/transactional-emails).

## 3.29.1

### Patch Changes

- aa3fcf9: Prevent concurrent local feature flag lookups from failing with hash iteration errors, and avoid modifying the groups and properties supplied to flag evaluation.

## 3.29.0

### Minor Changes

- f1aca86: Add the active OpenTelemetry trace and span IDs to captured exception events when the application provides OpenTelemetry.
- 306fcf3: MCP: `identify`, `intent_fallback` and `event_properties` callbacks now receive every HTTP request header in `extra['headers']` (lowercase names, in a copy, so a callback that changes it cannot change how the SDK resolves the session), so a callback can resolve a user from an `Authorization` bearer token or an API key. The SDK doesn't capture this header bag automatically, and the existing `User-Agent` and `X-Anthropic-Client` telemetry (`$mcp_client_user_agent`, `$mcp_vendor_client`) is unchanged. Resolve a header to an id instead of returning its raw value in identity properties or `event_properties`, which are sent unredacted.
- 85bbb40: Add an optional context span processor for application OpenTelemetry spans. Rails request context adds session and person IDs to the active recording request span and preserves explicit span attributes.
- 7d6cbd6: Report flags that local evaluation could not resolve on `evaluate_flags` snapshots. `FeatureFlagEvaluations#unresolved_flags` maps each such flag key to a `PostHog::UnresolvedFlagReason` value (`experience_continuity`, `unsupported_definition`, `unresolved_dependency` or `missing_context`). `InconclusiveMatchError` and `RequiresServerEvaluation` have a new `reason` with the same values. When flag definitions load, log one warning for each flag that local evaluation can never resolve (experience continuity, a static cohort, an unknown operator, a malformed value, a regex that only the server can evaluate, or a missing or circular flag dependency), and log it again only when the definition of that flag changes.
  
  Behavior changes (these apply to every flag method, including `get_feature_flag`, `is_feature_enabled` and `get_all_flags`, not only to `evaluate_flags`):
  
  - A condition or a cohort property group no longer stops at the first filter that local evaluation can't check, unless that filter is a static cohort inside a cohort. If another filter does not match, the flag can now resolve locally. Before, such a flag fell back to a remote request, or stayed unresolved with `only_evaluate_locally: true`.
  - An inactive flag with experience continuity enabled now resolves to `false` locally instead of falling back to a remote request.
  - A condition that depends on a flag with experience continuity enabled is now inconclusive locally. A later condition can still resolve the flag. If none does, the flag falls back to a remote request, or stays unresolved with `only_evaluate_locally: true`.
  - `$feature_flag_called` events from snapshot reads report `local_evaluation_inconclusive` instead of `flag_missing` for flags in `unresolved_flags`.
  - The load-time warning is logged at WARN level, so it shows without debug logging.

### Patch Changes

- 4003bb2: Defer incompatible local feature flag regex patterns to server evaluation instead of returning incorrect results, including Unicode shorthand classes, line anchors, and unsupported syntax.
- 3cf8079: Capture handled errors reported through `Rails.error` during web requests by replacing Rails-specific suppression with shared exception deduplication.
  
  For mutable exceptions, `capture_exception` now suppresses subsequent captures of the same exception object and its captured causes, including manual calls and calls through another client. The first successful capture wins; subsequent calls return `false` without merging context. Supply the required identity and context on the first report. Failed captures remain retryable.
  
  Remove `PostHog::Rails::IN_WEB_REQUEST_KEY` and the request-tracking and exception-marker helpers documented as private. Remove any application references to these integration internals.
- 790d366: Allow framework job scopes to preserve unrelated caller spans while retaining event and child-span context.

## 3.28.4

### Patch Changes

- 1a2260c: Fix MCP instrumentation returning internal errors with mcp 1.8.0 by forwarding request keywords, including authentication context, to the MCP server.

## 3.28.3

### Patch Changes

- 23134c3: Serialize numeric NaN and positive or negative Infinity in event properties as JSON null instead of losing the event. Preserve nested properties, array positions, and caller-owned values in synchronous and background delivery.

## 3.28.2

### Patch Changes

- 01f7d09: Fix local feature flag evaluation to stringify explicitly null properties as "null" instead of an empty string for contains, prefix, suffix, and regex operators (including their negations). Flag values or selected variants can change for explicitly null person or group properties; missing properties still allow remote evaluation fallback.

## 3.28.1

### Patch Changes

- 5d3224e: Compare numeric strings numerically for locally evaluated feature flag `gt`, `gte`, `lt`, and `lte` conditions, including when the filter is a JSON number. This corrects flag membership for values such as `"10" > 2` and `"100" < 30`. Invalid or non-finite property values no longer match via string ordering; invalid numeric conditions use the existing remote-evaluation fallback.

## 3.28.0

### Minor Changes

- 1643b9d: Local flag evaluation honors experiment holdouts. A flag whose definition carries `filters.holdout` now resolves a held-out identifier to `holdout-<id>` before its release conditions, matching the server instead of silently bucketing the identifier into a regular variant.

## 3.27.1

### Patch Changes

- 6416934: Allow external flag definition cache consumers to evaluate flags locally and refresh cached definitions without a secret key.

## 3.27.0

### Minor Changes

- bd2d976: Add an optional `default_value:` keyword to `PostHog::FeatureFlagEvaluations#enabled?`. It is returned when the flag has no value in the snapshot — it was never loaded, the `/flags` request failed, or no flag with that key exists — while a flag that does have a value, including `false` and variant strings, still wins over the default. A flag the server returned but marked as failed resolves to `false`, not the default. Calls that omit the keyword keep returning `false` for a missing flag.

## 3.26.4

### Patch Changes

- 5adef1c: Fix feature flag and remote config response parsing with JSON 3, restoring remote flag evaluation and local definition loading.

## 3.26.3

### Patch Changes

- 4970ac8: Fix `PostHog::MCP.instrument` raising `LoadError` at boot on stdio-only MCP servers that don't have the `rack` gem installed. A missing `rack` now only skips the Streamable HTTP transport extension.

## 3.26.2

### Patch Changes

- 1941de3: Stop copying the tool descriptors into `$mcp_response` on `$mcp_tools_list` events. The response keeps only the envelope (`nextCursor`, `ttlMs`, and so on) and the tool names stay in `$mcp_listed_tool_names`.

## 3.26.1

### Patch Changes

- 161de85: Fix instance tracking for client subclasses so `PostHog::MCP::Client` can initialize outside test mode and shut down without raising. Clients that skip registration no longer remove another client's duplicate-instance warning on shutdown.

## 3.26.0

### Minor Changes

- 34f209d: Enable MCP model capture and conversation ids by default, matching the JavaScript and Python MCP SDKs. Pass `capture_model: false` or `enable_conversation_id: false` to opt out.

## 3.25.0

### Minor Changes

- 07ea7f0: Read the release id from the `POSTHOG_RELEASE_ID` environment variable and send it as `$release_id` on every event, including `$exception`, `$identify`, `$groupidentify`, `$create_alias` and minimal `$feature_flag_called` events. On `$exception` events, error tracking uses it to link the exception to its release by a direct id lookup. Create the release and get its id with `posthog-cli release resolve`. The client reads the variable once, when it is created. An explicit `$release_id` in the event properties or the request context wins over the environment variable, and `before_send` can still change or remove it.

## 3.24.0

### Minor Changes

- 5397eae: Add `PostHog::MCP`, **experimental and unsupported** MCP analytics for servers built on the official `mcp` gem. This is not an officially supported PostHog SDK: no support is provided for it, and its API, its options, and the `$mcp_*` event schema it captures may change in a minor release. A warning is logged when you `require 'posthog/mcp'`. Docs: https://posthog.com/docs/mcp-analytics
  
  `PostHog::MCP.instrument(server, client)` captures `$mcp_initialize`, `$mcp_tools_list`, `$mcp_tool_call`, prompt/resource events, `$mcp_missing_capability`, `$identify` and sibling `$exception` events (agent intent via an injected `context` argument, conversation ids, stateless `Mcp-Session-Id` tokens, sanitization and truncation). Also adds `PostHog::MCP::Client` for custom dispatchers, `PostHog::MCP::RackMiddleware`, and a private per-event `_lib`/`_lib_version` override in `Client#capture` so MCP events report `$lib: posthog-ruby-mcp` without relabeling the host client.

## 3.23.8

### Patch Changes

- 8f2bce6: Honor the definitions response's `property_matching_version` during local flag evaluation, including groups, cohorts, dependencies, and external definition caches. Version 2 uses explicit equality with the service's empty-filter truthiness rule and JSON null/composite representations. Missing/1 now intentionally matches the service's legacy aggregate boolean truthiness instead of Ruby's previous unversioned explicit behavior (for example, `false` matches `"banana"` in legacy mode). Definition refreshes retain matching rules with their snapshot and version-only changes take effect on the next evaluation. Cache providers must preserve the version alongside definitions; older entries default to legacy.

## 3.23.7

### Patch Changes

- 6e2b0b0: Reset feature flag event deduplication when local flag definitions are refreshed or discarded, allowing the next flag access to emit a fresh event.

## 3.23.6

### Patch Changes

- e23b9f6: Attribute events and HTTP requests from the Rails integration to `posthog-rails` with the Rails integration version.

## 3.23.5

### Patch Changes

- 603bcbd: Align local `is_set` and `is_not_set` evaluation with partial property context.

## 3.23.4

### Patch Changes

- e7a6f12: Return an empty feature flag snapshot without evaluation when `flag_keys` is empty.

## 3.23.3

### Patch Changes

- 4de0303: Treat all successful HTTP responses as successful, including responses without a body.

## 3.23.2

### Patch Changes

- 0b0ee5d: Drop events when before_send callbacks raise exceptions.

## 3.23.1

### Patch Changes

- 18dba36: Normalize event timestamps to the equivalent UTC instant before serialization.

## 3.23.0

### Minor Changes

- 059b198: Support the `starts_with`, `not_starts_with`, `ends_with`, and `not_ends_with` property filter operators in feature flag local evaluation. Matching is case-insensitive and mirrors `icontains`, so flags using these operators no longer fall back to remote evaluation.

  Case folding for `icontains`, `not_icontains`, and the four new operators is now ASCII-only (`downcase(:ascii)`), matching the flags service. This is observable for non-ASCII values: `Ä` and `ä` no longer match case-insensitively, which aligns local results with remote evaluation.

## 3.22.0

### Minor Changes

- 13cb05b: feat: add optional `timeout:` argument to `Client#shutdown` and `Client#flush`, bounding how long they block waiting for the async queue to drain. Both methods now return a Boolean: `true` if everything pending was sent, `false` if the timeout elapsed first (for `shutdown`, events still queued at expiry are not sent). After this timeout, `shutdown` may wait up to one additional second for worker and transport cleanup, which may continue after it returns. Omitting the argument preserves the previous wait-indefinitely behavior. In sync mode the argument is accepted and ignored, returning `true`.

  Compatibility note: no-argument calls retain their previous flushing behavior, but their return value changes from `nil` to `true`. Callers that relied on the previous falsey return value may need updating.

## 3.21.0

### Minor Changes

- 19cd137: feat: emit minimal `$feature_flag_called` events when the server enables the `minimal_flag_called_events` gate and the evaluated flag has no linked experiment. Minimal events keep a strict allowlist of flag-evaluation properties and strip everything else (context properties, `$feature/<key>`, payloads, system metadata). The gate is read from the top-level `minimalFlagCalledEvents` field of the v2 `/flags` response and the top-level `minimal_flag_called_events` key of the local evaluation definitions payload; when either signal is missing, the full event is sent unchanged.

## 3.20.0

### Minor Changes

- 4773da3: Add a `feature_flags_async_load` client option that keeps feature flag definition fetches off the calling thread. With it enabled the constructor no longer blocks on the initial `/flags/definitions` request; the poller fetches immediately on boot (the timer's first tick) and, if that fails (e.g. PostHog unreachable), keeps retrying on its regular polling interval instead of re-fetching inline on evaluation calls. Until the first load succeeds, local evaluation treats definitions as absent. Also adds `Client#feature_flags_loaded?` so callers can distinguish "flag is off or unknown" from "definitions not loaded yet". Defaults to off; the existing synchronous behavior is unchanged.

### Patch Changes

- 26142f5: Honor the documented 30s default for `feature_flags_polling_interval`. The resolved default was computed but never passed to the polling timer, so when the option was unset the effective interval was concurrent-ruby's 60s TimerTask default. Definitions now poll every 30s by default as documented; set `feature_flags_polling_interval: 60` to keep the previous effective cadence.

## 3.19.0

### Minor Changes

- 15fa092: feat: add a `$feature_flag_has_experiment` boolean property to `$feature_flag_called` events when the server explicitly reports the `has_experiment` field; the property is omitted when the server does not report it (older deployments)

## 3.18.0

### Minor Changes

- 5c21f66: Add `secret_key` config option and deprecate `personal_api_key`.

  `secret_key` is the new canonical credential for local feature flag evaluation and remote config. It accepts either a Personal API Key (`phx_...`) or a Project Secret API Key (`phs_...`). `personal_api_key` still works as a deprecated alias; when both are supplied, `secret_key` wins.

## 3.17.0

### Minor Changes

- 14d85f7: Use stable project-relative stack frame `filename` values (relative to `Rails.root` or `Dir.pwd`, falling back to the basename outside the project) while preserving the raw path in `abs_path`; dependency and stdlib frames are detected from RubyGems/stdlib install roots, computed once per stacktrace, so `in_app` no longer depends on deploy-path substrings.

## 3.16.0

### Minor Changes

- 814c495: Improve error tracking capture signals:

  - `capture_exception` now walks the full `exception.cause` chain (outermost-first, cycle-safe, capped at 50) instead of reporting only the outermost exception; chained causes are tagged with a `chained` mechanism and parent linkage.
  - Exception mechanisms now reflect the capture source: manual captures stay `generic`/`handled: true`, while the Rails middleware, `Rails.error` subscriber, and ActiveJob integrations tag captures as `rails`/`rails_error_reporter`/`active_job` with the correct `handled` flag. `capture_exception` accepts a `mechanism:` keyword.

## 3.15.3

### Patch Changes

- fcc6205: Stop duplicating `distinct_id` inside `/flags` person properties.

## 3.15.2

### Patch Changes

- 1376f19: Retry remote feature flag requests after transient 502 and 504 responses.

## 3.15.1

### Patch Changes

- caa245a: Retry capture delivery on transient HTTP errors such as 408, 429, and 5xx while continuing to avoid retries for non-retryable 4xx responses.

## 3.15.0

### Minor Changes

- ffc872d: Enable gzip compression for batch uploads by default.

## 3.14.3

### Patch Changes

- 639d493: Retry feature flag requests on transient network errors (timeouts, connection resets) with backoff, so a one-off blip no longer surfaces a hard error to the caller. The retry count is configurable via the `feature_flag_request_max_retries` option (defaults to 1, set to 0 to opt out).

## 3.14.2

### Patch Changes

- 45996be: Clear the feature flag call dedupe cache on shutdown.

## 3.14.1

### Patch Changes

- 8008d60: Test separate package release workflow.

> Historical entries before the changelog split are copied from the shared repository changelog and may include changes that primarily affected `posthog-rails`. New entries are package-specific.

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
