# frozen_string_literal: true

require 'json'

module PostHog
  module MCP
    # The size of a tool result, for `$mcp_response_bytes`.
    #
    # @api private
    module ResponseSize
      # The step a size is rounded up to when the response itself is not
      # captured. The exact size can give a short answer away.
      ROUNDED_BYTES = 1024

      module_function

      # The UTF-8 bytes of the result's `content` and `structuredContent` as
      # compact JSON.
      #
      # @param result [Hash, MCP::Tool::Response, Object] the tool's own result,
      #   before anything is added for delivery
      # @param exact [Boolean] false when the response is not captured
      # @return [Integer, nil] nil when there is nothing to measure or it does not serialize, never 0
      def measure(result, exact: true)
        measured = measured_members(result)
        return nil if measured.empty?

        # With ActiveSupport loaded the `mcp` gem sends a record as its attributes,
        # which `JSON.generate` alone would count as `#<Product:0x...>`.
        measured = measured.as_json if measured.respond_to?(:as_json)
        size = JSON.generate(measured).bytesize
        exact ? size : size.ceildiv(ROUNDED_BYTES) * ROUNDED_BYTES
      rescue StandardError, SystemStackError
        # A size is never worth losing the event over. `as_json` overflows the
        # stack on a result that contains itself, which is no `StandardError`.
        nil
      end

      def measured_members(result)
        result = result.to_h if !result.is_a?(Hash) && !result.is_a?(Array) && result.respond_to?(:to_h)
        content = SchemaMutation.fetch(result, :content)
        structured_content = SchemaMutation.fetch(result, :structuredContent)
        measured = {}
        measured['content'] = content if content.is_a?(Array)
        measured['structuredContent'] = structured_content unless structured_content.nil?
        measured
      end
      private_class_method :measured_members
    end
  end
end
