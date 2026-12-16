---
"posthog-ruby": minor
---

`feature_flags_polling_interval` now has a 5-second minimum: a lower value, including a negative one, is raised to 5 with a warning. `0` or an explicit `nil` disables automatic flag definition polling. The initial load still happens, and `reload_feature_flags` still refreshes the definitions. If the initial load fails, flag reads do not retry it; call `reload_feature_flags` to retry. Omitting the option keeps the 30-second default.

**Breaking changes:**

- `feature_flags_polling_interval: nil` used to mean the 30-second default. An explicit `nil` now disables polling. To keep the default, leave the option out or set it to `30`. In posthog-rails, `config.feature_flags_polling_interval = nil` now disables polling too.
- `feature_flags_polling_interval: 0`, or a negative value, used to raise an `ArgumentError` when local evaluation started. `0` now disables polling, and a negative value is raised to 5 seconds.
- A value between 0 and 5 seconds used to poll at that rate. It now polls every 5 seconds and logs a warning.
