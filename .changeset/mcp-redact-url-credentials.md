---
'posthog-ruby': patch
---

MCP analytics now redacts credentials in URLs (the user info and fields such as `token` or `sig`) in tool responses, parameters, error messages, stack-frame source lines and intents.
