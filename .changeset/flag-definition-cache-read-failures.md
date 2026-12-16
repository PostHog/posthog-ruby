---
"posthog-ruby": patch
---

A `flag_definition_cache_provider` read error or malformed cache data no longer triggers a direct flag definitions request when definitions are already loaded; the SDK logs the error and keeps the loaded definitions. The empty-cache fallback fetch now runs only until definitions first load, so a project with zero flags no longer requests definitions on every poll. A client without a `secret_key` no longer logs a `secret_key` warning on a cache miss or read error.
