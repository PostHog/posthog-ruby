---
"posthog-ruby": minor
---

`PostHog::MCP` records the optional capabilities a request declares as `$mcp_client_capabilities`.

- The value is a sorted array of up to 32 tokens built from the keys of the request's `_meta["io.modelcontextprotocol/clientCapabilities"]`, such as `["elicitation", "elicitation.form", "sampling"]`. It is never built from the values.
- A request that declares an empty object sends `[]`. A request without the key, or with a value that is not an object, sends no property.
- Every event of a client request carries it, `$exception` never does, and parameter capture does not affect it.
- Custom dispatchers pass the request's `_meta` to any `PostHog::MCP::Client` capture method as `request_meta:`.
