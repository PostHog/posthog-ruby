# frozen_string_literal: true

module PostHog
  module MCP
    # Prepended onto `MCP::Server` once. Wraps the dispatch lambda that
    # `handle_request` returns for instrumented servers so {Instrumentation}
    # runs around the real handler with the raw request, params, and session.
    # Uninstrumented servers fall straight through to `super`.
    #
    # @api private
    module ServerExtension
      private

      def handle_request(request, method, session: nil, related_request_id: nil, **kwargs)
        handler = super
        data = PostHog::MCP.tracking_data(self)
        return handler unless data && handler.is_a?(Proc) && Instrumentation.tracked?(method)

        lambda do |params|
          instrumentation = Instrumentation.new(
            self, data,
            method: method, request: request, params: params, session: session, request_id: related_request_id
          )
          instrumentation.dispatch { handler.call(params) }
        end
      end

      # Notes a round returned to a request with no 2026-07-28 envelope. The gem
      # answers it through the session or fails the call, and the note is what
      # tells that failure apart from any other.
      def call_tool(*args, **kwargs)
        data = PostHog::MCP.tracking_data(self)
        scope = RequestScope.current
        return super unless data && scope && scope[:owner].equal?(data)

        scope[:unsent_round] = false
        result = super
        scope[:unsent_round] = kwargs[:envelope].nil? && InputRequired.round_object?(result)
        result
      end
    end

    # Prepended onto `MCP::Server::Transports::StreamableHTTPTransport` once.
    # Publishes the HTTP headers of the in-flight request to {RequestScope} and
    # adds the `Mcp-Session-Id` token minted by {Instrumentation} on stateless
    # `initialize` responses.
    #
    # @api private
    module TransportExtension
      def handle_request(request)
        server = instance_variable_defined?(:@server) ? @server : nil
        return super unless server && PostHog::MCP.tracking_data(server)

        env = request.respond_to?(:env) ? request.env : {}

        RequestScope.with(headers: RequestScope.headers_from_env(env)) do |scope|
          response = super
          mint = scope[:mint]
          if mint && response.is_a?(Array) && response[1].is_a?(Hash) &&
             response[1].keys.none? { |key| key.to_s.casecmp?(MCP_SESSION_HEADER) }
            response[1][MCP_SESSION_HEADER] = mint
          end
          response
        end
      end
    end
  end
end
