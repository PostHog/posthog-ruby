---
"posthog-ruby": patch
---

Local flag evaluation now reads each property filter from the properties of its own type, as `/flags` does. A `type: "person"` filter in a condition aggregated on a group reads the person properties and the person known-absent keys instead of the group's. A `group` filter whose `group_type_index` names another group type reads that group type's properties and known-absent keys. Without a key for that group type, the supplied properties for it count as complete, and an unmapped index resolves without context and doesn't match with it. A `group` filter without `group_type_index` in a person condition is now unresolved with `unsupported_definition` and falls back to `/flags`. Group properties passed without a group key are kept for local evaluation and sent to `/flags`. A filter without a `type` still reads the condition's properties.
