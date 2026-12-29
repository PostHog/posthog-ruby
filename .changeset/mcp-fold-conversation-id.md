---
"posthog-ruby": patch
---

`PostHog::MCP` now adds a minted `conversation_id` to a tool result that is exactly one text block holding a JSON object, as a key spliced into that object, instead of appending a separate block. Clients that read only one text block of a result, such as Gemini, saw only the appended block and lost the tool's output on the first call of a conversation. Every other result, including an object with its own top-level `conversation_id`, still gets the separate block. `$mcp_response` now records the result the tool returned, without the handle.
