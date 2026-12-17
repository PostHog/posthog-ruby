---
"posthog-ruby": patch
---

`PostHog::MCP` attributes each request to the identity its `identify` callback resolves for that request. A session's cached properties and groups now carry over only to the same `distinct_id`, and a request whose `identify` returns nil or raises stays anonymous instead of inheriting the session's earlier identity. Before, a second account that echoed the first account's conversation handle got the first account's `$set` properties, or was attributed to the first account outright.
