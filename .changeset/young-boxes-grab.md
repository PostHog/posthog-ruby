---
'posthog-ruby': patch
'posthog-rails': patch
---

Send events still in the queue, for up to 5 seconds, when a Ruby process ends without calling `shutdown`. This also covers `exit`, SIGTERM and SIGINT. If PostHog can't be reached, a process with queued events can take up to 5 seconds longer to end. Call `shutdown` yourself to wait longer.

Rails apps now wait at most 5 seconds for PostHog events when the process ends. Before, an app that couldn't reach PostHog could hang for more than a minute. On a slow network, events not sent in that time are lost. Call `PostHog.flush` at the end of your script or job to wait for all of them.
