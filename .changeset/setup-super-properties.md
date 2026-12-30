---
"posthog-ruby": minor
"posthog-rails": minor
---

`PostHog::Client.new` now accepts `super_properties:`, a map of properties attached to every event the client produces — `capture`, `capture_exception`, `identify`, `alias`, `group_identify`, and the integrations that capture through the same path — from initialization onward, e.g. `super_properties: { 'environment' => 'production' }`. A property the caller passes on the call, or one the request context carries, wins over the configured value for the same key. A configured `$process_person_profile` is left off the identity events, where a `false` would stop the identify, alias or group update from taking effect. The Rails init block takes the same option as `config.super_properties`.
