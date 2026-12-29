---
'posthog-ruby': patch
---

Declare `base64` and `logger` as dependencies. Without them in the app's own bundle, `require 'posthog/mcp'` failed on Ruby 3.4, and `require 'posthog'` failed on Ruby 4.0.
