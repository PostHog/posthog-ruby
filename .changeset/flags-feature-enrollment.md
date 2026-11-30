---
"posthog-ruby": minor
---

Evaluate early-access feature enrollment locally, so local flag results match /flags. A flag with `feature_enrollment` resolves from the person property `$feature_enrollment/<flag key>` before its holdout and release conditions, and without that property it falls back to /flags (or stays unresolved with `missing_context` in local-only evaluation).
