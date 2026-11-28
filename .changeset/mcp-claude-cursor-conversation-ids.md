---
"posthog-ruby": minor
---

`PostHog::MCP` groups Claude, Cursor, and OpenAI hosted connector calls by the conversation id each client sends in `_meta` (`com.anthropic/session`, `gen_ai.conversation.id`, and `openai/session`), so their sessions survive with the injected `conversation_id` turned off. These clients still get a conversation handle when they send no id.
