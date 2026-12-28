---
'posthog-ruby': patch
---

MCP analytics now also redacts URL credentials in object keys, in objects sent as text such as `URI`, and in the host's own event properties. Object keys over 256 characters are cut, and of keys that become equal only one entry is kept. In those properties it also redacts PostHog tokens, known API key formats and values under names such as `password`. Known API key formats are now also redacted inside long words and in brackets or quotes. Long percent-encoded text in intents and error messages is kept again.
