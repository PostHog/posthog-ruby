---
"posthog-ruby": minor
---

`PostHog::MCP` records a tool that asks the user for input as `$mcp_input_required`, not as a `$mcp_tool_call`. Tools that ask the user show fewer tool calls, because the question no longer counts as one.

- The question is `$mcp_input_requests`. Personal data in its `message` is masked, and pre-filled form values are dropped. A request that is not a question to the user, such as sampling, keeps only its `method`.
- The retry carries `$mcp_input_responses`, with only `accept`, `decline` or `cancel`. What the user typed and `requestState` are never sent, and `$mcp_parameters` no longer holds them.
- A client on an earlier revision cannot get the question. If the `mcp` gem cannot ask it another way, the call fails with `$mcp_error_type: "input_required"`.
- Custom dispatchers use `PostHog::MCP.input_requests`, `capture_input_required` and `capture_tool_call(input_responses:)`. A question passed to `capture_tool_call` logs one warning and sends nothing.
