# frozen_string_literal: true

require 'time'

require 'posthog/flag_evaluation_errors'

module PostHog
  # Utility helpers used internally by the SDK.
  #
  # @api private
  module Utils
    module_function

    # public: Return a new hash with keys converted from strings to symbols
    #
    def symbolize_keys(hash)
      hash.transform_keys(&:to_sym)
    end

    # public: Convert hash keys from strings to symbols in place
    #
    def symbolize_keys!(hash)
      hash.replace symbolize_keys hash
    end

    def normalize_flag_evaluation_inputs(groups, person_properties, group_properties)
      [
        symbolize_keys(groups || {}),
        symbolize_keys(person_properties || {}),
        symbolize_keys(group_properties || {}).transform_values { |properties| symbolize_keys(properties) }
      ]
    end

    # public: Return a new hash with keys as strings
    #
    def stringify_keys(hash)
      hash.transform_keys(&:to_s)
    end

    # public: Recursively convert all keys to symbols in a Hash/Array tree
    #
    def deep_symbolize_keys(obj)
      case obj
      when Hash
        obj.each_with_object({}) do |(key, value), result|
          result[key.to_sym] = deep_symbolize_keys(value)
        end
      when Array
        obj.map { |item| deep_symbolize_keys(item) }
      else
        obj
      end
    end

    # public: Returns a new hash with all the date values in the into iso8601
    #         strings
    #
    def isoify_dates(hash)
      hash.transform_values do |v|
        datetime_in_iso8601(v)
      end
    end

    # public: Converts all the date values in the into iso8601 strings in place
    #
    def isoify_dates!(hash)
      hash.replace isoify_dates hash
    end

    def datetime_in_iso8601(datetime)
      case datetime
      when Time
        time_in_iso8601 datetime.getutc
      when DateTime
        datetime.new_offset(0).strftime('%Y-%m-%dT%H:%M:%S.%LZ')
      when Date
        date_in_iso8601 datetime
      else
        datetime
      end
    end

    def time_in_iso8601(time, fraction_digits = 3)
      fraction =
        (('.%06i' % time.usec)[0, fraction_digits + 1] if fraction_digits.positive?) # rubocop:disable Style/FormatString

      "#{time.strftime('%Y-%m-%dT%H:%M:%S')}#{fraction}#{formatted_offset(time, true, 'Z')}"
    end

    def date_in_iso8601(date)
      date.strftime('%F')
    end

    def formatted_offset(time, colon = true, alternate_utc_string = nil)
      (time.utc? && alternate_utc_string) ||
        seconds_to_utc_offset(time.utc_offset, colon)
    end

    def seconds_to_utc_offset(seconds, colon = true)
      format((colon ? UTC_OFFSET_WITH_COLON : UTC_OFFSET_WITHOUT_COLON), (seconds.negative? ? '-' : '+'),
             seconds.abs / 3600, (seconds.abs % 3600) / 60)
    end

    def convert_to_datetime(value, reason:)
      if value.respond_to?(:strftime)
        value

      elsif value.respond_to?(:to_str)
        begin
          DateTime.parse(value)
        rescue ArgumentError
          raise InconclusiveMatchError.new("#{value} is not in a valid date format", reason: reason)
        end
      else
        raise InconclusiveMatchError.new('The date provided must be a string or date object', reason: reason)
      end
    end

    UTC_OFFSET_WITH_COLON = '%s%02d:%02d'
    UTC_OFFSET_WITHOUT_COLON = UTC_OFFSET_WITH_COLON.sub(':', '')

    # TODO: Rename to `valid_regex?` in future version
    def is_valid_regex(regex) # rubocop:disable Naming/PredicatePrefix
      Regexp.new(regex)
      true
    rescue RegexpError
      false
    end

    # public: Get value from hash by symbol key first, then string key
    #         Handles falsy values correctly (unlike ||)
    #
    # hash - Hash to lookup value in
    # key  - Symbol or String key to lookup
    #
    # Returns the value if found, nil otherwise
    def get_by_symbol_or_string_key(hash, key)
      symbol_key = key.to_sym
      string_key = key.to_s

      if hash.key?(symbol_key)
        hash[symbol_key]
      else
        hash[string_key]
      end
    end

    # public: Seconds to wait from a Retry-After header, given as seconds or as an HTTP date, or nil when the
    #         header is absent, malformed or in the past
    #
    def parse_retry_after(value)
      return nil if value.nil? || value.empty?

      seconds = Float(value, exception: false)
      return seconds if seconds&.finite? && seconds >= 0

      parsed_time = Time.httpdate(value)
      delay = parsed_time - Time.now
      delay.positive? ? delay : nil
    rescue ArgumentError
      nil
    end

    # public: Current monotonic clock time in seconds, for measuring durations
    #
    def monotonic_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # Hash that drops its oldest entries when it reaches a maximum length.
    #
    # Eviction is incremental on purpose: the `$feature_flag_called` tracker is
    # built on this, and clearing every entry at capacity would re-arm the
    # dedupe for every distinct_id at once and flood analytics with duplicates.
    #
    # @api private
    class SizeLimitedHash < Hash
      # @param max_length [Integer]
      def initialize(max_length, ...)
        super(...)
        @max_length = max_length
      end

      # @param key [Object]
      # @param value [Object]
      # @return [Object]
      def []=(key, value)
        shift while !key?(key) && length.positive? && length >= @max_length
        super
      end
    end

    # Array that drops the oldest item when it reaches a maximum length.
    #
    # @api private
    class SizeLimitedArray < Array
      # @param max_length [Integer]
      def initialize(max_length)
        super()
        @max_length = max_length
      end

      # @param value [Object]
      # @return [Array]
      def <<(value)
        shift if length >= @max_length
        super
      end
    end
    private_constant :SizeLimitedArray
  end
end
