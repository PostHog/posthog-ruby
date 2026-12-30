---
'posthog-ruby': minor
---

Request `/flags/?v=4` instead of `/flags/?v=2` and read its typed flag records. For a well-formed response, flag getters, payloads and `$feature_flag_called` events keep the values they had, except that the reason text of a config version 2 flag is the one the server sends at `v=4`. A server that does not serve `v=4` answers as it does for `v=2`, and that response is read as before.

A flag record with a field of the wrong JSON type, such as a string `metadata.version`, now affects only its own flag: value getters return `false`, `enabled?` uses `default_value`, there is no payload, `$feature_flag_called` reports `unknown_error`, and the flag is left out of `get_all_flags` and of captured events. The SDK logs a warning once per flag. Tests that stub `/flags/?v=2` need to match the new URL.
