# frozen_string_literal: true

module PostHog
  module MCP
    # Translates a processed internal event (string keys) into one or two
    # PostHog payloads: the main `$mcp_*` event plus an optional `$exception`
    # sibling.
    #
    # @api private
    module EventBuilder
      WIRE_SESSION_SOURCES = { 'token' => 'transport', 'mcp' => 'transport' }.freeze

      module_function

      # @return [Array<Hash>] payloads `{'event', 'distinct_id', 'properties', 'timestamp'}`
      def build(event, enable_exception_autocapture: true)
        batch = [build_capture_event(event)]
        if event['is_error'] && truthy?(event['error']) && enable_exception_autocapture != false
          batch << build_exception_event(event)
        end
        batch
      end

      # Runs after sanitizing and truncating, so the name in the message is the
      # one the event sends. The type is pinned first because a dispatch wrapper
      # is recognised by its text.
      def without_error_text(event)
        error = event['error']
        subject = tool_call?(event) ? "Tool #{event['resource_name']}" : event['event_type'].to_s.delete_prefix('mcp:')
        placeholder = "#{subject} returned an error"
        list = error['$exception_list']
        list = list.map { |entry| entry.is_a?(Hash) ? without_text(entry, placeholder) : entry } if list.is_a?(Array)
        error_type = present(event['error_type']) || present(Exceptions.primary_exception(error)['type'])
        event.merge('error_type' => error_type, 'error' => error.merge('$exception_list' => list))
      end

      # A frame's source lines can hold the literal text of a `raise`.
      def without_text(entry, placeholder)
        stacktrace = entry['stacktrace']
        frames = stacktrace['frames'] if stacktrace.is_a?(Hash)
        entry = entry.merge('value' => placeholder)
        return entry unless frames.is_a?(Array)

        entry.merge('stacktrace' => stacktrace.merge('frames' => frames.map { |frame| without_source(frame) }))
      end

      def without_source(frame)
        frame.is_a?(Hash) ? frame.except(*Sanitization::SOURCE_CONTEXT_FIELDS) : frame
      end

      def distinct_id(event)
        present(event['identify_actor_given_id']) || present(event['session_id']) || 'anonymous'
      end

      def timestamp(event)
        event['timestamp'] || Time.now.utc
      end

      def build_capture_event(event)
        properties = { Property::SOURCE => SOURCE }
        add_session_id(event, properties)
        add_conversation_id(event, properties)
        add_person_processing(event, properties)
        add_groups(event, properties)
        add_common_properties(event, properties)
        add_custom_properties(event, properties)
        add_client_capabilities(event, properties)

        name = present(event['event_name']) || EventType::EVENT_NAME_BY_TYPE.fetch(event['event_type'], Event::CUSTOM)
        { 'event' => name, 'distinct_id' => distinct_id(event), 'properties' => properties,
          'timestamp' => timestamp(event) }
      end

      def add_session_id(event, properties)
        session_id = event['session_id']
        properties[Property::SESSION_ID] = session_id if session_id.is_a?(String) && !session_id.empty?
        source = event['session_source']
        properties[Property::SESSION_SOURCE] = WIRE_SESSION_SOURCES.fetch(source, source) if source
      end

      def add_conversation_id(event, properties)
        conversation_id = event['conversation_id']
        properties[Property::CONVERSATION_ID] = conversation_id unless conversation_id.nil? || conversation_id == ''
      end

      def add_groups(event, properties)
        groups = event['groups']
        properties['$groups'] = groups if truthy?(groups)
      end

      # Without a resolved identity the distinct id is just the session id, so
      # processing a person profile would mint one anonymous person per session.
      def add_person_processing(event, properties)
        properties['$process_person_profile'] = false unless present(event['identify_actor_given_id'])
      end

      def tool_call?(event)
        event['event_type'] == EventType::MCP_TOOLS_CALL
      end

      def unknown_tool?(event)
        event['event_type'] == EventType::MCP_UNKNOWN_TOOL
      end

      def input_required?(event)
        event['event_type'] == EventType::MCP_INPUT_REQUIRED
      end

      def add_common_properties(event, properties)
        add_input_required_properties(event, properties)
        if present(event['resource_name'])
          # A round is not a tool call, so it names the tool without `$mcp_resource_name`.
          properties[Property::RESOURCE_NAME] = event['resource_name'] unless input_required?(event)
          if tool_call?(event) || unknown_tool?(event) || input_required?(event)
            properties[Property::TOOL_NAME] = event['resource_name']
          end
        end
        if present(event['tool_description']) && tool_call?(event)
          properties[Property::TOOL_DESCRIPTION] =
            event['tool_description']
        end
        if present(event['tool_category']) && tool_call?(event)
          properties[Property::TOOL_CATEGORY] = event['tool_category']
        end
        if !event['response_bytes'].nil? && tool_call?(event)
          properties[Property::RESPONSE_BYTES] = event['response_bytes']
        end
        listed = event['listed_tool_names']
        if listed.is_a?(Array) && !listed.empty? && event['event_type'] == EventType::MCP_TOOLS_LIST
          properties[Property::LISTED_TOOL_NAMES] = listed
        end
        properties[Property::DURATION_MS] = event['duration'] unless event['duration'].nil?
        properties[Property::SERVER_NAME] = event['server_name'] if present(event['server_name'])
        properties[Property::SERVER_VERSION] = event['server_version'] if present(event['server_version'])
        properties[Property::CLIENT_NAME] = event['client_name'] if present(event['client_name'])
        properties[Property::CLIENT_VERSION] = event['client_version'] if present(event['client_version'])
        properties[Property::CLIENT_USER_AGENT] = event['client_user_agent'] if present(event['client_user_agent'])
        properties[Property::VENDOR_CLIENT] = event['vendor_client'] if present(event['vendor_client'])
        properties[Property::PROTOCOL_VERSION] = event['protocol_version'] if present(event['protocol_version'])
        properties[Property::INTENT] = event['user_intent'] if present(event['user_intent'])
        properties[Property::INTENT_SOURCE] = event['user_intent_source'] if present(event['user_intent_source'])
        properties[Property::LLM_MODEL] = event['llm_model'] if present(event['llm_model'])
        properties[Property::LLM_MODEL_SOURCE] = event['llm_model_source'] if present(event['llm_model_source'])
        properties[Property::IS_ERROR] = event['is_error'] unless event['is_error'].nil?
        add_error_details(event, properties) if event['is_error']
        properties[Property::PARAMETERS] = event['parameters'] unless event['parameters'].nil?
        properties[Property::RESPONSE] = event['response'] unless event['response'].nil?
        add_person_properties(event, properties)
      end

      def add_input_required_properties(event, properties)
        if input_required?(event)
          properties[Property::INPUT_REQUEST_METHODS] = event['input_request_methods'] || []
          properties[Property::INPUT_REQUESTS] = event['input_requests'] || {}
        end
        # A retry answers the round before it, whether it ends the call or asks again.
        return if event['input_responses'].nil? || !(tool_call?(event) || input_required?(event))

        properties[Property::INPUT_RESPONSES] = event['input_responses']
      end

      def add_person_properties(event, properties)
        actor_data = event['identify_actor_data']
        properties['$set'] = actor_data.dup if actor_data.is_a?(Hash) && !actor_data.empty?
      end

      # Surface the failure reason on the primary event itself, so dashboards
      # need not join to the `$exception` sibling (which can be switched off).
      def add_error_details(event, properties)
        first = Exceptions.primary_exception(event['error'])
        error_type = present(event['error_type']) || present(first['type'])
        properties[Property::ERROR_TYPE] = error_type if error_type
        message = first['value']
        properties[Property::ERROR_MESSAGE] = message if present(message)
      end

      # The SDK alone sets `$mcp_client_capabilities`, from the request's `_meta`.
      def add_custom_properties(event, properties)
        custom = event['properties']
        return unless custom.is_a?(Hash)

        custom.each do |key, value|
          name = key.to_s
          properties[name] = value unless name == Property::CLIENT_CAPABILITIES
        end
      end

      # `[]` is sent: it says the request declared no optional capability. Never
      # on `$exception`, since the failed call's own event carries it.
      def add_client_capabilities(event, properties)
        capabilities = event['client_capabilities']
        properties[Property::CLIENT_CAPABILITIES] = capabilities if capabilities.is_a?(Array)
      end

      def build_exception_event(event)
        properties = {}
        add_session_id(event, properties)
        add_conversation_id(event, properties)
        add_person_processing(event, properties)
        add_person_properties(event, properties)
        add_groups(event, properties)

        error = event['error']
        properties.merge!(error) if error.is_a?(Hash)

        if present(event['resource_name'])
          properties[Property::RESOURCE_NAME] = event['resource_name']
          properties[Property::TOOL_NAME] = event['resource_name'] if tool_call?(event)
        end
        if present(event['tool_description']) && tool_call?(event)
          properties[Property::TOOL_DESCRIPTION] =
            event['tool_description']
        end
        if present(event['tool_category']) && tool_call?(event)
          properties[Property::TOOL_CATEGORY] = event['tool_category']
        end
        properties[Property::SERVER_NAME] = event['server_name'] if present(event['server_name'])
        properties[Property::SERVER_VERSION] = event['server_version'] if present(event['server_version'])
        properties[Property::CLIENT_NAME] = event['client_name'] if present(event['client_name'])
        properties[Property::CLIENT_VERSION] = event['client_version'] if present(event['client_version'])
        properties[Property::PROTOCOL_VERSION] = event['protocol_version'] if present(event['protocol_version'])

        add_custom_properties(event, properties)

        { 'event' => Event::EXCEPTION, 'distinct_id' => distinct_id(event), 'properties' => properties,
          'timestamp' => timestamp(event) }
      end

      def present(value)
        return nil if value.nil?
        return nil if value.respond_to?(:empty?) && value.empty?
        return nil if value == false

        value
      end

      def truthy?(value)
        !present(value).nil?
      end
    end
  end
end
