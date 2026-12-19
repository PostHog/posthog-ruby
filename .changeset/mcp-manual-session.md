---
"posthog-ruby": minor
---

Every event `PostHog::MCP::Client` sends now carries a `$session_id`: the `session_id` you pass, or else a fresh one of its own, which also becomes the anonymous `distinct_id` in place of `"anonymous"`. `capture_tool_call` takes `client_name:`, sends it as `$mcp_client_name`, and groups a call by the conversation id that a recognized client puts in `request_meta:`, such as ChatGPT's `openai/session`. `capture_missing_capability` no longer sends the `parameters:` it is given as `$mcp_parameters`.
