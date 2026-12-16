---
"posthog-rails": minor
---

`config.feature_flags_polling_interval` follows the new posthog-ruby rules. Values below 5, including negative values, are raised to 5 with a warning. `0` or an explicit `nil` disables automatic polling, and leaving it unset keeps the 30-second default. The setter docs and the generated initializer describe these rules.

**Breaking change:** `config.feature_flags_polling_interval = nil` used to mean the 30-second default and now disables polling. Leave the setting out, or set it to `30`, to keep the default.
