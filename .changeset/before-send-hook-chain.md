---
"posthog-ruby": minor
---

`before_send:` now accepts an array of callables as well as a single one, e.g. `before_send: [scrub_pii, drop_noise]`. The callables run in configuration order and each one receives the previous one's result, so a chain can be composed from small single-purpose hooks. The chain stops and the event is dropped as soon as a callable returns `nil` or raises, so a later hook never sees an event an earlier hook rejected and a failing hook never lets an unscrubbed event through. A single callable behaves exactly as before.
