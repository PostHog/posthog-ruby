---
"posthog-ruby": patch
---

Fix local evaluation of flag dependencies that hit the dependency depth limit or evaluation budget. A dependency's fallback value computed while the limit cut off part of its chain is now reused only at the same depth, never deeper or past the limit. It is evaluated again once a flag that was cut off resolves, including through its own later conditions or a static cohort that requires the server. Caching unrelated flags no longer makes a too-deep chain be evaluated again until the budget runs out, so other dependencies of the same flag still resolve.
