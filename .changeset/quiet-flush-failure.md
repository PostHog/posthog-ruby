---
"posthog-ruby": patch
---

Stop `flush` after two failed uploads in a row, so an `on_error` callback that captures events can't keep it running. `flush` and `shutdown` now return `false` if any upload failed.
