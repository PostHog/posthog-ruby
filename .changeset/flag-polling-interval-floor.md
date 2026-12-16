---
"posthog-ruby": minor
---

feat(flags): enforce a 5-second minimum for `feature_flags_polling_interval` (lower values, including negatives, are raised to 5 with a warning), and let `0` or an explicit `nil` disable automatic flag definition polling while keeping the initial load and `reload_feature_flags`
