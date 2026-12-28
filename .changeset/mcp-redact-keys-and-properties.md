---
'posthog-ruby': patch
---

MCP analytics now also redacts URL credentials in object keys, in objects sent as text such as `URI`, and in the host's own event properties. In those properties it also redacts PostHog tokens, known API key formats and values under names such as `password`. Long percent-encoded text in intents and error messages is kept again.
