---
"posthog-ruby": patch
---

Align local feature-flag `semver_*` evaluation with the flags service and `sdk-specs`. Values starting with `-` or `+` (such as `-1`, `-beta`, or `+`) no longer raise `NoMethodError`, invalid property versions return `false` locally without falling back to `/flags`, invalid filter definitions remain inconclusive (`unsupported_definition`), leading zeros on ASCII numeric core components are normalized (`3.08` -> `3.8.0`), and pre-release, build metadata, and wildcard/range matching follow the flags service rules; legacy local-only cases (uppercase `V` prefixes, whitespace before `v`, 4-part versions, major-only `~X` ranges now padded to `~X.0.0`, and pre-release/build suffixes no longer stripped for equality) now match `/flags`.
