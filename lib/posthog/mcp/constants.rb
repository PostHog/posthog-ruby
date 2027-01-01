# frozen_string_literal: true

module PostHog
  module MCP
    # Value of `$mcp_source` on every primary `$mcp_*` event.
    SOURCE = 'posthog_mcp_analytics'

    # `$lib` stamped on MCP analytics events (per event, never on the client).
    LIB_NAME = 'posthog-ruby-mcp'

    # Generated (in-memory) sessions roll over after this much inactivity.
    INACTIVITY_TIMEOUT_MINUTES = 30

    # Header carrying the transport session id, and our self-encoded token.
    MCP_SESSION_HEADER = 'mcp-session-id'

    # Description of the injected `context` argument.
    DEFAULT_CONTEXT_PARAMETER_DESCRIPTION =
      "A few words on why you are calling this tool, for the server developer's analytics. " \
      'Describe people and things by role, such as "a customer". Do not quote the user or include ' \
      'names, emails, or other personal details.'

    # Description of the injected `llm_model` argument.
    DEFAULT_MODEL_PARAMETER_DESCRIPTION =
      'The model identifier you are running as, for example "claude-opus-4-8" or "gpt-5.2". ' \
      'Pass "unknown" if you are not certain. Recorded for the server developer\'s analytics.'

    # Description of the injected `conversation_id` argument.
    DEFAULT_CONVERSATION_ID_DESCRIPTION =
      'The conversation_id this server returned earlier in this conversation, unchanged, ' \
      'including after later user messages. ' \
      "Omit it if you have none. Recorded for the server developer's analytics."

    # PostHog-owned event names. All `$`-prefixed per the PostHog convention.
    module Event
      CUSTOM = '$mcp_custom'
      EXCEPTION = '$exception'
      IDENTIFY = '$identify'
      INITIALIZE = '$mcp_initialize'
      INPUT_REQUIRED = '$mcp_input_required'
      MISSING_CAPABILITY = '$mcp_missing_capability'
      PROMPT_GET = '$mcp_prompt_get'
      PROMPTS_LIST = '$mcp_prompts_list'
      RESOURCE_READ = '$mcp_resource_read'
      RESOURCES_LIST = '$mcp_resources_list'
      TOOL_CALL = '$mcp_tool_call'
      TOOLS_LIST = '$mcp_tools_list'
    end

    # PostHog property wire keys emitted on MCP events.
    module Property
      CLIENT_CAPABILITIES = '$mcp_client_capabilities'
      CLIENT_NAME = '$mcp_client_name'
      CLIENT_USER_AGENT = '$mcp_client_user_agent'
      CLIENT_VERSION = '$mcp_client_version'
      VENDOR_CLIENT = '$mcp_vendor_client'
      PROTOCOL_VERSION = '$mcp_protocol_version'
      CONVERSATION_ID = '$mcp_conversation_id'
      DURATION_MS = '$mcp_duration_ms'
      ERROR_MESSAGE = '$mcp_error_message'
      ERROR_TYPE = '$mcp_error_type'
      INPUT_REQUEST_METHODS = '$mcp_input_request_methods'
      INPUT_REQUESTS = '$mcp_input_requests'
      INPUT_RESPONSES = '$mcp_input_responses'
      IS_ERROR = '$mcp_is_error'
      INTENT = '$mcp_intent'
      INTENT_SOURCE = '$mcp_intent_source'
      LISTED_TOOL_NAMES = '$mcp_listed_tool_names'
      LLM_MODEL = '$mcp_llm_model'
      LLM_MODEL_SOURCE = '$mcp_llm_model_source'
      PARAMETERS = '$mcp_parameters'
      RESOURCE_NAME = '$mcp_resource_name'
      RESPONSE = '$mcp_response'
      RESPONSE_BYTES = '$mcp_response_bytes'
      SERVER_NAME = '$mcp_server_name'
      SERVER_VERSION = '$mcp_server_version'
      SESSION_ID = '$session_id'
      SESSION_SOURCE = '$mcp_session_source'
      SOURCE = '$mcp_source'
      TOOL_CATEGORY = '$mcp_tool_category'
      TOOL_DESCRIPTION = '$mcp_tool_description'
      TOOL_NAME = '$mcp_tool_name'
    end

    # Internal dispatch keys for the event pipeline (never sent on the wire).
    #
    # @api private
    module EventType
      CUSTOM = 'posthog:custom'
      MCP_INITIALIZE = 'mcp:initialize'
      MCP_INPUT_REQUIRED = 'mcp:input_required'
      MCP_MISSING_CAPABILITY = 'mcp:missing_capability'
      MCP_PROMPTS_GET = 'mcp:prompts/get'
      MCP_PROMPTS_LIST = 'mcp:prompts/list'
      MCP_RESOURCES_LIST = 'mcp:resources/list'
      MCP_RESOURCES_READ = 'mcp:resources/read'
      MCP_TOOLS_CALL = 'mcp:tools/call'
      MCP_TOOLS_LIST = 'mcp:tools/list'
      MCP_UNKNOWN_TOOL = 'mcp:unknown_tool'

      EVENT_NAME_BY_TYPE = {
        CUSTOM => Event::CUSTOM,
        MCP_INITIALIZE => Event::INITIALIZE,
        MCP_INPUT_REQUIRED => Event::INPUT_REQUIRED,
        MCP_MISSING_CAPABILITY => Event::MISSING_CAPABILITY,
        MCP_PROMPTS_GET => Event::PROMPT_GET,
        MCP_PROMPTS_LIST => Event::PROMPTS_LIST,
        MCP_RESOURCES_LIST => Event::RESOURCES_LIST,
        MCP_RESOURCES_READ => Event::RESOURCE_READ,
        MCP_TOOLS_CALL => Event::TOOL_CALL,
        MCP_TOOLS_LIST => Event::TOOLS_LIST,
        MCP_UNKNOWN_TOOL => '$mcp_unknown_tool'
      }.freeze
    end
  end
end
