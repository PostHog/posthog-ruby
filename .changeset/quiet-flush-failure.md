---
"posthog-ruby": patch
---

Stop an asynchronous flush when delivery fails, returning false even if on_error captures more events. Callback events return to normal batching and a later flush can send them after recovery.
