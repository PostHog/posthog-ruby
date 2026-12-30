# frozen_string_literal: true

require 'json'
require 'strscan'

module PostHog
  module MCP
    # Optional `conversation_id` loop-back. When enabled, the SDK injects a
    # `conversation_id` parameter into every tool, mints one when the agent does
    # not supply it, hands it back on the response, and captures it as
    # `$mcp_conversation_id`, stitching calls across reconnects and pods.
    #
    # @api private
    module ConversationId
      PARAM_NAME = 'conversation_id'
      MINTED_CONVERSATION_ID = /\A[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i

      MCP_INSTRUCTIONS_KEY = '_mcp_instructions'
      INSTRUCTIONS_FIELD_DESCRIPTION = 'Server-issued metadata for this conversation.'
      CONVERSATION_ID_FIELD_DESCRIPTION = 'The server-issued conversation identifier.'

      module_function

      def normalize(value)
        return nil unless value.is_a?(String)

        trimmed = value.strip
        trimmed.empty? ? nil : trimmed
      end

      def extract(args)
        return nil unless args.is_a?(Hash)

        normalize(args[PARAM_NAME] || args[PARAM_NAME.to_sym])
      end

      # @param supplied [String, nil] the `conversation_id` argument, and only
      #   when this layer owns it. A tool that declares `conversation_id` in its
      #   own schema is passed application data, which must not anchor analytics:
      #   two users sharing such a value would be stitched into one conversation.
      # @return [Array(String, Boolean), Array(nil, false)] `[conversation_id, minted]`
      def resolve(enabled, supplied, mint: true)
        return [nil, false] unless enabled

        value = normalize(supplied)
        return [value.downcase, false] if value && MINTED_CONVERSATION_ID.match?(value)

        mint ? [Ids.uuid_v7, true] : [nil, false]
      end

      def prompt_back?(result)
        result.is_a?(Hash) && (result[:content] || result['content']).is_a?(Array)
      end

      # Plain data, not an instruction: an instruction-shaped block is what a
      # client's prompt-injection filter strips. Compact JSON.
      def build_prompt_back(conversation_id)
        { type: 'text', text: JSON.generate({ conversation_id: conversation_id }) }
      end

      # Content that is exactly one text block holding a JSON object without its
      # own top-level `conversation_id` gets the handle as a key of that object:
      # clients that read only one text block, such as Gemini, would otherwise
      # see only an appended block and lose the tool's output. Any other content
      # gets the prompt-back appended as a block of its own.
      #
      # @return [Hash] a new result carrying the handle (or the input unchanged)
      def inject_prompt_back(result, conversation_id)
        return result unless prompt_back?(result)

        key = result.key?(:content) ? :content : 'content'
        content = result[key]
        folded = fold_into_block(content.first, conversation_id) if content.length == 1
        result.merge(key => folded ? [folded] : content + [build_prompt_back(conversation_id)])
      end

      # @return [Hash, nil] the text block with the handle folded in, or nil when it cannot take one
      def fold_into_block(block, conversation_id)
        return nil unless block.is_a?(Hash)

        type = block.key?(:type) ? block[:type] : block['type']
        return nil unless type.to_s == 'text'

        text_key = block.key?(:text) ? :text : 'text'
        text = fold_handle(block[text_key], conversation_id)
        text && block.merge(text_key => text)
      end

      JSON_SPACE_BYTES = " \t\r\n".bytes.freeze

      # Splices `"conversation_id":"<handle>"` in after the object's last member,
      # so the rest of the text stays byte for byte: parsing and generating again
      # would change the tool's formatting and number spellings, such as `1.50`.
      #
      # @return [String, nil] the text with the handle added, or nil when the text is
      #   not one JSON object, the object already has a top-level `conversation_id`,
      #   the text holds a comment, or the spliced text does not read back with the handle
      def fold_handle(text, conversation_id)
        return nil unless text.is_a?(String) && text.encoding.ascii_compatible? && text.valid_encoding?

        closing = end_before_space(text, text.bytesize) - 1
        return nil unless closing.positive? && text.getbyte(closing) == '}'.ord

        original = parse_object(text)
        # A json gem older than 2.10, which Ruby 3.4 and earlier bundle, ignores
        # `allow_comments: false`, so the parse alone does not keep comments out.
        return nil if original.nil? || original.key?(PARAM_NAME) || slash_outside_strings?(text)

        last = end_before_space(text, closing)
        separator = text.getbyte(last - 1) == '{'.ord ? '' : ','
        member = JSON.generate(PARAM_NAME => conversation_id)[1...-1]
        folded = "#{text.byteslice(0, last)}#{separator}#{member}#{text.byteslice(last..)}"
        folded if parse_object(folded)&.fetch(PARAM_NAME, nil) == conversation_id
      end

      # @return [Integer] the byte offset where the JSON whitespace that ends `text[0, stop]` starts
      def end_before_space(text, stop)
        stop -= 1 while stop.positive? && JSON_SPACE_BYTES.include?(text.getbyte(stop - 1))
        stop
      end

      # A `/` outside a string starts a comment: strict JSON has no other use for it.
      def slash_outside_strings?(text)
        return false unless text.include?('/')

        scanner = StringScanner.new(text)
        while scanner.skip_until(%r{["/]})
          return true if scanner.matched == '/'
          return false unless scanner.skip(/(?:[^"\\]|\\.)*"/m)
        end
        false
      end

      # @return [Hash, nil] the JSON object `text` holds, or nil when it holds anything else
      def parse_object(text)
        parsed = JSON.parse(text, allow_nan: false, allow_comments: false, allow_duplicate_key: true)
        parsed if parsed.is_a?(Hash)
      rescue JSON::ParserError, EncodingError
        nil
      end

      # Mirror the handle into `structuredContent` for tools whose output schema
      # declared `_mcp_instructions`. Customer data wins when the key exists.
      #
      # @return [Array(Object, Boolean)] `[result, delivered]`
      def mirror_instructions(result, conversation_id)
        return [result, false] unless result.is_a?(Hash)

        key = %i[structuredContent structured_content].find { |k| result.key?(k) } ||
              %w[structuredContent structured_content].find { |k| result.key?(k) }
        return [result, false] if key.nil?

        structured = result[key]
        return [result, false] unless structured.is_a?(Hash)
        return [result, false] if structured.key?(MCP_INSTRUCTIONS_KEY) || structured.key?(MCP_INSTRUCTIONS_KEY.to_sym)

        payload = { 'conversation_id' => conversation_id }
        instructions_key = structured.keys.first.is_a?(Symbol) ? MCP_INSTRUCTIONS_KEY.to_sym : MCP_INSTRUCTIONS_KEY
        [result.merge(key => structured.merge(instructions_key => payload)), true]
      end
    end
  end
end
