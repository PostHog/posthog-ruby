---
"posthog-ruby": patch
---

`PostHog::MCP` keeps a minted `conversation_id` on a tool result whose text holds invalid UTF-8 bytes, appending it as a separate block, and no longer runs its comment scan over a JSON object without a `/`, so a host's tight `Regexp.timeout` cannot drop the handle on a large result.
