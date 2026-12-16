---
"posthog-ruby": patch
---

`PostHog::MCP` files a custom event captured during a `get_more_tools` call, such as one from an `around_request` hook, in the same session as the call's `$mcp_missing_capability` report. Since `get_more_tools` started taking conversation handles, the report moved to the handle's session while such an event stayed in the connection's session.
