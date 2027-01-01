# frozen_string_literal: true

module PostHog
  module MCP
    # A {PostHog::Client} with first-class MCP analytics for custom dispatchers
    # (your own HTTP layer, no `MCP::Server` to wrap). The host resolves
    # identity and context per request and calls the capture methods directly;
    # events flow through the same sanitize -> truncate -> `$exception` fan-out
    # pipeline as {PostHog::MCP.instrument}. Does not need the `mcp` gem.
    #
    # @example
    #   posthog = PostHog::MCP::Client.new(api_key: 'phc_...', host: 'https://us.i.posthog.com')
    #   posthog.capture_tool_call('search_docs', duration_ms: 42, distinct_id: 'user_123')
    class Client < PostHog::Client
      # This client sends the parameters and response it is given, so it has no switch for them.
      PAYLOAD_OPTIONS = %i[capture_parameters capture_responses].freeze
      private_constant :PAYLOAD_OPTIONS

      # @param opts [Hash] {PostHog::Client} options plus:
      # @option opts [String] :missing_capability_tool_name name of the virtual tool (default `get_more_tools`)
      # @option opts [Boolean] :mcp_exception_autocapture emit a sibling `$exception` for failed calls (default true)
      # @option opts [Boolean] :capture_error_messages send the failure's text (default true)
      # @option opts [Boolean, ModelOptions] :capture_model capture the calling model (default true)
      def initialize(opts = {})
        opts = opts.transform_keys(&:to_sym)
        reject_payload_options(opts)
        @missing_capability_tool_name = opts.delete(:missing_capability_tool_name) || Tools::GET_MORE_TOOLS_NAME
        @mcp_exception_autocapture = opts.delete(:mcp_exception_autocapture) != false
        capture_model = opts.key?(:capture_model) ? opts.delete(:capture_model) : true
        @capture_model_option = Options.new(capture_model: capture_model).capture_model
        @mcp_options = Options.new(
          enable_exception_autocapture: @mcp_exception_autocapture,
          missing_capability_tool_name: @missing_capability_tool_name,
          capture_error_messages: opts.delete(:capture_error_messages)
        )
        super
        @mcp_sink = Sink.new(self)
      end

      # Capture a tool invocation. Emits `$mcp_tool_call` (+ `$exception` on error).
      #
      # Every event of this client carries a `$session_id`: the `session_id` you
      # pass, unchanged, or else a fresh one of its own. Pass your connection's id
      # on a one-client connection (stdio) so its calls group. A tool call whose
      # `request_meta` carries a conversation id from a client that
      # `client_user_agent` or `client_name` recognizes, such as ChatGPT's
      # `openai/session`, is grouped by that id instead.
      #
      # @param input_responses [Hash, nil] the request's `inputResponses`, as the
      #   client sent them, when it answers an `input_required` round. Only each
      #   answer's `action` is captured, never its content.
      # @param request_meta [Hash, nil] the request's `_meta`, as the client sent it,
      #   reserved keys included. Sets `$mcp_client_capabilities` from the capabilities
      #   it declares; the same keyword is on every capture method for a client request.
      # @param client_name [String, nil] the client's `initialize` `clientInfo` name
      # @param response [Object, nil] the tool's result. A round is not a tool call,
      #   so use {#capture_input_required} for it. Passed here, it logs one warning
      #   and sends nothing, or the failed call without it when `is_error` is set.
      #   The size of its `content` and `structuredContent` is sent as
      #   `$mcp_response_bytes`, so pass the tool's own result, without anything
      #   added for delivery, such as a conversation handle.
      # @return [void]
      def capture_tool_call(tool_name, intent: nil, intent_source: nil, parameters: nil, response: nil,
                            duration_ms: nil, is_error: false, error: nil, error_type: nil, category: nil,
                            tool_description: nil, protocol_version: nil, distinct_id: nil, session_id: nil,
                            client_user_agent: nil, vendor_client: nil, set_properties: nil, groups: nil,
                            properties: nil, timestamp: nil, llm_model: nil, llm_model_source: nil,
                            input_responses: nil, request_meta: nil, client_name: nil)
        if InputRequired.requests(response)
          warn_round_as_tool_call
          return unless is_error

          response = nil
        end
        error = nil if InputRequired.requests(error)
        conversation = ClientConversation.read(ClientConversation.recognize(client_user_agent, client_name),
                                               request_meta)
        session_id = Session.derive_session_id_from_conversation(conversation) if conversation
        event = base_event(EventType::MCP_TOOLS_CALL, distinct_id, session_id, set_properties, groups, properties,
                           timestamp, client_user_agent, vendor_client, request_meta,
                           session_source: conversation ? 'client_metadata' : nil)
        event['client_name'] = client_name
        event['resource_name'] = tool_name
        event['tool_description'] = tool_description
        event['tool_category'] = category
        event['protocol_version'] = protocol_version
        event['parameters'] = parameters
        event['response'] = response
        event['response_bytes'] = ResponseSize.measure(response)
        event['duration'] = duration_ms
        event['is_error'] = is_error == true
        event['error_type'] = error_type
        event['input_responses'] = InputRequired.choices(input_responses)
        apply_intent(event, intent, intent_source)
        apply_model(event, llm_model, llm_model_source)
        if is_error
          event['error'] =
            Exceptions.capture_exception(error.nil? ? "Tool #{tool_name} returned an error" : error)
        end
        emit(event)
      end

      # Capture the connection handshake. Emits `$mcp_initialize`.
      #
      # @return [void]
      def capture_initialize(client_name: nil, client_version: nil, protocol_version: nil, parameters: nil,
                             response: nil, duration_ms: nil, distinct_id: nil, session_id: nil,
                             client_user_agent: nil, vendor_client: nil, set_properties: nil, groups: nil,
                             properties: nil, timestamp: nil, request_meta: nil)
        event = base_event(EventType::MCP_INITIALIZE, distinct_id, session_id, set_properties, groups, properties,
                           timestamp, client_user_agent, vendor_client, request_meta)
        event['client_name'] = client_name
        event['client_version'] = client_version
        event['protocol_version'] = protocol_version
        event['parameters'] = parameters
        event['response'] = response
        event['duration'] = duration_ms
        emit(event)
      end

      # Capture a `tools/list` response. Emits `$mcp_tools_list` with `$mcp_listed_tool_names`.
      #
      # @return [void]
      def capture_tools_list(tool_names: nil, parameters: nil, response: nil, duration_ms: nil, is_error: false,
                             error: nil, error_type: nil, protocol_version: nil, distinct_id: nil, session_id: nil,
                             client_user_agent: nil, vendor_client: nil, set_properties: nil, groups: nil,
                             properties: nil, timestamp: nil, request_meta: nil)
        event = base_event(EventType::MCP_TOOLS_LIST, distinct_id, session_id, set_properties, groups, properties,
                           timestamp, client_user_agent, vendor_client, request_meta)
        event['listed_tool_names'] = tool_names
        event['protocol_version'] = protocol_version
        event['parameters'] = parameters
        event['response'] = response
        event['duration'] = duration_ms
        event['is_error'] = is_error == true
        event['error_type'] = error_type
        event['error'] = Exceptions.capture_exception(error.nil? ? 'tools/list failed' : error) if is_error
        emit(event)
      end

      # Capture an `input_required` round: the tool asked the client for more
      # input instead of returning its result. Emits `$mcp_input_required`. Use
      # it instead of {#capture_tool_call} when {PostHog::MCP.input_requests}
      # returns a Hash; the retry that completes the call is the tool call.
      #
      # @param input_requests [Hash, nil] the round's `inputRequests`. Personal
      #   data in each `message` is redacted, credentials are redacted everywhere,
      #   and pre-filled form values are dropped.
      # @param input_responses [Hash, nil] the request's `inputResponses`, as the
      #   client sent them, when the request answers a round and the tool asks again
      # @return [void]
      def capture_input_required(tool_name, input_requests: nil, input_responses: nil, parameters: nil,
                                 duration_ms: nil, protocol_version: nil, distinct_id: nil, session_id: nil,
                                 client_user_agent: nil, vendor_client: nil, set_properties: nil, groups: nil,
                                 properties: nil, timestamp: nil, request_meta: nil)
        event = base_event(EventType::MCP_INPUT_REQUIRED, distinct_id, session_id, set_properties, groups,
                           properties, timestamp, client_user_agent, vendor_client, request_meta)
        event['resource_name'] = tool_name
        event['protocol_version'] = protocol_version
        event['parameters'] = parameters
        event['duration'] = duration_ms
        requests = InputRequired.normalize_requests(input_requests)
        event['input_requests'] = requests
        event['input_request_methods'] = InputRequired.methods_of(requests)
        event['input_responses'] = InputRequired.choices(input_responses)
        emit(event)
      end

      # Capture a `get_more_tools` call as a missing-capability report. Emits
      # `$mcp_missing_capability` with the agent's description as `$mcp_intent`.
      #
      # `parameters` is accepted for compatibility and not sent: the report is
      # already the event's `$mcp_intent`.
      #
      # @return [void]
      def capture_missing_capability(context: nil, parameters: nil, protocol_version: nil, distinct_id: nil, # rubocop:disable Lint/UnusedMethodArgument
                                     session_id: nil, client_user_agent: nil, vendor_client: nil,
                                     set_properties: nil, groups: nil, properties: nil, timestamp: nil,
                                     llm_model: nil, llm_model_source: nil, request_meta: nil)
        event = base_event(EventType::MCP_MISSING_CAPABILITY, distinct_id, session_id, set_properties, groups,
                           properties, timestamp, client_user_agent, vendor_client, request_meta)
        event['resource_name'] = @missing_capability_tool_name
        event['protocol_version'] = protocol_version
        apply_intent(event, context, 'context_parameter')
        apply_model(event, llm_model, llm_model_source)
        emit(event)
      end

      # Inject the `context` and `llm_model` arguments into
      # every tool descriptor (Hash with `inputSchema`) so agents state their intent,
      # and optionally append the `get_more_tools` virtual tool. Returns a new Array
      # of new Hashes. A tool whose schema is composed (oneOf/allOf/anyOf) or a
      # `$ref` is passed through untouched. Pass `capture_model: false` here or
      # to {#initialize} to disable model capture for this client, including
      # extraction from later tool calls.
      #
      # @param tools [Array<Hash>] `tools/list` entries
      # @return [Array<Hash>]
      def prepare_tool_list(tools, context: true, report_missing: false, capture_model: @capture_model_option)
        options = Options.new(context: context, capture_model: capture_model)
        @capture_model_option = false unless options.capture_model_enabled?
        options = Options.new(context: context, capture_model: false) if @capture_model_option == false
        prepared = tools.map do |tool|
          next tool unless tool.is_a?(Hash) && (options.context_enabled? || options.capture_model_enabled?)

          name = SchemaMutation.fetch(tool, :name) || 'unknown'
          next tool if name == @missing_capability_tool_name

          schema = SchemaMutation.fetch(tool, :inputSchema)
          if options.context_enabled?
            schema = SchemaMutation.add_context_parameter(schema, tool_name: name,
                                                                  description: options.context_description)
          end
          if options.capture_model_enabled?
            schema = SchemaMutation.add_model_parameter(schema, tool_name: name,
                                                                description: options.model_description)
          end
          tool.merge(SchemaMutation.key_for(tool, :inputSchema) => schema)
        end
        if report_missing && prepared.none? { |t| SchemaMutation.fetch(t, :name) == @missing_capability_tool_name }
          prepared << Tools.descriptor(@missing_capability_tool_name, options)
        end
        prepared
      end

      # Pull the agent's intent off the `context` argument and its self-reported
      # model off `llm_model`, strip the arguments this integration injected, and
      # flag the `get_more_tools` virtual tool. Hand `intent`/`intent_source` and
      # `llm_model`/`llm_model_source` straight to {#capture_tool_call}.
      #
      # Pass the tool's own `inputSchema` (the same Hash you handed to
      # {#prepare_tool_list}) so a field the tool declares itself is left in
      # `args` and never read as analytics: only an injected argument is stripped
      # and reported. A composed (oneOf/allOf/anyOf) or `$ref` schema is never
      # injected into, so its fields are the tool's own and are left alone too.
      # Without the schema there is no way to tell the two apart, so the injected
      # names are always stripped.
      #
      # @param name [String] tool name
      # @param args [Hash, nil] the call's arguments
      # @param input_schema [Hash, nil] the tool's raw `inputSchema`
      # @return [PreparedToolCall]
      def prepare_tool_call(name, args = nil, input_schema: nil)
        intent = tool_declares?(input_schema, 'context') ? nil : Intent.normalize(argument(args, 'context'))
        model = if @capture_model_option == false || tool_declares?(input_schema, ModelCapture::PARAM_NAME)
                  nil
                else
                  ModelCapture.normalize(argument(args, ModelCapture::PARAM_NAME))
                end
        PreparedToolCall.new(
          args: strip_injected(args, input_schema),
          intent: intent,
          intent_source: intent ? 'context_parameter' : nil,
          llm_model: model,
          llm_model_source: model ? 'self_reported' : nil,
          is_missing_capability: name == @missing_capability_tool_name
        )
      end

      private

      def reject_payload_options(opts)
        option = PAYLOAD_OPTIONS.find { |name| opts.key?(name) }
        return unless option

        raise ArgumentError, "#{option} is not an option of PostHog::MCP::Client: leave out what it should not send"
      end

      def warn_round_as_tool_call
        return if @warned_round_as_tool_call

        @warned_round_as_tool_call = true
        Log.warn(@mcp_options, 'capture_tool_call was given a result that asks the user for input, which is not a ' \
                               'tool call, so the result was not sent. Use capture_input_required for it instead.')
      end

      def base_event(event_type, distinct_id, session_id, set_properties, groups, properties, timestamp,
                     client_user_agent, vendor_client, request_meta, session_source: nil)
        session_source ||= session_id.is_a?(String) && !session_id.empty? ? 'transport' : 'generated'
        session_id = Session.new_session_id if session_source == 'generated'
        event = {
          'event_type' => event_type,
          'session_id' => session_id,
          'session_source' => session_source,
          'timestamp' => timestamp || Time.now.utc,
          'properties' => properties,
          'groups' => groups,
          'client_user_agent' => client_user_agent,
          'vendor_client' => vendor_client
        }
        event['identify_actor_given_id'] = distinct_id if distinct_id.is_a?(String) && !distinct_id.empty?
        event['identify_actor_data'] = set_properties if set_properties.is_a?(Hash) && !set_properties.empty?
        capabilities = ClientCapabilities.from_meta(request_meta)
        event['client_capabilities'] = capabilities unless capabilities.nil?
        event
      end

      def apply_model(event, llm_model, source)
        return if @capture_model_option == false

        model = ModelCapture.normalize(llm_model)
        return unless model

        event['llm_model'] = model
        event['llm_model_source'] = source || 'self_reported'
      end

      def apply_intent(event, intent, source)
        trimmed = intent.is_a?(String) ? intent.strip : ''
        return if trimmed.empty?

        event['user_intent'] = trimmed
        event['user_intent_source'] = source || 'context_parameter'
      end

      def emit(event)
        @mcp_sink.capture(event, @mcp_options)
        nil
      end

      # True when the argument belongs to the tool rather than to this layer: it
      # declares the field itself, or its schema is one we never inject into.
      def tool_declares?(input_schema, param)
        return false unless input_schema

        !SchemaMutation.injectable?(input_schema) || SchemaMutation.declares_param?(input_schema, param)
      end

      def argument(args, param)
        return nil unless args.is_a?(Hash)

        args[param.to_sym] || args[param]
      end

      def strip_injected(args, input_schema)
        return args unless args.is_a?(Hash)

        params = ['context']
        params << ModelCapture::PARAM_NAME unless @capture_model_option == false
        keys = params.reject { |param| tool_declares?(input_schema, param) }
                     .flat_map { |param| [param.to_sym, param] }
                     .select { |key| args.key?(key) }
        keys.empty? ? args : args.except(*keys)
      end
    end
  end
end
