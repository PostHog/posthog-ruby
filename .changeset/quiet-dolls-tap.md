---
'posthog-ruby': patch
---

`get_remote_config_payload` now answers with the payload PostHog holds for the flag, and nothing else. It gives the decoded payload, parsing a body that decodes to a JSON string once more and returning a string that is not JSON unchanged, so a flag whose payload is an object or an array comes back as that object or array rather than as its JSON text. A decoded object no longer carries an added `:status` key. A flag with no payload, which PostHog answers with status 200 and an empty body, gives `nil` without logging a failure, instead of the `{ error: 'Invalid JSON response', ... }` hash it returned before. A non-2xx status, and a request that does not complete, give `nil` and a logged error rather than a decoded error body or a raised exception. A client with no secret key, or one whose secret key or project API key is empty or only whitespace, logs and gives `nil` without sending a request. Each call still sends exactly one request and is never retried.
