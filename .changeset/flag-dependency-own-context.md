---
"posthog-ruby": patch
---

Local evaluation now evaluates a flag dependency like a standalone flag, with its own aggregation, properties and bucketing identifier. A group-aggregated dependency reads its group's properties, and its conditions on a group that isn't passed are skipped, matching `/flags`.
