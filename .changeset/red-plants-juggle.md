---
posthog-ruby: patch
---

Keep request and group IDs specific to each event when callers reuse an attributes hash. Preserve frozen inputs and queued top-level identify properties.
