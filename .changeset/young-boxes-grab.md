---
'posthog-ruby': patch
'posthog-rails': patch
---

Send events still in the queue, for up to 5 seconds, when a Ruby process ends without calling `shutdown`. This also covers `exit`, SIGTERM and SIGINT. If PostHog can't be reached, a process with queued events can take up to 5 seconds longer to end. Call `shutdown` yourself to wait longer. `shutdown(timeout:)` now returns within its timeout instead of waiting up to one more second for the worker to stop.

Set `test_mode: true` in your test suite. The exit flush runs after WebMock is turned off, so queued test events would otherwise be sent to PostHog.

A forked child no longer sends events its parent queued before the fork, so they aren't sent twice. Call `flush` before `Process.daemon`, or before a fork when the parent then exits with `exit!`.

Rails apps now wait at most 5 seconds in total for PostHog events when the process ends, however many clients they use. Before, an app that couldn't reach PostHog could hang for more than a minute. On a slow network, events not sent in that time are lost. Call `PostHog.flush` at the end of your script or job to wait for all of them.
