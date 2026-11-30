---
"posthog-ruby": patch
---

Local flag evaluation now treats a `flag_evaluates_to` leaf inside a cohort as a non-match, as the flags service does, instead of falling back to the server. A negated leaf matches. A cohort flag leaf whose key isn't a string or number makes the cohort fall back to the server, wherever the leaf sits in the cohort, and a numeric key matches person properties.
