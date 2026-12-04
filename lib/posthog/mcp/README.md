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
| `capture_parameters` | No event carries `$mcp_parameters`. Argument names, intent, model and conversation id are still captured. |
| `capture_responses` | No event carries `$mcp_response`, including the content of an `isError` result. |
| `capture_error_messages` | `$mcp_error_message` and the `$exception` value are `Tool <name> returned an error`, or `tools/list returned an error` and the like for a failed listing or resource read. The failure and `$mcp_error_type` are still captured. |

An option that is off skips the work, not only the property: the SDK does not
copy, sanitize or truncate that payload, so a large result adds nothing to the
call. `before_send` runs after that work, so use it to edit a payload you still
want and these options to leave one out. When a raised error is captured, the
exception object is still read for its type and stack, but its message is not sent.

A tool error often repeats its arguments, and an `isError` result's content is
part of `$mcp_response`. To keep argument values out of failures, turn all three
off. `PostHog::MCP::Client` takes `capture_error_messages: false` too; it sends
the parameters and response you pass, so leave those out of the capture calls.

## Layout

| File | What it does |
|---|---|
| `mcp.rb` (parent dir) | `PostHog::MCP.instrument` and the public helpers |
| `server_extension.rb` | Prepended onto `MCP::Server` and the Streamable HTTP transport |
| `instrumentation.rb` | Per-request dispatch: intent, identity, sessions, recording |
| `session.rb`, `client_conversation.rb` | Session resolution and the clients whose `_meta` conversation ids it reads |
| `client.rb` | `PostHog::MCP::Client` for custom dispatchers |
| `rack_middleware.rb` | `Mcp-Session-Id` tokens for a custom Rack stack |
| `sanitization.rb`, `truncation.rb` | Redaction and payload budgets |

Runnable example: [`examples/mcp_server.rb`](../../../examples/mcp_server.rb). Specs:
`spec/posthog/mcp/`.
