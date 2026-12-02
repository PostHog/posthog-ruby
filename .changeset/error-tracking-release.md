---
"posthog-ruby": minor
"posthog-rails": minor
---

feat(error-tracking): add the `error_tracking: { release: }` option, which gives the release of captured exceptions as a name and version, such as a Git commit SHA, or as a PostHog release id. In Rails, set it with `config.error_tracking`. On `$exception` events, `POSTHOG_RELEASE_ID` is no longer added when the event already carries `$app_namespace` with `$app_version` or `$app_build`, or when the `error_tracking` release uses a name and version. Other events still get `POSTHOG_RELEASE_ID` as before.
