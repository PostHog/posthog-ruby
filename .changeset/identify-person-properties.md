---
"posthog-ruby": patch
---

fix(identify): stop copying person properties onto the `$identify` event's `properties`. They are still set on the person profile through `$set`, but the event properties now carry only the SDK metadata, like `$groupidentify` keeps group traits inside `$group_set`. If you filter `$identify` events on these properties in insights, filter on person properties instead.
