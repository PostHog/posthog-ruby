---
"posthog-ruby": minor
---

`PostHog::MCP` records `$mcp_response_bytes` on `$mcp_tool_call`: the size of the tool's result, as the UTF-8 bytes of its `content` and `structuredContent` as JSON, before redaction and truncation. With `capture_responses: false` the size is still sent, rounded up to the next multiple of 1,024 bytes. Delete the property in `before_send` to leave it out.
