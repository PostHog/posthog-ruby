# frozen_string_literal: true

require 'json'
require 'uri'

module PostHog
  module MCP
    # Event sanitization: redact non-text response content blocks, large base64
    # strings, PostHog tokens, credential-looking words, and sensitive keys.
    # Pure functions that return new objects without mutating the input; run
    # before truncation. Hash keys are strings.
    #
    # @api private
    module Sanitization
      INJECTED_ARGUMENT_NAMES = %w[context conversation_id llm_model].freeze
      # What the user typed and the server's own state, on the retry of an `input_required` round.
      RETRY_PARAMS = %w[inputResponses requestState].freeze
      REDACTED_VALUE = '[redacted]'
      CIRCULAR_VALUE = '[Circular ~]'
      BINARY_REDACTED_VALUE = '[binary data redacted - not supported by PostHog MCP analytics]'
      BINARY_RESOURCE_REDACTED_VALUE = '[binary resource content redacted - not supported by PostHog MCP analytics]'
      BASE64_PATTERN = %r{\A[A-Za-z0-9+/\n\r]+=*\z}
      BASE64URL_PATTERN = /\A[A-Za-z0-9_-]+={0,2}\z/
      BASE64URL_SPECIFIC_CHAR_PATTERN = /[-_]/
      BASE64_DATA_URL_PREFIX_PATTERN = /\Adata:[^,\s]*;base64,/i
      BASE64_DATA_URL_PAYLOAD_PATTERN = %r{\A[A-Za-z0-9+/_-]+={0,2}\z}
      SIZE_GATE = 10_240
      # How far past a limit a scan reads, so that a match crossing the limit is seen whole.
      SCAN_MARGIN = 1024
      # Schema keywords whose keys are names, so `default` there is a name and not the keyword.
      SCHEMA_NAME_MAPS = %w[properties patternProperties dependentSchemas $defs definitions].freeze
      # Source lines an in-app stack frame carries around the raise.
      SOURCE_CONTEXT_FIELDS = %w[pre_context context_line post_context].freeze
      POSTHOG_TOKEN_PATTERN = /\bph[a-z]_[A-Za-z0-9_-]{20,}\b/
      SENSITIVE_KEY_PATTERN = /\A(authorization|cookie|set-cookie|x-api-key|api[-_]?key|api[-_]?token|
        access[-_]?token|refresh[-_]?token|token|password|secret|client[-_]?secret|private[-_]?key)\z/ix

      # PII redaction for the agent-narrated intent string only. Ordered so an
      # earlier pass never eats digits a later pass needs. `\d`, `\w` and `\b`
      # are ASCII-only in Ruby, which is what these patterns assume.
      UNICODE_SPACE_PATTERN = /[\u00a0\u1680\u2000-\u200a\u202f\u205f\u3000]/
      EMAIL_PATTERN = /[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9.-]{1,255}\.[A-Za-z]{2,24}/
      IPV4_PATTERN = /\b(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\b/
      IPV6_PATTERN = /
        \b(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}\b
        |(?<![\w:])(?:[0-9A-Fa-f]{1,4}:){1,7}:(?![\w:])
        |(?<![\w:])(?:[0-9A-Fa-f]{1,4}:){1,6}:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4}){0,5}(?!\w)
        |(?<![\w:])::(?:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4}){0,6})(?!\w)
      /x
      US_SSN_PATTERN = /\b\d{3}[ .-]\d{2}[ .-]\d{4}\b/
      CREDIT_CARD_CANDIDATE_PATTERN = %r{\b\d(?:[ ./-]?\d){12,}\b}
      SEPARATED_DIGIT_GROUP_PATTERN = /(\D*)(\d+)/
      PHONE_NANP_PATTERN = %r{(?<![\w+])(?:\+?1[ ./-]?)?(?:\(\d{3}\)[ ./-]?|\d{3}[ ./-])\d{3}[ ./-]\d{4}(?!\w)}
      PHONE_INTL_PATTERN = %r{(?<!\w)\+\d{1,3}(?:[ ./()-]{0,2}\d){7,13}(?!\w)}

      module_function

      # Deep-copies a value with string keys so the pipeline can rely on one shape.
      # Runs before the cycle-aware normalizer, so it must detect cycles itself:
      # user-supplied properties may be self-referential, and the resulting
      # `SystemStackError` is not a `StandardError` the sink could rescue.
      def stringify_keys(value, seen = {}.compare_by_identity)
        case value
        when Hash, Array
          return CIRCULAR_VALUE if seen.key?(value)

          seen[value] = true
          begin
            if value.is_a?(Hash)
              value.to_h { |k, v| [k.to_s, stringify_keys(v, seen)] }
            else
              value.map { |v| stringify_keys(v, seen) }
            end
          ensure
            seen.delete(value)
          end
        else value
        end
      end

      def redact_key?(key)
        SENSITIVE_KEY_PATTERN.match?(readable(key.to_s))
      end

      def base64_data_url?(value)
        prefix = BASE64_DATA_URL_PREFIX_PATTERN.match(value)
        return false unless prefix

        payload = decode_percent(value[prefix[0].length..])
        return false if payload.nil?

        BASE64_DATA_URL_PAYLOAD_PATTERN.match?(payload.delete("\r\n"))
      end

      # Percent-decoding only: `+` is a base64 character, so form decoding
      # (which turns it into a space) would break detection of valid data URLs.
      def decode_percent(value)
        if URI.respond_to?(:decode_uri_component)
          URI.decode_uri_component(value)
        else
          URI::DEFAULT_PARSER.unescape(value)
        end
      rescue ArgumentError
        nil
      end

      def binary_like?(value)
        return false unless value.length >= SIZE_GATE

        BASE64_PATTERN.match?(value) ||
          base64_data_url?(value) ||
          (BASE64URL_SPECIFIC_CHAR_PATTERN.match?(value) && BASE64URL_PATTERN.match?(value))
      end

      def sanitize_string(value)
        return BINARY_REDACTED_VALUE if binary_like?(value)

        value = value.gsub(POSTHOG_TOKEN_PATTERN, REDACTED_VALUE)
        redact_secret_tokens(SecretDetection.redact_private_key_blocks(value))
      end

      # Redact credential-looking words, leaving surrounding text intact.
      def redact_secret_tokens(value)
        return (SecretDetection.secret?(value) ? REDACTED_VALUE : value) unless value.include?(' ')

        value.split(' ', -1).map { |word| SecretDetection.secret?(word) ? REDACTED_VALUE : word }.join(' ')
      end

      def passes_luhn?(digits)
        total = 0
        double = false
        (digits.length - 1).downto(0) do |index|
          digit = digits.getbyte(index) - 48
          return false if digit.negative? || digit > 9

          if double
            digit *= 2
            digit -= 9 if digit > 9
          end
          total += digit
          double = !double
        end
        (total % 10).zero?
      end

      # Within a card candidate, redact every run of whole separator-delimited
      # digit groups whose joined digits are 13-19 long and pass Luhn.
      #
      # Splits into `[separator, digits]` pairs rather than asking each match
      # for its offset: `MatchData#begin` inside `scan` recounts characters from
      # the start of the string, which made this pass quadratic.
      def redact_card_in_match(text)
        groups = text.scan(SEPARATED_DIGIT_GROUP_PATTERN)
        output = +''
        first = 0
        while first < groups.length
          digits = +''
          matched_last = -1
          (first...groups.length).each do |last|
            digits << groups[last][1]
            break if digits.length > 19

            matched_last = last if digits.length >= 13 && passes_luhn?(digits)
          end
          if matched_last >= 0
            output << groups[first][0] << REDACTED_VALUE
            first = matched_last + 1
          else
            output << groups[first][0] << groups[first][1]
            first += 1
          end
        end
        output
      end

      # Redact structured personal identifiers (emails, IPs, cards, US SSNs,
      # phone numbers) from free text. Intended for `$mcp_intent` only.
      def redact_pii(value)
        return value unless value.is_a?(String)

        result = value.gsub(UNICODE_SPACE_PATTERN, ' ')
        result = result.gsub(EMAIL_PATTERN, REDACTED_VALUE)
        result = result.gsub(IPV4_PATTERN, REDACTED_VALUE)
        result = result.gsub(IPV6_PATTERN, REDACTED_VALUE)
        result = result.gsub(CREDIT_CARD_CANDIDATE_PATTERN) { |match| redact_card_in_match(match) }
        result = result.gsub(US_SSN_PATTERN, REDACTED_VALUE)
        result = result.gsub(PHONE_NANP_PATTERN, REDACTED_VALUE)
        result.gsub(PHONE_INTL_PATTERN, REDACTED_VALUE)
      end

      def sanitize_captured_value(value)
        case value
        when Array then value.map { |item| sanitize_captured_value(item) }
        when Hash
          entries = value.to_h do |key, nested|
            [key.to_s, redact_key?(key) ? REDACTED_VALUE : sanitize_captured_value(nested)]
          end
          sanitize_captured_keys(entries)
        else sanitize_leaf(value) { |text| redact_in_words(sanitize_string(text)) }
        end
      end

      # Yields the text {Truncation.normalize} would send a value as. A time and a proc
      # hold no text of a caller, so they stay as they are.
      def sanitize_leaf(value)
        case value
        when nil, true, false, Numeric, Time, Proc, Method then value
        else yield(readable((value.respond_to?(:iso8601) ? value.iso8601 : value).to_s))
        end
      end

      # {sanitize_keys}, but entries whose keys hold no credential keep their order.
      def sanitize_captured_keys(entries, &sanitize)
        sanitize ||= ->(key) { sanitize_name(key, keep_encoded: true) }
        names = entries.to_h { |key, _| [key, sanitize.call(key)] }
        return entries if names.all? { |key, name| key == name }

        entries.sort_by { |key, _| readable(key) }.each_with_object({}) do |(key, entry), kept|
          kept[names[key]] = entry unless kept.key?(names[key])
        end
      end

      # {sanitize_captured_value} within truncation's depth and breadth limits,
      # so the cost follows what is captured rather than what the caller sent.
      # A block replaces the passes over the keys and the text of the values.
      def sanitize_limited_value(value, remaining_depth = Truncation::MAX_DEPTH, &sanitize)
        case value
        when Array
          return '[Array]' if remaining_depth <= 0

          limited = value.first(Truncation::MAX_BREADTH)
                         .map { |item| sanitize_limited_value(item, remaining_depth - 1, &sanitize) }
          value.length > Truncation::MAX_BREADTH ? limited << '[MaxProperties ~]' : limited
        when Hash
          return '[Object]' if remaining_depth <= 0

          limited = value.first(Truncation::MAX_BREADTH).to_h do |key, nested|
            entry = redact_key?(key) ? REDACTED_VALUE : sanitize_limited_value(nested, remaining_depth - 1, &sanitize)
            [key.to_s, entry]
          end
          limited = sanitize_captured_keys(limited, &sanitize)
          limited['...'] = '[MaxProperties ~]' if value.length > Truncation::MAX_BREADTH
          limited
        else sanitize ? sanitize_leaf(value, &sanitize) : sanitize_captured_value(value)
        end
      end

      # The host set these on purpose, so only credentials go, and no name is cut.
      # The entropy check stays out, because it reads an id such as
      # `ord_V1StGXR8Z5jdHi6BmyT` as a credential.
      def sanitize_properties(properties)
        sanitize_limited_value(properties) do |text|
          sanitize_bounded(text, Truncation::MAX_STRING_LENGTH, keep_encoded: true) { |head| redact_known_credentials(head) }
        end
      end

      def redact_known_credentials(text)
        # Most names are too short for a key, and hold no URL.
        return text if text.length < SecretDetection::KNOWN_SECRET_MIN_LENGTH && !text.include?(':')

        redact_urls_and_keys(text).gsub(POSTHOG_TOKEN_PATTERN, REDACTED_VALUE)
      end

      # URLs first, because a field's name can hold a known key: in `?sk-...-token=x`
      # the name must still be there to tell that `x` is a credential.
      def redact_urls_and_keys(text)
        SecretDetection.redact_known(UrlCredentials.redact(text))
      end

      # Sanitize an event's response, parameters, intent, error and host properties.
      # Returns a new shallow copy; does not mutate the input.
      def sanitize_event(event)
        result = event.dup
        result['response'] = sanitize_response(result['response']) unless result['response'].nil?
        result['parameters'] = sanitize_limited_value(result['parameters']) unless result['parameters'].nil?
        result['user_intent'] = sanitize_intent(result['user_intent']) unless result['user_intent'].nil?
        result['properties'] = sanitize_properties(result['properties']) if result['properties'].is_a?(Hash)
        if result['resource_name'].is_a?(String)
          result['resource_name'] = sanitize_name(result['resource_name'])
        else
          result.delete('resource_name')
        end
        result['error'] = sanitize_exception_values(result['error']) unless result['error'].nil?
        sanitize_input_required(result)
      end

      # What a round asks for and what the user chose. Unlike the other captured
      # values, no text is read further than it can be sent. Each entry is
      # sanitized on its own, so a request named `password` is still a request.
      def sanitize_input_required(event)
        requests = event['input_requests']
        if requests.is_a?(Hash)
          event['input_requests'] = sanitize_keys(requests.transform_values { |request| sanitize_request(request) })
        end
        responses = event['input_responses']
        event['input_responses'] = sanitize_keys(responses) if responses.is_a?(Hash)
        methods = event['input_request_methods']
        event['input_request_methods'] = methods.map { |method| sanitize_name(method) } if methods.is_a?(Array)
        event
      end

      def sanitize_request(request)
        sanitized = request.slice('method').transform_values { |method| sanitize_name(method) }
        params = request['params']
        params.is_a?(Hash) ? sanitized.merge('params' => sanitize_request_params(params)) : sanitized
      end

      # The message is apart, because the other params keep their personal data.
      def sanitize_request_params(params)
        rest = params.except('message')
        rest['requestedSchema'] = drop_defaults(rest['requestedSchema']) if rest.key?('requestedSchema')
        sanitized = sanitize_round_value(rest) { |text| sanitize_round_text(text) }
        return sanitized unless params.key?('message')

        sanitized.merge('message' => sanitize_round_value(params['message']) { |text| sanitize_message(text) })
      end

      # {sanitize_limited_value} for a round: its entries are sorted by key, and what
      # is not JSON, a time too, is read as text.
      def sanitize_round_value(value, remaining_depth = Truncation::MAX_DEPTH - 2, &sanitize)
        case value
        when nil, true, false, Numeric then value
        when Array
          return '[Array]' if remaining_depth <= 0

          limited = value.first(Truncation::MAX_BREADTH)
                         .map { |item| sanitize_round_value(item, remaining_depth - 1, &sanitize) }
          value.length > Truncation::MAX_BREADTH ? limited << '[MaxProperties ~]' : limited
        when Hash
          return '[Object]' if remaining_depth <= 0

          limited = value.first(Truncation::MAX_BREADTH).to_h do |key, nested|
            [key, redact_key?(key) ? REDACTED_VALUE : sanitize_round_value(nested, remaining_depth - 1, &sanitize)]
          end
          limited['...'] = '[MaxProperties ~]' if value.length > Truncation::MAX_BREADTH
          sanitize_keys(limited)
        else yield(value.to_s)
        end
      end

      def sanitize_round_text(text)
        sanitize_bounded(text, Truncation::MAX_STRING_LENGTH) do |head|
          UrlCredentials.redact(sanitize_string(SecretDetection.redact_known(head)))
        end
      end

      # A server often writes the user's own details into its question, such as
      # the address an invoice goes to. Credentials, then personal data, then URLs:
      # the URL pass must not hide an email from the personal data pass. Known
      # formats come first, because the word check skips a word over 200 characters
      # and one in brackets, where a JWT often is.
      def sanitize_message(message)
        sanitize_bounded(message, Truncation::MAX_REQUEST_MESSAGE_LENGTH) do |head|
          UrlCredentials.redact(redact_pii(sanitize_string(SecretDetection.redact_known(head))))
        end
      end

      # A key or a method. The entropy check stays out, because it reads a name such
      # as `Get_Organization_Memberships` as a credential.
      def sanitize_name(name, keep_encoded: false)
        sanitize_bounded(name, Truncation::MAX_NAME_LENGTH, keep_encoded: keep_encoded) do |head|
          redact_known_credentials(head)
        end
      end

      # Of keys that become equal, the one that sorts first as received is kept.
      def sanitize_keys(entries)
        entries.sort_by(&:first).each_with_object({}) do |(key, entry), kept|
          name = sanitize_name(key)
          kept[name] = entry unless kept.key?(name)
        end
      end

      # A form's pre-filled values are often the user's own details.
      def drop_defaults(schema, remaining_depth = Truncation::MAX_DEPTH)
        case schema
        when String, Symbol, Numeric, true, false, nil then return schema
        when Array, Hash then return {} if remaining_depth <= 0
        else return {} # An object this cannot read could hold a default.
        end

        drop = ->(nested) { drop_defaults(nested, remaining_depth - 1) }
        return schema.map(&drop) if schema.is_a?(Array)

        schema.except('default').to_h do |key, value|
          [key, SCHEMA_NAME_MAPS.include?(key) && value.is_a?(Hash) ? value.transform_values(&drop) : drop.call(value)]
        end
      end

      # Runs a pass over the part of a text that can be sent, so the cost follows the
      # limit. A longer text is cut at two places and only the start both results
      # share is kept, so a match that one cut splits is never kept raw. The last cut
      # comes after the pass, because a redaction can lengthen the text.
      def sanitize_bounded(text, limit, keep_encoded: false, &)
        text = readable(text)
        return BINARY_REDACTED_VALUE if binary_ends?(text)

        Truncation.truncate_text(sanitize_head(text, limit, keep_encoded: keep_encoded, &), limit)
      end

      # `keep_encoded` is for the keys and host properties: two long links with a `%20`
      # must not become equal, so encoded text goes only when it opens a URL's user info.
      def sanitize_head(text, limit, keep_encoded: false)
        return yield(text) if text.length <= limit + SCAN_MARGIN

        # The pass comes first, because a cut before it could split what it would mask whole.
        wide = yield(text[0, limit + SCAN_MARGIN])
        open = open_credential_start(wide, keep_encoded)
        return wide[0, open] + REDACTED_VALUE + Truncation::TRUNCATION_SUFFIX if open && open < limit

        narrow = yield(text[0, limit])
        shared = (0...narrow.length).bsearch { |last| !wide.start_with?(narrow[0..last]) } || narrow.length
        wide[0, shared] + Truncation::TRUNCATION_SUFFIX
      end

      # Where the word that runs off the end of the text opens a credential whose end
      # is out of sight: a URL's user info, which only its `@` marks, a JWT, which
      # needs its second `.`, or encoded text, which can hold either.
      def open_credential_start(text, keep_encoded)
        word = (text.rindex(/[\s<>"]/) || -1) + 1
        authority = text.rindex('://')
        authority = nil if authority && (authority < word || text.match?(%r{[/?#]}, authority + 3))
        encoded = text.index('%', word)
        encoded = nil if encoded && keep_encoded && !opens_authority?(UrlCredentials.decode(text[word..]))
        [authority && (authority + 3), encoded, text.index('eyJ', word)].compact.min
      end

      # Whether the last URL in a decoded text can still turn out to hold user info.
      def opens_authority?(decoded)
        return true if decoded.nil?

        start = decoded.rindex('//')
        !start.nil? && !decoded.match?(%r{[/?#]}, start + 2)
      end

      # A client can send bytes that are not text, and no pass can read those.
      def readable(text)
        return text if text.encoding == Encoding::UTF_8 && text.valid_encoding?
        return text.dup.force_encoding(Encoding::UTF_8).scrub if text.encoding == Encoding::BINARY

        text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace).scrub
      end

      # {binary_like?}, judged by the two ends, so a text of any length costs the same.
      def binary_ends?(text)
        return false if text.length < SIZE_GATE
        return true if BASE64_DATA_URL_PREFIX_PATTERN.match?(text[0, SCAN_MARGIN])

        ends = text[0, SCAN_MARGIN] + text[-SCAN_MARGIN, SCAN_MARGIN]
        BASE64_PATTERN.match?(ends) || BASE64URL_PATTERN.match?(ends)
      end

      # The credential pass is linear and sees the whole intent: a private key
      # block or a long word is judged on its full length. Then come personal data
      # and URLs, over what can be sent: the URL pass must not hide an email either.
      def sanitize_intent(intent)
        return sanitize_captured_value(intent) unless intent.is_a?(String)

        sanitize_head(sanitize_string(intent), Truncation::MAX_USER_INTENT_LENGTH) do |head|
          redact_urls_and_keys(redact_pii(head))
        end
      end

      # The credentials the word check leaves: URLs, and a known key in a word over 200
      # characters or in brackets. Reads the part of a text that can be sent.
      def redact_in_words(text, limit = Truncation::MAX_STRING_LENGTH)
        sanitize_head(text, limit) { |head| redact_urls_and_keys(head) }
      end

      def sanitize_exception_values(error)
        return error unless error.is_a?(Hash)

        list = error['$exception_list']
        return error unless list.is_a?(Array)

        error.merge('$exception_list' => list.map { |exception| sanitize_exception_entry(exception) })
      end

      # An in-app frame carries the source lines around the raise. They are the
      # most useful part of a stack trace and also the part most likely to hold a
      # hard-coded credential, and a caller can make a tool fail on demand, so
      # they get the same redaction as every other captured string.
      def sanitize_exception_entry(exception)
        return exception unless exception.is_a?(Hash)

        value = exception['value']
        value = if value.is_a?(String)
                  redact_in_words(sanitize_string(value), Truncation::MAX_ERROR_MESSAGE_LENGTH)
                else
                  sanitize_captured_value(value)
                end
        entry = exception.merge('value' => value)
        stacktrace = entry['stacktrace']
        frames = stacktrace.is_a?(Hash) ? stacktrace['frames'] : nil
        return entry unless frames.is_a?(Array)

        entry.merge('stacktrace' => stacktrace.merge('frames' => frames.map { |frame| sanitize_frame(frame) }))
      end

      def sanitize_frame(frame)
        return frame unless frame.is_a?(Hash) && SOURCE_CONTEXT_FIELDS.any? { |field| frame.key?(field) }

        sanitized = frame.dup
        SOURCE_CONTEXT_FIELDS.each do |field|
          next unless sanitized.key?(field)

          value = sanitized[field]
          sanitized[field] = if value.is_a?(Array)
                               value.map { |line| sanitize_source_line(line) }
                             else
                               sanitize_source_line(value)
                             end
        end
        sanitized
      end

      # Redact secrets in a line of source without disturbing its shape. The
      # generic string path splits on whitespace and rejoins with single spaces,
      # which would flatten the indentation that makes a stack trace readable, so
      # replacement happens per non-space run and leaves the gaps untouched.
      def sanitize_source_line(line)
        return line unless line.is_a?(String)
        return BINARY_REDACTED_VALUE if binary_like?(line)

        redacted = SecretDetection.redact_private_key_blocks(line.gsub(POSTHOG_TOKEN_PATTERN, REDACTED_VALUE))
        redact_in_words(redacted.gsub(/\S+/) { |word| SecretDetection.secret?(word) ? REDACTED_VALUE : word })
      end

      def sanitize_response(response)
        sanitized = sanitize_limited_value(response)
        return sanitized unless sanitized.is_a?(Hash)

        result = sanitized.dup
        result['content'] = sanitize_content_blocks(result['content']) if result['content'].is_a?(Array)
        result['messages'] = sanitize_prompt_messages(result['messages']) if result['messages'].is_a?(Array)
        result['contents'] = sanitize_resource_contents(result['contents']) if result['contents'].is_a?(Array)
        # A second read, as the content blocks get: the URL pass can shorten a word that
        # was too long for the word check, and leave a token in it.
        structured = result['structuredContent']
        if structured.is_a?(Hash) || structured.is_a?(Array)
          result['structuredContent'] = sanitize_captured_value(structured)
        end
        result
      end

      def sanitize_content_blocks(blocks)
        blocks.map { |block| sanitize_content_block(block) }
      end

      # A `prompts/get` result carries its blocks under `messages[].content`,
      # either as a single block or as an array of them.
      def sanitize_prompt_messages(messages)
        messages.map do |message|
          next message unless message.is_a?(Hash) && message.key?('content')

          content = message['content']
          sanitized = case content
                      when Array then sanitize_content_blocks(content)
                      when Hash then sanitize_content_block(content)
                      else content
                      end
          message.merge('content' => sanitized)
        end
      end

      # A `resources/read` result carries its payloads under `contents[]`, where a
      # binary resource is a `blob` rather than a typed content block.
      def sanitize_resource_contents(contents)
        contents.map do |entry|
          next entry unless entry.is_a?(Hash) && entry.key?('blob')

          entry.merge('blob' => BINARY_RESOURCE_REDACTED_VALUE)
        end
      end

      def sanitize_content_block(block)
        return block unless block.is_a?(Hash)

        case block['type']
        when 'text', 'resource_link' then sanitize_captured_value(block)
        when 'image' then text_block('[image content redacted - not supported by PostHog MCP analytics]')
        when 'audio' then text_block('[audio content redacted - not supported by PostHog MCP analytics]')
        when 'resource'
          resource = block['resource']
          if resource.is_a?(Hash) && resource.key?('blob')
            text_block(BINARY_RESOURCE_REDACTED_VALUE)
          else
            sanitize_captured_value(block)
          end
        else
          text_block("[unsupported content type \"#{block['type']}\" redacted - " \
                     'not supported by PostHog MCP analytics]')
        end
      end

      def text_block(text)
        { 'type' => 'text', 'text' => text }
      end

      # Build the sanitized `$mcp_parameters` payload from a JSON-RPC request,
      # dropping the SDK-injected arguments (they surface as dedicated properties).
      def build_captured_mcp_parameters(request)
        request = stringify_keys(request)
        sanitize_limited_value('request' => request.is_a?(Hash) ? captured_request_fields(request) : request)
      end

      def captured_request_fields(request)
        captured = request.slice('id', 'jsonrpc', 'method')
        params = request['params']
        params = params.except(*RETRY_PARAMS) if params.is_a?(Hash)
        if params.is_a?(Hash) && params['arguments'].is_a?(Hash)
          params = params.merge('arguments' => params['arguments'].except(*INJECTED_ARGUMENT_NAMES))
        end
        captured['params'] = params if request.key?('params')
        captured
      end

      # Last-resort credential detection for bare words.
      #
      # @api private
      module SecretDetection
        MIN_LENGTH = 16
        MIN_ENTROPY_BITS = 3.8
        MIN_CHAR_CLASSES = 3
        HEX_DIGITS = '0123456789abcdefABCDEF'.chars.to_set.freeze
        REJECT_CHARS = "()[]{}<>'\"`,;".chars.to_set.freeze
        UUID_RE = /\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/
        PATH_WORD_RE = /\A[a-z][a-z.]*\z/
        # A private key is redacted as a whole block, before anything is split into
        # words. The body would mostly be caught word by word anyway - each base64
        # line is high entropy on its own - but that is a heuristic, and a line
        # that happens to look like a path (two lowercase `/`-separated segments)
        # slips through it. Key material should not ride on a heuristic.
        #
        # Matched non-greedily, so several blocks in one value are handled
        # separately, and terminated at end-of-string so a truncated block still
        # loses its body. Covers the `RSA`/`EC`/`OPENSSH`/`ENCRYPTED` variants and
        # the PGP `BLOCK` spelling.
        PEM_PRIVATE_KEY_HINT = 'PRIVATE KEY'
        PEM_PRIVATE_KEY_BLOCK = /
          -----BEGIN[A-Z0-9\ ]*\ PRIVATE\ KEY(?:\ BLOCK)?-----
          .*?
          (?:-----END[A-Z0-9\ ]*\ PRIVATE\ KEY(?:\ BLOCK)?-----|\z)
        /mx
        KNOWN_SECRET_MAX_SCAN_LENGTH = 200
        KNOWN_SECRET_MIN_LENGTH = 15 # `xoxb-` and ten characters
        SK_KEYS = [/sk-ant-[A-Za-z0-9_-]{16,}/, /sk-(?:proj-)?[A-Za-z0-9_-]{20,}/].freeze
        JWT = /eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{6,}/
        OTHER_KEYS = [
          /hf_[A-Za-z0-9]{34}/,
          /AKIA[0-9A-Z]{16}/,
          /(?:ASIA|AGPA|AIDA|AROA|AIPA|ANPA|ANVA|ABIA|ACCA)[0-9A-Z]{16}/,
          /AIza[A-Za-z0-9_-]{35}/,
          /ya29\.[A-Za-z0-9_-]{20,}/,
          /do[opr]_v1_[a-f0-9]{64}/,
          /(?:sk|pk|rk)_(?:live|test)_[A-Za-z0-9]{16,}/,
          /sq0[a-z]{3}-[A-Za-z0-9_-]{22,43}/,
          /gh[pousr]_[A-Za-z0-9]{36}/,
          /github_pat_[A-Za-z0-9_]{20,}/,
          /gl(?:pat|ptt|rt|soat)-[A-Za-z0-9_-]{20}/,
          /glsa_[A-Za-z0-9]{32}_[A-Fa-f0-9]{8}/,
          /xox[abeoprs]-[A-Za-z0-9-]{10,}/,
          /xapp-[0-9]-[A-Za-z0-9-]{10,}/,
          /SK[0-9a-fA-F]{32}/,
          /SG\.[A-Za-z0-9_-]{22}\.[A-Za-z0-9_-]{43}/,
          /key-[0-9a-f]{32}/,
          /[0-9a-f]{32}-us[0-9]{1,2}/,
          /npm_[A-Za-z0-9]{36}/,
          /pypi-AgEI[A-Za-z0-9_-]{50,}/,
          /dapi[0-9a-f]{32}/,
          /dp\.pt\.[A-Za-z0-9]{40,}/,
          /PMAK-[a-f0-9]{24}-[a-f0-9]{34}/,
          /lin_api_[A-Za-z0-9]{40}/,
          /ntn_[A-Za-z0-9]{40,}/,
          /shp(?:at|ca|pa|ss)_[a-fA-F0-9]{32}/,
          /NR(?:AK|JS|II|MA|RA)-[A-Za-z0-9]{27}/,
          JWT
        ].freeze
        KNOWN_SECRET_RE = Regexp.union(*SK_KEYS, *OTHER_KEYS)
        # `sk-` starts a key at the start of a word, or after an escape (`%3Dsk-`,
        # `\\nsk-`). In `task-confirm-delete-production` it starts nothing.
        AFTER_ESCAPE = /(?<=%\h\h)|(?<=\\[a-z])/
        KEY_START = /(?:(?<![A-Za-z0-9])|#{AFTER_ESCAPE})/
        KNOWN_SECRETS_IN_TEXT = [/#{KEY_START}(?:#{Regexp.union(SK_KEYS)})/, *(OTHER_KEYS - [JWT])].freeze
        # A JWT with the rest of the run it is in, as in `reset-eyJ...`. An escape before it
        # stays. Each run is read once from its start and never again, so that
        # `-eyJ-eyJ-eyJ...` costs no more than its length.
        JWT_RUN = /(?<![A-Za-z0-9_-])((?:(?<=%)\h\h|(?<=\\)[a-z])?)
          (?>(?:(?!#{KEY_START}eyJ)[A-Za-z0-9_-])*)
          eyJ(?>[A-Za-z0-9_-]{10,})\.(?>[A-Za-z0-9_-]{10,})\.(?>[A-Za-z0-9_-]{6,})/x

        module_function

        # Whole private-key blocks are handled by {redact_private_key_blocks} before
        # a value is ever split, so there is no marker check here: the marker
        # contains a space and could never match a single word anyway.
        def secret?(value)
          return false unless value.is_a?(String) && !value.empty?

          n = value.length
          return false if n < MIN_LENGTH
          return true if high_entropy_secret?(value)
          return KNOWN_SECRET_RE.match?(value) if n <= KNOWN_SECRET_MAX_SCAN_LENGTH

          false
        rescue StandardError
          false
        end

        # @return [String] the value with every `-----BEGIN … PRIVATE KEY-----`
        #   block replaced, leaving surrounding text intact
        def redact_private_key_blocks(value)
          return value unless value.include?(PEM_PRIVATE_KEY_HINT)

          value.gsub(PEM_PRIVATE_KEY_BLOCK, REDACTED_VALUE)
        end

        # Known formats only, and only the key itself. One format at a time is about ten
        # times as fast to look for as all together, and most texts hold none.
        def redact_known(value)
          value = redact_private_key_blocks(value)
          value = value.gsub(JWT_RUN, "\\1#{REDACTED_VALUE}") if value.include?('eyJ')
          held = KNOWN_SECRETS_IN_TEXT.select { |format| format.match?(value) } # rubocop:disable Style/SelectByRegexp
          held.empty? ? value : value.gsub(Regexp.union(held), REDACTED_VALUE)
        end

        def path_or_url?(value)
          return true if value.include?('://') || value.include?('\\')
          return false unless value.include?('/')

          value.split('/').count { |segment| !segment.empty? && PATH_WORD_RE.match?(segment) } >= 2
        end

        def high_entropy_secret?(value)
          return false if value.include?(' ') || path_or_url?(value) || UUID_RE.match?(value)

          counts = value.each_char.tally
          distinct = counts.keys
          return false if distinct.any? { |ch| REJECT_CHARS.include?(ch) }

          has_lower = has_upper = has_digit = has_symbol = false
          hex_only = true
          distinct.each do |ch|
            return false if ch.match?(/\s/)

            case ch
            when /[[:lower:]]/
              has_lower = true
              hex_only = false unless HEX_DIGITS.include?(ch)
            when /[[:upper:]]/
              has_upper = true
              hex_only = false unless HEX_DIGITS.include?(ch)
            when /[[:digit:]]/
              has_digit = true
            else
              has_symbol = true
              hex_only = false
            end
          end
          return false if hex_only
          return false if [has_lower, has_upper, has_digit, has_symbol].count(true) < MIN_CHAR_CLASSES

          n = value.length.to_f
          entropy = counts.values.sum do |occurrences|
            p = occurrences / n
            -p * Math.log2(p)
          end
          entropy >= MIN_ENTROPY_BITS
        end
      end
    end
  end
end
