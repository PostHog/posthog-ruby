---
"posthog-ruby": patch
---

Percent-encode the flag key in `get_remote_config_payload` so it stays one URL path segment. An empty, `.` or `..` flag key is logged and returns `nil` without sending a request.
