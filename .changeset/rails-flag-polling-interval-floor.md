---
"posthog-rails": minor
---

`config.feature_flags_polling_interval` follows the new posthog-ruby rules. Values below 5, including negative values, are raised to 5 with a warning. `0` or an explicit `nil` disables automatic polling and logs a warning that definitions refresh only through `reload_feature_flags`, and leaving it unset keeps the 30-second default. The setter docs and the generated initializer describe these rules.

Billing: with polling disabled, definitions refresh only when flag reads retry a failed initial load (backing off from 5 to 60 seconds) or when `reload_feature_flags` is called. Each retry and reload is a billed flag definitions request.

**Breaking change:** `config.feature_flags_polling_interval = nil` used to mean the 30-second default and now disables polling. Leave the setting out, or set it to `30`, to keep the default.
