# PostHog MCP analytics for Ruby

Product analytics for [Model Context Protocol](https://modelcontextprotocol.io) servers built on the
official Ruby [`mcp`](https://rubygems.org/gems/mcp) gem. Wrap an `MCP::Server` so every tool call,
agent intent, handshake, listing, prompt, resource read, and failure is captured to PostHog.

**Documentation: https://posthog.com/docs/mcp-analytics** — setup, every option, the event and
property catalog, sessions on stateless/multi-pod servers, conversation ids, intent, identifying
users, privacy, and custom dispatchers. That's the single source of truth; this directory
deliberately keeps no second copy of it.

Install is just `gem 'posthog-ruby'`. `PostHog::MCP.instrument` needs the `mcp` gem (`>= 1.4`) at
runtime, but anyone wrapping a server already has it. `PostHog::MCP::Client` (custom dispatchers)
needs nothing beyond `posthog-ruby`.

## Ruby-specific notes

These are the few things that differ from what the docs describe for the other SDKs.

* **`$lib` is per event.** MCP events report `$lib: "posthog-ruby-mcp"` while the client you pass in
  keeps its own identity (`posthog-ruby` or `posthog-rails`) for everything else it sends, so
  instrumenting a server inside a Rails app doesn't relabel the app's other events.
* **Truncation is tighter.** Events are truncated to fit the core client's 32KB per-message limit,
  because posthog-ruby drops larger messages at batch time - truncating harder beats losing the
  event.
* **Composed schemas are left alone.** A tool whose `input_schema` is `oneOf`/`allOf`/`anyOf` or a
  `$ref` has nothing injected into it and nothing stripped from its calls.
* **A session answers an older client's round.** When a tool asks for input (`input_required`) and the
  client is on a revision before 2026-07-28, the `mcp` gem asks through the session and runs the tool
  again, so it stays one `$mcp_tool_call`. Without a session, or when the gem gives up, it is a failed
  call with `$mcp_error_type: "input_required"`.
* **A custom dispatcher picks the event.** `PostHog::MCP.input_requests(result)` returns a Hash for a
  round and nil for anything else. Pass it, and the client's `inputResponses`, as you received them:
  the SDK masks the questions, drops pre-filled form values, and keeps only what the user chose. A round
  passed to `capture_tool_call` logs one warning and sends nothing, or the failed call without it when
  `is_error` is set.

  ```ruby
  requests = PostHog::MCP.input_requests(result)
  if requests
    posthog.capture_input_required(name, input_requests: requests, input_responses: params[:inputResponses],
                                         request_meta: params[:_meta])
  else
    posthog.capture_tool_call(name, input_responses: params[:inputResponses], request_meta: params[:_meta])
  end
  ```
* **A custom dispatcher passes each request's `_meta`.** Every `PostHog::MCP::Client` capture method for a
  client request takes `request_meta:`. Pass the request's `_meta` as the client sent it, reserved
  `io.modelcontextprotocol/` keys included, with String or Symbol keys: `$mcp_client_capabilities` is read
  from it and from nothing else. The `mcp` gem hands an instrumented server that `_meta` unchanged.
* **stdio servers own `$stdout`.** The integration's own messages go only to the `logger:` you pass
  (default: nowhere). Outside Rails, misconfiguration warnings and the core SDK's default logger go
  to stderr. Under Rails, warnings and SDK errors go to `Rails.logger`, so keep it (and any custom
  `PostHog::Logging.logger`) off stdout.

## Turn off payload capture

Tool arguments, results and error messages are captured by default. A server
whose tools carry data it must not send turns each one off:

```ruby
PostHog::MCP.instrument(
  server,
  posthog,
  capture_parameters: false,
  capture_responses: false,
  capture_error_messages: false
)
```

| Option | When `false` |
|--------|--------------|
| `capture_parameters` | No event carries `$mcp_parameters`, so argument names go too. Intent, model and conversation id are still captured. |
| `capture_responses` | No event carries `$mcp_response`, including the content of an `isError` result, except `$mcp_tools_list`, which keeps its result envelope (`nextCursor`, `ttlMs`, `cacheScope`) and never the tools. Each request in `$mcp_input_requests` keeps only its `method` and, for an elicitation, its `mode`. The size of a tool's result is still sent as `$mcp_response_bytes`, rounded up. |
| `capture_error_messages` | `$mcp_error_message` and the `$exception` value are `Tool <name> returned an error`, or `tools/list returned an error` and the like for a failed listing or resource read. The failure, `$mcp_error_type` and each stack frame's location are still captured, but not its source lines. |

An option that is off skips the work, not only the property: the SDK does not
copy, sanitize or truncate that payload, so a large result adds nothing to the
call. `before_send` runs after that work, so use it to edit a payload you still
want and these options to leave one out. When a raised error is captured, the
exception object is still read for its type and stack, but its message is not sent.

The size of a tool's result is the exception. `$mcp_tool_call` carries it as
`$mcp_response_bytes`: the UTF-8 bytes of the result's `content` and
`structuredContent` as JSON, before redaction and truncation. With
`capture_responses: false` the SDK still measures and sends it, rounded up to the
next multiple of 1,024 bytes. Delete the property in `before_send` to leave it
out. That removes the number, not the work of measuring it.

A tool error often repeats its arguments, and an `isError` result's content is
part of `$mcp_response`. To keep argument values out of failures, turn all three
off. `PostHog::MCP::Client` takes `capture_error_messages: false` too. It sends
the parameters and response you pass, so it raises `ArgumentError` for
`capture_parameters` and `capture_responses`: leave those out of the capture calls.
A value other than `true`, `false` or `nil` raises `ArgumentError`, so a setting read from an environment variable as `'false'` cannot leave a payload on.

## Layout

| File | What it does |
|---|---|
| `mcp.rb` (parent dir) | `PostHog::MCP.instrument` and the public helpers |
| `server_extension.rb` | Prepended onto `MCP::Server` and the Streamable HTTP transport |
| `instrumentation.rb` | Per-request dispatch: intent, identity, sessions, recording |
| `session.rb`, `client_conversation.rb` | Session resolution and the clients whose `_meta` conversation ids it reads |
| `client.rb` | `PostHog::MCP::Client` for custom dispatchers |
| `rack_middleware.rb` | `Mcp-Session-Id` tokens for a custom Rack stack |
| `input_required.rb` | Reads what a round asks and what the user chose |
| `response_size.rb` | Measures a tool's result for `$mcp_response_bytes` |
| `client_capabilities.rb` | The `$mcp_client_capabilities` tokens a request's `_meta` declares |
| `sanitization.rb`, `url_credentials.rb`, `truncation.rb` | Redaction and payload budgets |

Runnable example: [`examples/mcp_server.rb`](../../../examples/mcp_server.rb). Specs:
`spec/posthog/mcp/`.
