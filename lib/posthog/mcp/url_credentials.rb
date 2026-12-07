# frozen_string_literal: true

module PostHog
  module MCP
    # Redacts the credentials in URLs: the user info, and the value of any query
    # or fragment field named like a credential. It edits in place and never
    # re-encodes, so the rest of the text stays byte for byte, and running it
    # twice changes nothing.
    #
    # @api private
    module UrlCredentials
      REDACTED_VALUE = '[redacted]'
      # No authority is needed: an MCP resource URI may have none (`resource:guide?token=...`).
      URL = /[a-z][a-z0-9+.-]{0,63}:[^\s<>"]+/i
      # Up to the last `@`. The personal data pass may already have read
      # `password@host.com` as an email, so its marker ends user info too.
      USER_INFO = %r{(?<=://)[^\s/?#<>"]*(?:@|\[redacted\])}
      FIELD = /([?&#])([^=&?#]*)=([^&#]+)/
      # Where a field can start inside another field's value (`?a=1;token=x`, `?next=/cb?token=x`).
      NESTED_FIELD_SEPARATOR = /[;?&#]/
      # Any segment of a name counts, so `private_token` and `X-Amz-Signature` match.
      # `sort_key` matches too: losing a harmless value is the accepted cost.
      SENSITIVE_SEGMENT = %r{(?:\A|[-_./;\[\]])(?:auth|token|secret|password|passwd|pwd|credential|signature|sig|key|
        hmac|sas|bearer|jwt|session|sessionid)(?:[-_./;\[\]]|\z)}ix
      # Matched whole: as a segment, `code` would also match `country_code`.
      SENSITIVE_NAME = /\A(?:code|AWSAccessKeyId|GoogleAccessId|Policy)\z/i
      ENCODED_ASCII = /%([0-7]\h)/
      MAX_DECODES = 3

      module_function

      # @param text [String]
      # @return [String]
      def redact(text)
        return text unless text.include?(':')

        text.gsub(URL) do |url|
          redacted = url.gsub(USER_INFO) { |info| info.end_with?('@') ? "#{REDACTED_VALUE}@" : REDACTED_VALUE }
          redacted.gsub(FIELD) do |field|
            separator = Regexp.last_match(1)
            name = Regexp.last_match(2)
            secret_field?(name, Regexp.last_match(3)) ? "#{separator}#{name}=#{REDACTED_VALUE}" : field
          end
        end
      end

      # A value still encoded after {MAX_DECODES} is dropped unread. Otherwise it
      # is fully decoded, so reading a URL inside it goes one level deep and stops.
      def secret_field?(name, value)
        decoded_name = decode(name)
        decoded = decode(value)
        return true if decoded_name.nil? || decoded.nil?
        return true if sensitive_name?(decoded_name) || names_a_credential?(decoded)

        decoded != value && redact(decoded) != decoded
      end

      def names_a_credential?(value)
        value.split(NESTED_FIELD_SEPARATOR).any? { |piece| piece.include?('=') && sensitive_name?(piece[/\A[^=]*/]) }
      end

      def sensitive_name?(name)
        Sanitization.redact_key?(name) || SENSITIVE_SEGMENT.match?(name) || SENSITIVE_NAME.match?(name)
      end

      # Decodes ASCII only, so the result is always valid text.
      #
      # @return [String, nil] nil when the text is still encoded after {MAX_DECODES}
      def decode(text)
        MAX_DECODES.times { text = text.gsub(ENCODED_ASCII) { Regexp.last_match(1).hex.chr } }
        text unless ENCODED_ASCII.match?(text)
      end
    end
  end
end
