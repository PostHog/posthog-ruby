---
'posthog-ruby': patch
---

Send events still in the queue, for up to 5 seconds, when a Ruby process ends without calling `shutdown`. This also covers `exit`, SIGTERM and SIGINT. If PostHog can't be reached, a process with queued events can take up to 5 seconds longer to end. Call `shutdown` yourself to wait longer.
