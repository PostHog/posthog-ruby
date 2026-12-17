---
"posthog-ruby": patch
---

Stop an asynchronous flush after two consecutive failed uploads without progress, returning false even if on_error captures more events. Shutdown still drains later batches after an upload or serialization error. Callback events return to normal batching and a later flush can send them after recovery.
