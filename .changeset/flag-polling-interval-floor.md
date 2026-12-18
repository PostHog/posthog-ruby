---
"posthog-ruby": minor
---

`feature_flags_polling_interval` now has a 5-second minimum: a lower value, including a negative one, is raised to 5 with a warning. `0` or an explicit `nil` disables automatic flag definition polling. The initial load still happens, and `reload_feature_flags` still refreshes the definitions. Disabling polling logs a warning that definitions refresh only through `reload_feature_flags`. If the initial load fails, flag reads retry it no sooner than 5 seconds after the last failed attempt, with the wait doubling up to 60 seconds, until a load succeeds; `reload_feature_flags` is not limited by this wait. A quota-limited (402) response counts as a failed load, and `get_all_flags` takes part in these retries. After a later successful load, `get_all_flags` evaluates flags again instead of returning `{}`. A worker forked while a load is in flight can still retry. With `feature_flags_async_load: true`, these retries run in the background, so the read that starts one does not wait for it. Omitting the option keeps the 30-second default, as does `false`. A numeric string such as `'30'` is converted to a number, and a non-numeric string falls back to the 30-second default with a warning.

Billing: because an explicit `nil` now disables polling, definitions refresh only through these retries or `reload_feature_flags`. Each retry and reload is a billed flag definitions request.

**Breaking changes:**

- `feature_flags_polling_interval: nil` used to mean the 30-second default. An explicit `nil` now disables polling. To keep the default, leave the option out or set it to `30`. In posthog-rails, `config.feature_flags_polling_interval = nil` now disables polling too.
- `feature_flags_polling_interval: 0`, or a negative value, used to raise an `ArgumentError` when local evaluation started. `0` now disables polling, and a negative value is raised to 5 seconds.
- A value between 0 and 5 seconds used to poll at that rate. It now polls every 5 seconds and logs a warning.
