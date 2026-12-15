---
"posthog-ruby": patch
---

`PostHog::MCP` keeps `$mcp_client_capabilities` on an oversized `$mcp_input_required` event, or on a retry `$mcp_tool_call` event carrying `$mcp_input_responses`, when cutting the round's request keys and methods to 32 characters makes it fit. The capabilities are dropped, still whole, only when the event does not fit even then, as the spec orders. A method name is never cut below 32 characters to keep them.
