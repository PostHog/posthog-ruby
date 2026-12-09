---
'posthog-ruby': patch
---

`PostHog::MCP.instrument` now logs a warning when the installed `mcp` gem is older than the supported minimum (1.4). Instrumentation still proceeds.
