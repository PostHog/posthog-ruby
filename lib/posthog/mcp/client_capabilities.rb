# frozen_string_literal: true

module PostHog
  module MCP
    # `$mcp_client_capabilities`: the optional capabilities a request declares.
    #
    # MCP revision 2026-07-28 has no handshake, so a client declares its
    # capabilities on every request, in
    # `_meta["io.modelcontextprotocol/clientCapabilities"]`. The event records the
    # declaration as a sorted array of tokens built from the object's keys, never
    # its values, so every SDK sends the same array for the same request and no
    # value the client wrote reaches this property.
    #
    # The value comes only from the `_meta` of the request that produced the
    # event: never from `initialize`'s `params.capabilities`, a session token, an
    # earlier request, or state kept on the server, which serves many clients.
    #
    # @api private
    module ClientCapabilities
      META_KEY = 'io.modelcontextprotocol/clientCapabilities'
      META_SYMBOL = META_KEY.to_sym
      MAX_TOKEN_LENGTH = 128
      MAX_TOKENS = 32
      # The revision reads an empty `elicitation` object as form mode only.
      ELICITATION = 'elicitation'
      ELICITATION_FORM = 'elicitation.form'

      module_function

      # The tokens a request's raw `_meta` declares, or nil when it has no such
      # key or its value is not an object. Never raises.
      #
      # @param meta [Hash, nil] the request's `_meta`, as the client sent it
      # @return [Array<String>, nil]
      def from_meta(meta)
        return nil unless meta.is_a?(Hash)

        # The mcp gem parses with `symbolize_names`; a hand-built Hash may use strings.
        tokens(meta.key?(META_KEY) ? meta[META_KEY] : meta[META_SYMBOL])
      rescue StandardError
        nil
      end

      # A top-level key whose value is an object is a token, and so is
      # `<key>.<child>` for each of its keys whose value is an object. Nothing
      # deeper is read. Tokens longer than 128 code points are left out; the rest
      # are sorted by code point, deduplicated, and capped at 32. An object that
      # yields no token gives `[]`.
      #
      # @return [Array<String>, nil] nil when `capabilities` is not an object
      def tokens(capabilities)
        return nil unless capabilities.is_a?(Hash)

        found = {}
        capabilities.each do |key, value|
          name = name_of(key)
          next unless name && value.is_a?(Hash)

          found[ELICITATION_FORM] = true if name == ELICITATION && value.empty?
          # Checked before any child token is built: a long key repeated in every
          # child token would cost far more memory than the request. A key too
          # long to be a token has no child short enough either.
          next if name.length > MAX_TOKEN_LENGTH

          found[name] = true
          room = MAX_TOKEN_LENGTH - name.length - 1
          value.each do |child, child_value|
            child_name = name_of(child)
            next unless child_name && child_name.length <= room && child_value.is_a?(Hash)

            found["#{name}.#{child_name}"] = true
          end
        end
        # Byte order of valid UTF-8 is code point order, which is what the spec asks for.
        found.keys.sort.first(MAX_TOKENS)
      rescue StandardError
        nil
      end

      # A key's name as UTF-8, or nil when it is empty or cannot be sent as JSON.
      # JSON gives a String, or a Symbol under `symbolize_names`.
      def name_of(key)
        name = key.is_a?(Symbol) ? key.name : key
        return nil unless name.is_a?(String) && !name.empty?

        name = name.encode(Encoding::UTF_8) unless name.encoding == Encoding::UTF_8
        name.valid_encoding? ? name : nil
      rescue EncodingError
        nil
      end
    end
  end
end
