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
    REASON_FIELDS = { code: :string, condition_index: :integer, description: :string }.freeze
    METADATA_FIELDS = {
      id: :integer, version: :integer, description: :string, has_experiment: :boolean, payload: :any
    }.freeze
    # `experiment_id` is checked like every known field, but {FeatureFlagMetadata} does not keep it.
    TYPED_METADATA_FIELDS = METADATA_FIELDS.merge(
      config_version: :integer, rule_type: :string, rule_id: :string, variant_key: :string,
      forced_variant: :boolean, experiment_id: :integer
    ).freeze
    private_constant :UnreadableField, :BOOLEAN, :REASON_FIELDS, :METADATA_FIELDS, :TYPED_METADATA_FIELDS

    class << self
      # @param key [String, Symbol] The record's key in `flags`, which is the flag key.
      # @param raw [Object] The decoded record, with symbol keys.
      # @return [PostHog::FeatureFlag]
      def read(key, raw)
        raise UnreadableField, 'record' unless raw.is_a?(Hash)

        # A string that differs from the map key is ignored.
        string(raw, :key)
        fields = raw.key?(:value) ? typed_fields(raw) : older_fields(raw)
        FeatureFlag.new(fields.merge('key' => key.to_s))
      rescue UnreadableField => e
        FeatureFlag.new('key' => key.to_s, 'enabled' => false, 'value' => nil, 'failed' => true,
                        'unreadable_field' => (e.message unless raw.is_a?(Hash) && raw[:failed] == true))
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
        value = typed_value(record[:value])
        failed = boolean(record, :failed)
        reason = nested_fields(record, :reason, REASON_FIELDS)
        metadata = nested_fields(record, :metadata, TYPED_METADATA_FIELDS)
        if failed
          # A failed record has no value and no payload, whatever it carries.
          value = nil
          metadata&.store('payload', nil)
        end
        # A number or object is its own payload, encoded as servers send payloads.
        (metadata ||= {})['payload'] = encode(value) if value.is_a?(Numeric) || value.is_a?(Hash)

        {
          'value' => value, 'failed' => failed, 'reason' => reason, 'metadata' => metadata,
          'enabled' => !(value.nil? || value == false), 'variant' => value.is_a?(String) ? value : nil
        }
      end

      # Any rule context in the record is ignored, even when it has the wrong type.
      def older_fields(record)
        {
          'enabled' => boolean(record, :enabled), 'variant' => string(record, :variant),
          'failed' => boolean(record, :failed), 'reason' => nested_fields(record, :reason, REASON_FIELDS),
          'metadata' => nested_fields(record, :metadata, METADATA_FIELDS)&.merge('config_version' => 1)
        }
      end

      # Reads an object member into a hash with string keys, checking each field in `types`.
      def nested_fields(record, name, types)
        fields = record[name]
        return if fields.nil?
        raise UnreadableField, name.to_s unless fields.is_a?(Hash)

        types.to_h { |field, type| [field.to_s, send(type, fields, field, "#{name}.")] }
      end

      def any(fields, name, _path)
        fields[name]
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
    end
  end
end
