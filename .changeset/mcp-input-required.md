---
"posthog-ruby": minor
---

`PostHog::MCP` records an `input_required` round as `$mcp_input_required` instead of a `$mcp_tool_call`. The round carries what the tool asked (`$mcp_input_requests`, with personal data masked in each `message` and pre-filled form values dropped), and the retry carries what the user chose (`$mcp_input_responses`, only `accept`, `decline` or `cancel`). An answer's content and `requestState` are never captured, and `$mcp_parameters` no longer holds a retry's `inputResponses` and `requestState`. A round for a client on an earlier revision is a failed `$mcp_tool_call` with `$mcp_error_type: "input_required"`. Custom dispatchers use the new `PostHog::MCP.input_requests`, `PostHog::MCP::Client#capture_input_required`, and `capture_tool_call(input_responses:)`.
