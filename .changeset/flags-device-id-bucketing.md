---
"posthog-ruby": minor
---

Local feature flag evaluation supports flags that bucket on device id. Pass `device_id:` to `evaluate_flags` and the other flag methods, or set the `$device_id` person property. Person conditions and holdouts of these flags hash the device id, and group conditions keep the group key. Without a device id, a condition whose rollout or variant depends on the hash is inconclusive and falls back to `/flags` (or is reported as `missing_context` in local-only evaluation) instead of bucketing on the distinct id. An explicit `device_id:` is sent to `/flags` as `device_id`.
