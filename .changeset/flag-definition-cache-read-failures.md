---
"posthog-ruby": patch
---

A `flag_definition_cache_provider` read error or malformed cache data no longer triggers a direct flag definitions request when definitions are already loaded; the SDK logs the error and keeps the loaded definitions. The empty-cache fallback fetch now runs only until definitions first load, so a project with zero flags no longer requests definitions on every poll. A client without a `secret_key` no longer logs a `secret_key` warning on a cache miss or read error.

The SDK now waits up to 10 seconds for each `flag_definition_cache_provider` call, including `shutdown`, and calls the provider one method at a time. A call that times out is logged and treated as an error: a fetch decision falls back to fetching from PostHog, a read counts as a cache miss and keeps loaded definitions, and a store keeps the fetched definitions in memory. A call that overlaps one still within its limit, such as a manual reload during a poll, waits for it. While a timed-out call is still running, later calls are skipped, and a forked child doesn't inherit that state, and provider `shutdown` is skipped if that call is still running 10 seconds into shutdown. A hung cache backend can no longer block client construction, polling, reloads, or `Client#shutdown(timeout:)`.

Every `flag_definition_cache_provider` error, including ones outside `StandardError` such as `NotImplementedError`, `SystemExit`, `Interrupt`, `NoMemoryError` or `SystemStackError`, is now logged and handled like any other provider error instead of escaping from `Client.new`, polling, `reload_feature_flags`, or `Client#shutdown`, which now still flushes queued events. An error raised after the SDK stopped waiting for the call is logged too. Signals sent to the process still reach the application.
