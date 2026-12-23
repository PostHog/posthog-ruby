---
"posthog-ruby": patch
---

Events no longer include properties PostHog does not store. Events captured with `send_feature_flags` or `flags:` no longer carry `$active_feature_flags`, and `$feature_flag_called` events from a flags snapshot no longer carry `$feature_flag_payload`. `$feature/<key>` properties are unchanged, `get_flag_payload` still returns payloads, and a caller-supplied `$active_feature_flags` value is kept. If you forward events to RudderStack, its PostHog destination will no longer populate `context.active_feature_flags` from these events; pass `$active_feature_flags` in the event's `properties` to keep it.
