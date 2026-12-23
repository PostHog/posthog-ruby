---
'posthog-ruby': patch
---

Keep session-attribution properties on minimal `$feature_flag_called` events, and evict the flag-called dedupe cache one oldest entry at a time instead of clearing it wholesale.
