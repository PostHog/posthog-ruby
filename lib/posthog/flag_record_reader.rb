# frozen_string_literal: true

require 'json'
require 'posthog/feature_flag'

module PostHog
  # Reads the flag records of a /flags response into {FeatureFlag}s.
  #
  # A /flags?v=4 record has one typed `value` (boolean, string, number, object or null) instead of
  # `enabled` and `variant`. A record without `value` comes from a server that does not serve v=4: its
  # value is `variant`, or `enabled` when there is no variant, and its config version is 1.
  #
  # Unknown fields are ignored. A known field with the wrong JSON type makes only its own record
  # unreadable, unless the server marked the record failed: it then stays a failed record.
  #
  # @api private
  module FlagRecordReader
    # A known field of a record has the wrong JSON type.
    class UnreadableField < StandardError; end

    BOOLEAN = [true, false].freeze
    private_constant :UnreadableField, :BOOLEAN

    class << self
      # @param key [String, Symbol] The record's key in `flags`, which is the flag key.
      # @param raw [Object] The decoded record.
      # @return [PostHog::FeatureFlag]
      def read(key, raw)
        raise UnreadableField, 'record' unless raw.is_a?(Hash)

        record = raw.transform_keys(&:to_s)
        # A string that differs from the map key is ignored.
        string(record, 'key')
        fields = record.key?('value') ? typed_fields(record) : older_fields(record)
        FeatureFlag.new(fields.merge('key' => key.to_s))
      rescue UnreadableField => e
        FeatureFlag.new('key' => key.to_s, 'enabled' => false, 'value' => nil, 'failed' => true,
                        'unreadable_field' => (e.message unless record && record['failed'] == true))
      end

      # Whether a /flags response has flags without typed values, so the server may not serve v=4.
      #
      # @param response [Hash] The decoded response, with symbol keys.
      # @return [Boolean]
      def untyped_records?(response)
        flags = response[:flags]
        return flags.each_value.any? { |raw| raw.is_a?(Hash) && !raw.key?(:value) } if flags.is_a?(Hash)

        legacy_flags = response[:featureFlags]
        legacy_flags.is_a?(Hash) && !legacy_flags.empty?
      end

      private

      def typed_fields(record)
        value = typed_value(record['value'])
        failed = boolean(record, 'failed')
        reason = reason_fields(record)
        metadata = object(record, 'metadata')
        metadata_fields = metadata && common_metadata_fields(metadata).merge(
          'config_version' => integer(metadata, 'config_version', 'metadata.'),
          'rule_type' => string(metadata, 'rule_type', 'metadata.'),
          'rule_id' => string(metadata, 'rule_id', 'metadata.'),
          'variant_key' => string(metadata, 'variant_key', 'metadata.'),
          'forced_variant' => boolean(metadata, 'forced_variant', 'metadata.')
        )
        # Checked like every known field, but not kept.
        integer(metadata, 'experiment_id', 'metadata.') if metadata

        # A failed record has no value and no payload, whatever it carries.
        value = nil if failed
        payload = failed ? nil : metadata && metadata['payload']
        # A number or object is its own payload, encoded as servers send payloads.
        payload = encode(value) if value.is_a?(Numeric) || value.is_a?(Hash)
        metadata_fields = (metadata_fields || {}).merge('payload' => payload) if metadata || payload

        {
          'value' => value, 'failed' => failed, 'reason' => reason, 'metadata' => metadata_fields,
          'enabled' => !(value.nil? || value == false), 'variant' => value.is_a?(String) ? value : nil
        }
      end

      # Any rule context in the record is ignored, even when it has the wrong type.
      def older_fields(record)
        metadata = object(record, 'metadata')
        {
          'enabled' => boolean(record, 'enabled'), 'variant' => string(record, 'variant'),
          'failed' => boolean(record, 'failed'), 'reason' => reason_fields(record),
          'metadata' => metadata && common_metadata_fields(metadata).merge(
            'payload' => metadata['payload'], 'config_version' => 1
          )
        }
      end

      def reason_fields(record)
        reason = object(record, 'reason')
        reason && {
          'code' => string(reason, 'code', 'reason.'),
          'condition_index' => integer(reason, 'condition_index', 'reason.'),
          'description' => string(reason, 'description', 'reason.')
        }
      end

      def common_metadata_fields(metadata)
        {
          'id' => integer(metadata, 'id', 'metadata.'),
          'version' => integer(metadata, 'version', 'metadata.'),
          'description' => string(metadata, 'description', 'metadata.'),
          'has_experiment' => boolean(metadata, 'has_experiment', 'metadata.')
        }
      end

      def typed_value(value)
        case value
        when nil, true, false, String, Hash, Integer then value
        when Float
          # Ruby decodes a number beyond the double range, such as 1e400, as infinity.
          value.finite? ? value : raise(UnreadableField, 'value')
        else raise UnreadableField, 'value'
        end
      end

      def encode(value)
        JSON.generate(value)
      rescue JSON::JSONError
        raise UnreadableField, 'value'
      end

      def string(fields, name, path = '')
        value = fields[name]
        value.nil? || value.is_a?(String) ? value : raise(UnreadableField, "#{path}#{name}")
      end

      def boolean(fields, name, path = '')
        value = fields[name]
        value.nil? || BOOLEAN.include?(value) ? value : raise(UnreadableField, "#{path}#{name}")
      end

      # JSON has one number type, so an integral number such as 2.0 is an integer.
      def integer(fields, name, path = '')
        value = fields[name]
        return value if value.nil? || value.is_a?(Integer)
        return value.to_i if value.is_a?(Float) && value.finite? && value == value.floor

        raise UnreadableField, "#{path}#{name}"
      end

      def object(fields, name)
        value = fields[name]
        return if value.nil?

        value.is_a?(Hash) ? value.transform_keys(&:to_s) : raise(UnreadableField, name)
      end
    end
  end
end
