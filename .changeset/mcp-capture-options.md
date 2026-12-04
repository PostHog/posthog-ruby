---
"posthog-ruby": minor
---

feat(mcp): add `capture_parameters`, `capture_responses` and `capture_error_messages` to `PostHog::MCP::Options` (and `capture_error_messages` to `PostHog::MCP::Client`); all default to `true`, and a payload that is off is not built.
