---
"posthog-ruby": patch
---

`PostHog::MCP` keeps `$mcp_client_capabilities` on an oversized `$mcp_input_required` event when shortening the round's request keys and methods makes it fit. The capabilities are now dropped, still whole, only when the event does not fit even after that last-resort shrink, as the spec orders.
