# frozen_string_literal: true

module PostHog
  module MCP
    # Reads an `input_required` round: the result a tool returns to ask the
    # client for more input, such as a confirmation, before it runs. Nothing
    # here raises, whatever the server or the client sent.
    #
    # @api private
    module InputRequired
      RESULT_TYPE = 'input_required'
      # `$mcp_error_type` of a round that a client on an older revision cannot receive.
      ERROR_TYPE = 'input_required'
      LEGACY_MESSAGE = 'The tool asked for more input, which a client on a protocol revision before ' \
                       '2026-07-28 cannot receive'
      # `$mcp_input_requests` and `$mcp_input_responses` hold at most this many entries.
      MAX_ENTRIES = 100
      # The only request that is a question to the user. A sampling request is a
      # prompt built from the conversation, so it keeps no more than its method.
      ELICITATION_METHOD = 'elicitation/create'
      ELICITATION_MODES = %w[form url].freeze
      # What an elicitation answer can say. Anything else is not a choice, so it is not kept.
      ACTIONS = %w[accept decline cancel].freeze
      # A task changes how the client runs the request. It is not part of the question.
      DROPPED_PARAMS = %w[_meta task].freeze

      module_function

      # What the round asks for, ordered by request key, or nil when `result` is
      # not a round. `requestState` is never read.
      #
      # @return [Hash, nil]
      def requests(result)
        result = result.to_h if round_object?(result)
        # Either key counts: the `mcp` gem adds `resultType: 'complete'` beside a
        # String-keyed round, so a result can carry both.
        return nil unless result.is_a?(Hash) &&
                          result.values_at(:resultType, 'resultType').any? { |type| text(type) == RESULT_TYPE }

        normalize_requests(value(result, :inputRequests))
      end

      # Each request as `{'method', 'params'}`, with `params` on an elicitation only
      # and without its `_meta` or `task`.
      #
      # @return [Hash]
      def normalize_requests(requests)
        entries(requests).transform_values { |request| wire_request(request) }
      end

      # What a round asks with the question left out: each request's method and an
      # elicitation's mode, when it is one the spec defines.
      #
      # @param requests [Hash] from {requests}
      # @return [Hash]
      def without_content(requests)
        requests.transform_values do |request|
          mode = value(hash_of(request['params']), :mode)
          mode = nil unless ELICITATION_MODES.include?(mode)
          { 'method' => request['method'], 'params' => mode.nil? ? nil : { 'mode' => mode } }.compact
        end
      end

      # What the user chose for each request, or nil when the client sent no answers.
      # Only an elicitation's `action` is kept: the rest of an answer is what the
      # user typed, and no redaction can make that safe.
      #
      # @return [Hash, nil]
      def choices(responses)
        entries(hash_of(responses)).transform_values { |response| choice(response) } if map?(responses)
      rescue StandardError
        nil
      end

      # @param requests [Hash] from {requests} or {normalize_requests}
      # @return [Array<String>]
      def methods_of(requests)
        requests.values.filter_map { |request| request['method'] }
      end

      def round_object?(result)
        defined?(::MCP::Server::InputRequiredResult) && result.is_a?(::MCP::Server::InputRequiredResult)
      end

      def entries(map)
        # The first entries by key, without sorting all of a map the client sent.
        hash_of(map).min_by(MAX_ENTRIES) { |key, _| key.to_s }.to_h { |key, entry| [key.to_s, entry] }
      rescue StandardError
        {}
      end

      def wire_request(request)
        request = hash_of(request)
        method = text(value(request, :method))
        return {} unless method.is_a?(String)

        params = value(request, :params) if method == ELICITATION_METHOD
        { 'method' => method, 'params' => params.nil? ? nil : wire_params(params) }.compact
      rescue StandardError
        {}
      end

      def wire_params(params)
        hash_of(params).each_with_object({}) do |(key, param), kept|
          next if DROPPED_PARAMS.include?(key.to_s)

          kept[key] = key.to_s == 'requestedSchema' ? hash_of(param) : param
        end
      end

      def choice(response)
        action = value(hash_of(response), :action)
        ACTIONS.include?(action) ? { 'action' => action } : {}
      rescue StandardError
        {}
      end

      # Accepts a Hash, a model with `to_h`, and Rails params, whose `to_h` raises
      # until they are permitted.
      def hash_of(object)
        return object if object.is_a?(Hash)
        return object.to_unsafe_h if object.respond_to?(:to_unsafe_h)

        hash = map?(object) ? object.to_h : {}
        hash.is_a?(Hash) ? hash : {}
      end

      def map?(object)
        object.respond_to?(:to_h) && !object.is_a?(Array) && !object.nil?
      end

      # A Symbol is sent as its text, so it is read as its text.
      def text(value)
        value.is_a?(Symbol) ? value.to_s : value
      end

      def value(hash, key)
        hash.key?(key) ? hash[key] : hash[key.to_s]
      end
    end
  end
end
