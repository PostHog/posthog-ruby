---
"posthog-ruby": minor
"posthog-rails": minor
---

feat(error-tracking): add the `error_tracking: { release: }` option, which gives the release of captured exceptions as a name and version, such as a Git commit SHA, or as a PostHog release id. In Rails, set it with `config.error_tracking`.
