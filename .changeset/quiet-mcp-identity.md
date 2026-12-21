---
"posthog-ruby": patch
---

Prevent stale connection identities from leaking into MCP custom events after an account switch under a conversation handle, while preserving identified single-client captures.
