# frozen_string_literal: true

module PostHog
  module MCP
    # One JSON-RPC request's analytics lifecycle. Created by {ServerExtension}
    # around the dispatch lambda `MCP::Server#handle_request` returns, so it
    # sees the raw request, the params Hash the handler will receive (and may
    # strip injected arguments from it), the session, the result, and any
    # raised error. Everything it needs travels through its own instance
    # variables; nothing is read from the gem's `@instrumentation_data`.
    #
    # Analytics failures are logged and swallowed: the handler's result or
    # exception is always returned or re-raised unchanged.
    #
    # @api private
    class Instrumentation
      TRACKED_METHODS = {
        'initialize' => :initialize,
        'tools/list' => :tools_list,
        'tools/call' => :tools_call,
        'prompts/get' => :prompts_get,
        'prompts/list' => :prompts_list,
        'resources/read' => :resources_read,
        'resources/list' => :resources_list
      }.freeze

      GENERIC_EVENT_TYPES = {
        prompts_get: EventType::MCP_PROMPTS_GET,
        prompts_list: EventType::MCP_PROMPTS_LIST,
        resources_read: EventType::MCP_RESOURCES_READ,
        resources_list: EventType::MCP_RESOURCES_LIST
      }.freeze

      MODERN_PROTOCOL_REVISION = '2026-07-28'
      REVISION_SHAPE = /\A\d{4}-\d{2}-\d{2}\z/
      DRAFT_REVISION = 'draft'
      TOOLS_LIST_ENVELOPE_KEYS = %w[nextCursor ttlMs cacheScope].freeze
      META_CLIENT_INFO_KEY = 'io.modelcontextprotocol/clientInfo'
      META_PROTOCOL_VERSION_KEY = 'io.modelcontextprotocol/protocolVersion'
      INJECTED_PARAMS = ['context', ConversationId::PARAM_NAME, ModelCapture::PARAM_NAME].freeze

      # Passed as `actor:` by a caller that has no request identity to offer, and
      # is distinct from an explicit `nil` (a request that resolved to nobody).
      UNRESOLVED_ACTOR = Object.new.freeze
      INVOCATION_KEYS = %i[owner session_id session_source actor held held_bytes overflowed_held].freeze

      class << self
        def tracked?(method)
          TRACKED_METHODS.key?(method)
        end

        # Enrich an event with session/identity/server metadata and hand it to
        # the sink.
        #
        # @param actor [UserIdentity, nil, Object] the identity resolved for the
        #   request this event belongs to, pinned when the request started. Only
        #   {UNRESOLVED_ACTOR} falls back to the session-keyed cache, which a
        #   concurrent request on the same session may have moved on since.
        def capture_event(data, input, actor: UNRESOLVED_ACTOR)
          sink = data.sink
          return nil if sink.nil?

          session_id = input['session_id'] || data.session_id
          actor = (session_id ? data.identified_sessions.get(session_id) : nil) if actor.equal?(UNRESOLVED_ACTOR)
          timestamp = input['timestamp'] || Time.now.utc
          duration = input['duration']
          duration = (Time.now - timestamp) * 1000.0 if duration.nil? && input['timestamp']

          full = input.merge(
            'session_id' => session_id,
            'event_type' => input['event_type'] || EventType::CUSTOM,
            'timestamp' => timestamp,
            'duration' => duration,
            'server_name' => data.server_name,
            'server_version' => data.server_version,
            'identify_actor_given_id' => actor&.distinct_id,
            'identify_actor_data' => actor ? (actor.properties || {}) : {},
            'groups' => actor&.groups
          )
          sink.capture(full, data.options)
        end

        def monotonic_now
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        def legacy_era?(protocol_version)
          return true unless protocol_version.is_a?(String) && !protocol_version.empty?
          return false if protocol_version == DRAFT_REVISION

          !(REVISION_SHAPE.match?(protocol_version) && protocol_version >= MODERN_PROTOCOL_REVISION)
        end
      end

      def initialize(server, data, method:, request:, params:, session: nil, request_id: nil)
        @server = server
        @data = data
        @options = data.options
        @kind = TRACKED_METHODS.fetch(method)
        @method = method
        @request = request.is_a?(Hash) ? request : {}
        @params = params.is_a?(Hash) ? params : {}
        @session = session
        @request_id = request_id
        @scope = RequestScope.current
        @headers = @scope ? (@scope[:headers] || {}) : {}
        @token = SessionToken.decode(header_session_id)
        # Read before anything rebuilds `_meta`, from the params the gem hands the
        # handler, which hold the reserved keys as the client sent them. This
        # object lives for one request, so the value cannot reach another.
        @client_capabilities = ClientCapabilities.from_meta(envelope_meta)
        @data.http_transport_seen = true if http?
        @identified_in_request = {}
        @provisional_identity_session = nil
        @session_sources = {}
      end

      # Runs the wrapped handler and records the request.
      def dispatch(&handler)
        @start = self.class.monotonic_now
        return dispatch_kind(&handler) if @scope && !enclosing_invocation?

        # Only the Streamable HTTP transport publishes a scope. Opening one for
        # every other transport too (stdio, a custom dispatcher) means the session
        # settled before the tool body runs is the one {Analytics#capture} reads
        # inside it, whatever the request is anchored on.
        #
        # A dispatch a tool body makes synchronously gets its own scope too. The
        # enclosing invocation's session, identity and held events belong to it
        # alone, and a thread it spawned still holds that scope, so the nested
        # call must never write to it.
        enclosing = @scope
        RequestScope.with(headers: @headers, transport: enclosing ? enclosing[:transport] : :other) do |scope|
          @scope = scope
          dispatch_kind(&handler)
        ensure
          enclosing[:mint] = scope[:mint] if enclosing && scope[:mint]
        end
      end

      private

      def dispatch_kind(&)
        @client_conversation = safely { ClientConversation.read(client_row, envelope_meta) } if @kind == :tools_call
        safely { drop_client_conversation_key }
        case @kind
        when :tools_call then dispatch_tool_call(&)
        when :tools_list then dispatch_tools_list(&)
        when :initialize then dispatch_initialize(&)
        else dispatch_generic(&)
        end
      ensure
        safely { release_custom_events(@scope[:session_id]) }
        Session.end_tool_call(@data) if @kind == :tools_call && !http?
      end

      def enclosing_invocation?
        INVOCATION_KEYS.any? { |key| @scope.key?(key) }
      end

      # --- dispatchers -------------------------------------------------------

      def dispatch_tool_call
        Session.start_tool_call(@data) unless http?
        name = fetch(@params, :name)
        arguments = fetch(@params, :arguments)
        arguments = nil unless arguments.is_a?(Hash)
        original_arguments = arguments&.dup
        owned = safely([]) { owned_params_for(name) }
        stripped = safely({}) { strip_injected_arguments(arguments, owned) }
        # Resolution reads the stripped values, never `original_arguments`: only an
        # argument this layer injected is ours to interpret. A `conversation_id` or
        # `context` the tool declares itself stays application data and is left to it.
        handle_free = safely(false) { client_row&.handle_free }
        request = request_with_arguments(original_arguments)
        conversation_id, minted = safely([nil, false]) do
          ConversationId.resolve(@options.enable_conversation_id && !@client_conversation,
                                 stripped[ConversationId::PARAM_NAME], mint: !handle_free && !carries_session?)
        end
        anchored = minted ? nil : conversation_id

        if virtual_tool?(name)
          # Run the gem's own handler so validation, in-flight tracking and
          # cancellation behave exactly as for any other tool; only the event differs.
          safely { prime_session(request, anchored, hold_custom_events: minted) }
          begin
            result = yield
          rescue StandardError
            safely { record_missing_capability(name, original_arguments, request, anchored) }
            raise
          end
          result, cid = deliver_handle(result, name, conversation_id, minted, handle_free)
          safely { record_missing_capability(name, original_arguments, request, cid) }
          return result
        end

        if unregistered_tool?(name)
          begin
            result = yield
          ensure
            safely { record_unknown_tool(name, request, anchored) }
          end
          return result
        end

        safely { prime_session(request, anchored, hold_custom_events: minted) }
        begin
          result = yield
        rescue StandardError => e
          safely do
            session_id = prepare_request(request, conversation_id: anchored)
            record_tool_call(session_id, name, request, error: e, conversation_id: anchored, stripped: stripped,
                                                        error_type: refused_round_error_type)
          end
          raise
        end

        input_requests = safely { InputRequired.requests(result) }
        unless input_requests.nil?
          # A round cannot carry a minted handle, and the retry that ends the call is the tool call.
          safely do
            session_id = prepare_request(request, conversation_id: anchored)
            if legacy_revision?
              record_tool_call(session_id, name, request, error: InputRequired::LEGACY_MESSAGE,
                                                          conversation_id: anchored, stripped: stripped,
                                                          error_type: InputRequired::ERROR_TYPE)
            else
              record_input_required(session_id, name, request, input_requests, anchored)
            end
          end
          return result
        end

        # The event records the result the tool returned. The handle delivered
        # below is unique per conversation, so `$mcp_response` read off the
        # delivered result would carry it, and an error read off it would give
        # every identical failure a different `$mcp_error_message`.
        tool_result = result
        result, cid = deliver_handle(result, name, conversation_id, minted, handle_free)

        safely do
          session_id = prepare_request(request, conversation_id: cid)
          release_custom_events(session_id)
          record_tool_call(session_id, name, request, result: tool_result, conversation_id: cid, stripped: stripped)
        end
        result
      end

      # Mirror the handle into `structuredContent` where the listing declared it, and
      # add a minted one to the result's content, folded into a lone JSON-object text
      # block or appended as a block of its own. A minted handle anchors the call only
      # once a result carries it, in either form.
      #
      # @return [Array(Object, String), Array(Object, nil)] `[result, conversation_id the call records]`
      def deliver_handle(result, name, conversation_id, minted, handle_free)
        return [result, minted ? nil : conversation_id] if no_response?(result) || conversation_id.nil?

        delivered = false
        safely do
          if @data.tool_output_instructions[name] && !handle_free
            result, delivered = ConversationId.mirror_instructions(result, conversation_id)
          end
          if minted
            with_prompt_back = ConversationId.inject_prompt_back(result, conversation_id)
            delivered ||= !with_prompt_back.equal?(result)
            result = with_prompt_back
          end
        end
        [result, minted && !delivered ? nil : conversation_id]
      end

      def dispatch_tools_list
        result = begin
          yield
        rescue StandardError => e
          safely { record_tools_list(prepare_request(@request), names: [], error: e) }
          raise
        end

        return result if no_response?(result)

        names = []
        empty = false
        safely do
          tools = fetch(result, :tools)
          if tools.is_a?(Array)
            names = tools.map { |tool| fetch(tool, :name) }.compact
            empty = tools.empty?
            advertise_handle = !client_row&.handle_free
            mutated = tools.map { |tool| mutate_tool(tool, advertise_handle) }
            result = result.merge(SchemaMutation.key_for(result, :tools) => mutated)
          end
        end

        safely do
          session_id = prepare_request(@request)
          record_tools_list(session_id, names: names, response: tools_list_envelope(result), empty: empty)
        end
        result
      end

      # `resultType` is a lifecycle discriminator the gem stamps on every modern-wire reply, not envelope data.
      # With `capture_responses` off only paging and cache members are kept, so custom members like `_meta` stay out.
      def tools_list_envelope(result)
        return nil unless result.is_a?(Hash)

        envelope = result.reject do |key, value|
          value.nil? || %w[tools resultType].include?(key.to_s) ||
            (!@options.capture_responses && !TOOLS_LIST_ENVELOPE_KEYS.include?(key.to_s))
        end
        envelope unless envelope.empty?
      end

      def dispatch_initialize
        client_info = fetch(@params, :clientInfo)
        client_name = client_info.is_a?(Hash) ? fetch(client_info, :name) : nil
        client_version = client_info.is_a?(Hash) ? fetch(client_info, :version) : nil
        requested_version = fetch(@params, :protocolVersion)

        result = begin
          yield
        rescue StandardError => e
          safely do
            session_id = prepare_request(@request)
            record_initialize(session_id, client_name, client_version, requested_version, error: e)
          end
          raise
        end

        safely do
          negotiated = (result.is_a?(Hash) ? fetch(result, :protocolVersion) : nil) || requested_version
          minted = mint_session_token(client_name, client_version, negotiated, requested_version)
          session_id = prepare_request(@request, token: minted)
          record_initialize(session_id, client_name, client_version, negotiated, response: result)
        end
        result
      end

      def dispatch_generic
        result = begin
          yield
        rescue StandardError => e
          safely { record_generic(prepare_request(@request), error: e) }
          raise
        end
        safely { record_generic(prepare_request(@request), result: result) }
        result
      end

      # --- recording ---------------------------------------------------------

      def record_tool_call(session_id, name, request, result: nil, error: nil, conversation_id: nil, stripped: {},
                           error_type: nil)
        event = base_event(EventType::MCP_TOOLS_CALL, session_id, request)
        event['resource_name'] = name
        event['tool_description'] = @data.tool_descriptions[name]
        event['tool_category'] = @data.tool_categories[name]
        event['parameters'] = captured_parameters(request)
        event['input_responses'] = input_choices
        event['conversation_id'] = conversation_id
        event['is_error'] = false

        intent = Intent.resolve(@data, request, extra, stripped['context'])
        if intent
          event['user_intent'] = intent[0]
          event['user_intent_source'] = intent[1]
        end
        if @options.capture_model_enabled?
          model = ModelCapture.resolve(request, stripped[ModelCapture::PARAM_NAME])
          if model
            event['llm_model'] = model[0]
            event['llm_model_source'] = model[1]
          end
        end

        if error
          event['is_error'] = true
          event['error'] = captured_error(error)
          event['error_type'] = error_type
        elsif !result.nil? && !no_response?(result)
          event['response'] = captured_response(result)
          event['response_bytes'] = ResponseSize.measure(result, exact: @options.capture_responses)
          if tool_result_error?(result)
            event['is_error'] = true
            event['error'] = captured_error(result)
          end
        end

        finish_event(event, request)
      end

      def record_missing_capability(name, arguments, request, conversation_id)
        session_id = prepare_request(request, conversation_id: conversation_id)
        release_custom_events(session_id)
        event = base_event(EventType::MCP_MISSING_CAPABILITY, session_id, request)
        event.delete('duration')
        event['resource_name'] = name
        event['conversation_id'] = conversation_id
        context = arguments.is_a?(Hash) ? (arguments[:context] || arguments['context']) : nil
        if context.is_a?(String) && !context.strip.empty?
          event['user_intent'] = context.strip
          event['user_intent_source'] = 'context_parameter'
        end
        if @options.capture_model_enabled?
          model = ModelCapture.resolve(request, self_reported_model(arguments))
          if model
            event['llm_model'] = model[0]
            event['llm_model_source'] = model[1]
          end
        end
        finish_event(event, request)
      end

      def record_unknown_tool(name, request, conversation_id)
        session_id = prepare_request(request, conversation_id: conversation_id)
        event = base_event(EventType::MCP_UNKNOWN_TOOL, session_id, request)
        event['conversation_id'] = conversation_id
        event.delete('duration')
        # Without the URL pass, which runs last: {Sanitization.sanitize_event} applies it to every name.
        event['resource_name'] = Sanitization.redact_pii(Sanitization.sanitize_string(name))
        finish_event(event, request)
      end

      def record_input_required(session_id, name, request, input_requests, conversation_id)
        event = base_event(EventType::MCP_INPUT_REQUIRED, session_id, request)
        event['resource_name'] = name
        event['conversation_id'] = conversation_id
        event['parameters'] = captured_parameters(request)
        input_requests = InputRequired.without_content(input_requests) unless @options.capture_responses
        event['input_requests'] = input_requests
        event['input_request_methods'] = InputRequired.methods_of(input_requests)
        event['input_responses'] = input_choices
        finish_event(event, request)
      end

      # What the user chose in the round before, when this request is its retry.
      def input_choices
        InputRequired.choices(fetch(@params, :inputResponses))
      end

      # The virtual tool declares `llm_model` itself, so the argument is never
      # stripped and is read straight off the call.
      def self_reported_model(arguments)
        return nil unless arguments.is_a?(Hash)

        arguments[ModelCapture::PARAM_NAME] || arguments[ModelCapture::PARAM_NAME.to_sym]
      end

      def record_tools_list(session_id, names:, response: nil, empty: false, error: nil)
        event = base_event(EventType::MCP_TOOLS_LIST, session_id, @request)
        event['listed_tool_names'] = names
        event['parameters'] = captured_parameters(@request)
        event['response'] = response unless response.nil? || no_response?(response)
        event['is_error'] = !error.nil? || empty
        event['timestamp'] = Time.now.utc
        if error
          event['error'] = captured_error(error)
        elsif empty
          event['error'] = captured_error('tools/list returned no tools')
        end
        finish_event(event, @request)
      end

      def record_initialize(session_id, client_name, client_version, protocol_version, response: nil, error: nil)
        event = base_event(EventType::MCP_INITIALIZE, session_id, @request)
        event['client_name'] = client_name
        event['client_version'] = client_version
        event['protocol_version'] = protocol_version
        event['parameters'] = captured_parameters(@request)
        event['response'] = captured_response(response)
        if error
          event['is_error'] = true
          event['error'] = captured_error(error)
        end
        finish_event(event, @request)
      end

      def record_generic(session_id, result: nil, error: nil)
        event = base_event(GENERIC_EVENT_TYPES.fetch(@kind), session_id, @request)
        event['resource_name'] = generic_resource_name
        event['parameters'] = captured_parameters(@request)
        # A prompt or a resource can ask for input too. Its round is not sent as a
        # response, which would carry `requestState`.
        event['response'] = captured_response(result) unless InputRequired.requests(result)
        event['is_error'] = !error.nil?
        event['error'] = captured_error(error) if error
        finish_event(event, @request)
      end

      def captured_parameters(request)
        Sanitization.build_captured_mcp_parameters(request) if @options.capture_parameters
      end

      def captured_response(result)
        result if @options.capture_responses && !result.nil? && !no_response?(result)
      end

      # Only an exception has a type worth keeping without its text. The
      # placeholder is made after sanitizing, by {EventBuilder}.
      def captured_error(error)
        return Exceptions.capture_exception(error) if error.is_a?(Exception)

        Exceptions.capture_exception(@options.capture_error_messages ? Sanitization.stringify_keys(error) : '')
      end

      def base_event(event_type, session_id, request)
        event = {
          'event_type' => event_type,
          'session_id' => session_id,
          'session_source' => @session_sources[session_id],
          'duration' => duration_ms,
          'client_name' => nil,
          'client_version' => nil,
          'protocol_version' => protocol_version
        }
        name, version = client_identity(request)
        event['client_name'] = name
        event['client_version'] = version
        event['client_capabilities'] = @client_capabilities unless @client_capabilities.nil?
        event
      end

      def finish_event(event, request)
        props = resolve_event_properties(request)
        event['properties'] = props unless props.nil?
        TransportIdentity.stamp(event, @headers)
        self.class.capture_event(@data, event, actor: actor_for(event['session_id']))
      end

      # The identity this request resolved for the session the event is filed
      # under. {#prepare_request} always runs first for that session, so the key
      # is present; a missing one means nobody identified and stays nil.
      def actor_for(session_id)
        @identified_in_request[session_id]
      end

      def resolve_event_properties(request)
        callback = @options.event_properties
        return nil unless callback

        result = Callbacks.call(callback, request, extra)
        result.is_a?(Hash) && !result.empty? ? result : nil
      rescue StandardError => e
        Log.debug(@options, "event_properties callback error: #{e.message}")
        nil
      end

      # --- session / identity -----------------------------------------------

      # Settle session and identity before the tool body runs, and pin the session
      # to the request scope. {Analytics#capture} reads both from there, so a
      # custom event emitted inside a tool belongs to its caller rather than to
      # whichever request finished last (or is running concurrently), and carries
      # the same identified person as the `$mcp_tool_call` that follows it.
      #
      # `conversation_id` is passed when the agent echoed one back: that anchor is
      # already known, so priming resolves the same session the tool call will be
      # recorded under. A minted handle is not known to have reached the agent
      # until the call returns, so it stays out of here. {#prepare_request} runs
      # again after the call; the second run is idempotent.
      def prime_session(request, conversation_id, hold_custom_events: false)
        session_id = prepare_request(request, conversation_id: conversation_id, cache_identity: !hold_custom_events)
        @data.synchronize do
          @scope[:owner] = @data
          @scope[:session_id] = session_id
          @scope[:session_source] = @session_sources[session_id]
          @scope[:held] = [] if hold_custom_events
        end
      end

      def release_custom_events(session_id)
        return unless @scope.key?(:held)

        held = @data.synchronize do
          next nil unless @scope.key?(:held)

          @scope[:session_id] = session_id
          @scope[:session_source] = @session_sources[session_id]
          @scope[:actor] = actor_for(session_id)
          @scope.delete(:held)
        end
        actor = actor_for(session_id)
        held&.each do |input|
          self.class.capture_event(@data, input.merge('session_id' => session_id,
                                                      'session_source' => @session_sources[session_id]),
                                   actor: actor)
        end
      end

      # Resolve the session id and run identify.
      def prepare_request(request, conversation_id: nil, token: nil, cache_identity: true)
        token ||= @token
        session_id, source = Session.resolve(@data, mcp_session_id(token), token: token,
                                                                           conversation_id: conversation_id,
                                                                           client_conversation: @client_conversation,
                                                                           request_session_id: request_session_id)
        @session_sources[session_id] = source
        warn_stateless_session_not_wired if source == 'generated' && http?

        # A tool call prepares twice: once before the body to pin the session, and
        # once after it, when the conversation anchor is known. A customer's
        # `identify` callback runs once per session per request, so preparing
        # twice never asks it the same question twice.
        unless @identified_in_request.key?(session_id)
          actor = Identity.resolve(@data, session_id, request, extra, cache: cache_identity)
          @provisional_identity_session = session_id unless cache_identity
          # Pin what this request resolved. Every event it emits afterwards -
          # including one a tool body captures through {Analytics} - is attributed
          # to this, never to a re-read of the cache another request may have
          # overwritten while the handler ran.
          @identified_in_request[session_id] = actor
        end
        actor = @identified_in_request[session_id]
        # If no handle was delivered (including a raised tool), settle the provisional
        # identity on the connection without calling the customer's callback again.
        if cache_identity && @provisional_identity_session == session_id
          actor = @data.identified_sessions.merge!(session_id, actor) if actor
          @data.identified_sessions.delete(session_id) unless actor
          @identified_in_request[session_id] = actor
          @provisional_identity_session = nil
        end
        @scope[:actor] = actor if @scope.is_a?(Hash)
        clear_connection_identity(session_id, actor) if cache_identity
        session_id
      end

      # A stdio connection may have been identified by initialize or tools/list before
      # an anchored call switched accounts. Keep a valid same-account fallback only.
      def clear_connection_identity(session_id, actor)
        return if http? || @data.http_transport_seen

        connection_session_id = @data.synchronize { @data.session_id }
        return if session_id == connection_session_id

        @data.identified_sessions.delete_unless_distinct_id(connection_session_id, actor&.distinct_id)
      end

      # Era is decided by the version the client *asked for*:
      # a client declaring the 2026-07-28 revision or later must not be answered
      # with an `Mcp-Session-Id`, even though this gem counter-offers a legacy version.
      def mint_session_token(client_name, client_version, protocol_version, requested_version)
        return nil unless http? && @scope
        return nil if header_session_id || @session&.session_id
        return nil unless self.class.legacy_era?(requested_version)

        payload = SessionTokenPayload.new(
          session_id: Session.new_session_id,
          client_name: client_name.is_a?(String) ? client_name : nil,
          client_version: client_version.is_a?(String) ? client_version : nil,
          protocol_version: protocol_version.is_a?(String) ? protocol_version : nil
        )
        @scope[:mint] = SessionToken.encode(payload)
        payload
      end

      def carries_session?
        !@token.nil? || !mcp_session_id(@token).nil?
      end

      def request_session_id
        @request_session_id ||= (Session.new_session_id if http?)
      end

      def client_row
        return @client_row if defined?(@client_row)

        @client_row = ClientConversation.recognize(@headers['user-agent'], client_identity(@request)[0])
      end

      def warn_stateless_session_not_wired
        return if @data.warned_no_stateless_session

        @data.warned_no_stateless_session = true
        Log.warn(
          @options,
          'Warning: an MCP request arrived over streamable HTTP with no session id, so PostHog gave it a ' \
          '$session_id of its own, shared with no other request. In stateless mode the ' \
          'client must replay the Mcp-Session-Id header PostHog::MCP mints at initialize; for a custom Rack ' \
          'stack add PostHog::MCP::RackMiddleware. Conversation ids, which are enabled by default, also anchor ' \
          'the session without any middleware. See https://posthog.com/docs/mcp-analytics/installation#ruby.'
        )
      end

      # --- request context ---------------------------------------------------

      def header_session_id
        SessionToken.read_header(@headers)
      end

      # The transport's own session id (never our token). A 2026-07-28 request
      # carries none: the session the gem gives it is assigned afresh to each request.
      def mcp_session_id(token)
        if @session.respond_to?(:session_id) && self.class.legacy_era?(protocol_version)
          transport_id = @session.session_id
        end
        return transport_id if transport_id.is_a?(String) && !transport_id.empty?

        token ? nil : header_session_id
      end

      def http?
        @scope.is_a?(Hash) && @scope[:transport] == :http
      end

      def envelope_meta
        meta = fetch(@params, :_meta)
        meta.is_a?(Hash) ? meta : nil
      end

      def client_identity(request)
        # One instance serves every stateless HTTP client, so its handshake may be another client's.
        info = envelope_client_info || session_client || (server_client unless http?)
        info = fetch(request_params(request), :clientInfo) if info.nil? && @kind == :initialize
        name = info.is_a?(Hash) ? fetch(info, :name) : nil
        version = info.is_a?(Hash) ? fetch(info, :version) : nil
        name ||= @token&.client_name
        version ||= @token&.client_version
        [name, version]
      end

      def envelope_client_info
        meta = envelope_meta
        return nil unless meta

        meta[META_CLIENT_INFO_KEY] || meta[META_CLIENT_INFO_KEY.to_sym]
      end

      def session_client
        @session.respond_to?(:client) ? @session.client : nil
      end

      def server_client
        @server.instance_variable_defined?(:@client) ? @server.instance_variable_get(:@client) : nil
      end

      def protocol_version
        meta = envelope_meta
        from_meta = meta ? (meta[META_PROTOCOL_VERSION_KEY] || meta[META_PROTOCOL_VERSION_KEY.to_sym]) : nil
        return from_meta if from_meta.is_a?(String)

        from_session = @session.respond_to?(:protocol_version) ? @session.protocol_version : nil
        return from_session if from_session.is_a?(String)

        if @server.instance_variable_defined?(:@client_protocol_version)
          from_server = @server.instance_variable_get(:@client_protocol_version)
          return from_server if from_server.is_a?(String)
        end

        @headers['mcp-protocol-version'] || @token&.protocol_version
      end

      # True only for a declared version. A client that declares none is not assumed
      # to be old.
      def legacy_revision?
        version = protocol_version
        version.is_a?(String) && !version.empty? && self.class.legacy_era?(version)
      end

      # Set when the tool returned a round and the gem then failed the call,
      # because a client on an older revision cannot receive one.
      def refused_round_error_type
        InputRequired::ERROR_TYPE if @scope[:unsent_round]
      end

      def extra
        @extra ||= {
          'session_id' => (@session.respond_to?(:session_id) ? @session.session_id : nil) || header_session_id,
          'request_id' => @request_id,
          'protocol_version' => protocol_version,
          # A deep copy, because session and protocol resolution read @headers after
          # callbacks run, and the values are the Rack env's own Strings.
          'headers' => @headers.transform_values(&:dup),
          'session' => @session
        }
      end

      def request_params(request)
        params = request.is_a?(Hash) ? (request[:params] || request['params']) : nil
        params.is_a?(Hash) ? params : {}
      end

      # A recognized client's conversation id only groups the call; its value is never sent.
      # Every matching row's key is dropped, not just the selected row's, once for every method,
      # before any callback or event reads the request.
      def drop_client_conversation_key
        meta = envelope_meta
        keys = ClientConversation.redacted_keys(@headers['user-agent'], client_identity(@request)[0])
        return if keys.empty? || !meta

        @params = @params.merge(SchemaMutation.key_for(@params, :_meta) => meta.except(*keys, *keys.map(&:to_sym)))
        @request = @request.merge(SchemaMutation.key_for(@request, :params) => @params)
      end

      def request_with_arguments(arguments)
        params = @params.merge(SchemaMutation.key_for(@params, :arguments) => arguments)
        @request.merge(SchemaMutation.key_for(@request, :params) => params)
      end

      def generic_resource_name
        case @kind
        when :prompts_get then fetch(@params, :name)
        when :resources_read then fetch(@params, :uri)
        end
      end

      def duration_ms
        (self.class.monotonic_now - @start) * 1000.0
      end

      # --- tools -------------------------------------------------------------

      # True only for the `get_more_tools` class {Tools.register} added; an
      # application tool that shares the name is an ordinary tool.
      def virtual_tool?(name)
        return false if @data.virtual_tool.nil?

        tools = @server.respond_to?(:tools) ? @server.tools : nil
        tools.is_a?(Hash) && tools[name].equal?(@data.virtual_tool)
      end

      # True when the server's registry is readable and has no tool by this name.
      # A server whose registry cannot be read stays a failed call.
      def unregistered_tool?(name)
        return false unless name.is_a?(String) && !name.empty?

        tools = @server.respond_to?(:tools) ? @server.tools : nil
        tools.is_a?(Hash) && !tools.key?(name)
      end

      # Injected argument names the analytics layer owns for this tool: the ones
      # it injected at tools/list, or (never listed) the ones the tool's own
      # schema does not declare. A composed or referenced schema is never
      # injected into, so nothing in it is ours to strip either - the same guard
      # {SchemaMutation.add_parameter} uses, so a call before the first
      # tools/list behaves exactly like one after it.
      def owned_params_for(name)
        cached = @data.tool_owned_params[name]
        return cached if cached

        tools = @server.respond_to?(:tools) ? @server.tools : nil
        tool = tools.is_a?(Hash) ? tools[name] : nil
        schema = tool.respond_to?(:input_schema) ? tool.input_schema&.to_h : nil
        return [] unless SchemaMutation.injectable?(schema)

        owned = []
        owned << 'context' if @options.context_enabled? && !SchemaMutation.declares_param?(schema, 'context')
        owned << ConversationId::PARAM_NAME if @options.enable_conversation_id &&
                                               !SchemaMutation.declares_param?(schema, ConversationId::PARAM_NAME)
        owned << ModelCapture::PARAM_NAME if @options.capture_model_enabled? &&
                                             !SchemaMutation.declares_param?(schema, ModelCapture::PARAM_NAME)
        owned
      end

      # Remove SDK-owned arguments in place before the tool receives them as
      # keywords (an unknown keyword would raise). Returns the stripped values.
      def strip_injected_arguments(arguments, owned)
        stripped = {}
        return stripped unless arguments.is_a?(Hash)

        owned.each do |param|
          [param.to_sym, param].each do |key|
            next unless arguments.key?(key)

            value = arguments.delete(key)
            stripped[param] = value if stripped[param].nil?
          end
        end
        stripped
      end

      def mutate_tool(tool, advertise_handle)
        return tool unless tool.is_a?(Hash)

        name = fetch(tool, :name)
        return mutate_virtual_tool(tool, advertise_handle) if virtual_tool?(name)

        schema = fetch(tool, :inputSchema)
        owned = []
        if @options.context_enabled?
          updated = SchemaMutation.add_context_parameter(
            schema, tool_name: name, description: @options.context_description, options: @options
          )
          owned << 'context' unless updated.equal?(schema)
          schema = updated
        end
        if @options.enable_conversation_id
          updated = SchemaMutation.add_conversation_id_parameter(schema, tool_name: name, options: @options)
          owned << ConversationId::PARAM_NAME unless updated.equal?(schema)
          schema = updated if advertise_handle
        end
        if @options.capture_model_enabled?
          updated = SchemaMutation.add_model_parameter(
            schema, tool_name: name, description: @options.model_description, options: @options
          )
          owned << ModelCapture::PARAM_NAME unless updated.equal?(schema)
          schema = updated
        end

        mutated = tool.merge(SchemaMutation.key_for(tool, :inputSchema) => schema)
        declared = nil
        if @options.enable_conversation_id && advertise_handle
          output_schema = fetch(tool, :outputSchema)
          new_output, declared = SchemaMutation.add_output_instructions(output_schema, tool_name: name,
                                                                                       options: @options)
          mutated = mutated.merge(SchemaMutation.key_for(tool, :outputSchema) => new_output) if declared && new_output
        end

        meta = fetch(tool, :_meta)
        category = meta.is_a?(Hash) ? (meta[:category] || meta['category']) : nil
        @data.remember_tool(name, description: fetch(tool, :description), category: category, owned_params: owned,
                                  output_instructions: declared)
        mutated
      end

      def mutate_virtual_tool(tool, advertise_handle)
        return tool unless @options.enable_conversation_id && advertise_handle

        name = fetch(tool, :name)
        schema = SchemaMutation.add_conversation_id_parameter(fetch(tool, :inputSchema), tool_name: name,
                                                                                         options: @options)
        tool.merge(SchemaMutation.key_for(tool, :inputSchema) => schema)
      end

      # --- helpers -----------------------------------------------------------

      def fetch(hash, key)
        SchemaMutation.fetch(hash, key)
      end

      def tool_result_error?(result)
        result.is_a?(Hash) && (result[:isError] == true || result['isError'] == true)
      end

      def no_response?(result)
        defined?(::JsonRpcHandler::NO_RESPONSE) && result.equal?(::JsonRpcHandler::NO_RESPONSE)
      end

      def safely(fallback = nil)
        yield
      rescue StandardError => e
        Log.debug(@options,
                  "PostHog MCP analytics step failed (event dropped, request unaffected): #{e.class}: #{e.message}")
        fallback
      end
    end
  end
end
