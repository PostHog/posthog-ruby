---
"posthog-ruby": minor
---

Local feature flag evaluation supports flags that bucket on device id. Pass `device_id:` to `evaluate_flags` and the other flag methods, or set the `$device_id` person property. Person conditions of these flags hash the device id, and so does the holdout of a person-level flag; group conditions and a group flag's holdout keep the group key. Without a device id, every person condition of such a flag whose filters match is inconclusive, whatever its rollout or variants, and so is a person-level holdout above 0%. The flag falls back to `/flags` (or is reported as `missing_context` in local-only evaluation) instead of bucketing on the distinct id; a later group condition can still decide it. An explicit `device_id:` is sent to `/flags` as `device_id`.
