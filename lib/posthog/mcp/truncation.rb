# frozen_string_literal: true

require 'json'
require 'time'

module PostHog
  module MCP
    # Layered truncation so an event fits within a byte budget before capture:
    #
    # 1. Field-level string limits (intent, resource name, metadata fields).
    # 2. Stack-frame limiting and message caps on the `$exception_list` shape.
    # 3. Response content text limits (32KB per text block).
    # 4. Recursive normalization of user-controlled fields (depth/breadth/string caps).
    # 5. Size-targeted truncation: progressive depth reduction, then trimming the
    #    largest strings until under MAX_EVENT_BYTES.
    #
    # Pure functions; the input event is never mutated. Hash keys are strings.
    #
    # @api private
    module Truncation
      MAX_DEPTH = 10
      MAX_BREADTH = 100
      MAX_STRING_LENGTH = 32_768
      # The core client drops any single message
      # larger than `Defaults::Message::MAX_BYTES` (32KB) at batch time, so the
      # internal event is budgeted to leave headroom for the envelope (`$lib`,
      # timestamp, uuid, distinct_id) the client adds around it.
      MAX_EVENT_BYTES = PostHog::Defaults::Message::MAX_BYTES - 2048

      MAX_USER_INTENT_LENGTH = 2048
      MAX_ERROR_MESSAGE_LENGTH = 2048
      MAX_RESOURCE_NAME_LENGTH = 256
      MAX_METADATA_LENGTH = 256
      MAX_NAME_LENGTH = 256
      MAX_REQUEST_MESSAGE_LENGTH = 2048
      MAX_STACK_FRAMES = 50
      MAX_CONTENT_TEXT_LENGTH = 32_768

      TRUNCATION_SUFFIX = '...'

      METADATA_FIELDS = [
        ['user_intent', MAX_USER_INTENT_LENGTH],
        ['resource_name', MAX_RESOURCE_NAME_LENGTH],
        ['server_name', MAX_METADATA_LENGTH],
        ['server_version', MAX_METADATA_LENGTH],
        ['client_name', MAX_METADATA_LENGTH],
        ['client_version', MAX_METADATA_LENGTH],
        ['error_type', MAX_METADATA_LENGTH],
        ['client_user_agent', MAX_METADATA_LENGTH],
        ['vendor_client', MAX_METADATA_LENGTH],
        ['llm_model', MAX_METADATA_LENGTH]
      ].freeze

      # Includes user-supplied `properties` (custom events, `event_properties`,
      # `capture_tool_call`): a large numeric array cannot be shrunk by string
      # trimming, so it must take part in depth/breadth reduction or the core
      # client drops the whole message at batch time.
      NORMALIZED_FIELDS = %w[parameters response input_requests input_responses identify_actor_data error
                             properties].freeze
      # Depth reduction stops where each request still shows its method and each answer its action.
      MIN_DEPTHS = { 'input_requests' => 2, 'input_responses' => 2 }.freeze
      # Who and what an event belongs to. A shorter id would file it under someone else,
      # so these are never cut: an event that cannot fit without them is dropped whole.
      IDENTITY_FIELDS = %w[identify_actor_given_id session_id groups distinct_id].freeze
      # The same, inside a built payload's properties.
      IDENTITY_PROPERTIES = %w[$session_id $groups].freeze
      # Sent whole or not at all: an event that cannot fit with them drops them, never a part.
      WHOLE_FIELD = 'client_capabilities'
      WHOLE_PROPERTY = Property::CLIENT_CAPABILITIES
      # What the keys and methods of a round are cut to, when they alone are too big.
      ROUND_SHRINK_STEPS = [64, 32, 16, 8].freeze
      # How far they are cut to make room for the client capabilities: a standard
      # method name such as `sampling/createMessage` stays whole for an optional property.
      ROUND_SHRINK_STEPS_WITH_CAPABILITIES = [64, 32].freeze

      module_function

      # Recursively normalize a value: cap strings, coerce non-serializable
      # values, convert times, detect cycles, and bound depth/breadth.
      def normalize(value, depth = MAX_DEPTH, max_breadth = MAX_BREADTH, max_string_length = MAX_STRING_LENGTH)
        visit(value, depth, max_breadth, max_string_length, {}.compare_by_identity)
      end

      def visit(value, remaining_depth, max_breadth, max_string_length, memo)
        case value
        when nil, true, false, Integer then value
        when Float
          return '[NaN]' if value.nan?
          return (value.positive? ? '[Infinity]' : '[-Infinity]') if value.infinite?

          value
        when String
          value.length > max_string_length ? value[0, max_string_length] + TRUNCATION_SUFFIX : value
        when Symbol then value.to_s
        when Time then value.utc.iso8601(3)
        when Proc, Method
          name = value.respond_to?(:name) ? value.name : nil
          "[Function: #{name || '<anonymous>'}]"
        when Array
          return '[Circular ~]' if memo.key?(value)
          return '[Array]' if remaining_depth <= 0

          memo[value] = true
          result = visit_array(value, remaining_depth - 1, max_breadth, max_string_length, memo)
          memo.delete(value)
          result
        when Hash
          return '[Circular ~]' if memo.key?(value)
          return '[Object]' if remaining_depth <= 0

          memo[value] = true
          result = visit_object(value, remaining_depth - 1, max_breadth, max_string_length, memo)
          memo.delete(value)
          result
        else
          value.respond_to?(:iso8601) ? value.iso8601 : value.to_s
        end
      end

      def visit_array(array, remaining_depth, max_breadth, max_string_length, memo)
        result = []
        array.each_with_index do |item, index|
          if index >= max_breadth
            result << '[MaxProperties ~]'
            break
          end
          result << visit(item, remaining_depth, max_breadth, max_string_length, memo)
        end
        result
      end

      def visit_object(hash, remaining_depth, max_breadth, max_string_length, memo)
        result = {}
        count = 0
        hash.each do |key, val|
          if count >= max_breadth
            result['...'] = '[MaxProperties ~]'
            break
          end
          result[key.to_s] = visit(val, remaining_depth, max_breadth, max_string_length, memo)
          count += 1
        end
        result
      end

      def truncate_string(value, max_length)
        return value unless value.is_a?(String) && value.length > max_length

        value[0, max_length] + TRUNCATION_SUFFIX
      end

      # At most `max_length` characters, the suffix included.
      def truncate_text(value, max_length)
        return value unless value.is_a?(String) && value.length > max_length

        value[0, max_length - TRUNCATION_SUFFIX.length] + TRUNCATION_SUFFIX
      end

      def truncate_stack_frames(frames)
        return frames unless frames.is_a?(Array) && frames.length > MAX_STACK_FRAMES

        half = MAX_STACK_FRAMES / 2
        frames[0, half] + frames[-half, half]
      end

      def truncate_exception_list(error)
        list = error['$exception_list']
        return error unless list.is_a?(Array)

        truncated = list.map do |exception|
          next exception unless exception.is_a?(Hash)

          nxt = exception.dup
          nxt['value'] = truncate_string(nxt['value'], MAX_ERROR_MESSAGE_LENGTH) if nxt['value'].is_a?(String)
          stacktrace = nxt['stacktrace']
          if stacktrace.is_a?(Hash) && stacktrace['frames'].is_a?(Array) && !stacktrace['frames'].empty?
            nxt['stacktrace'] = stacktrace.merge('frames' => truncate_stack_frames(stacktrace['frames']))
          end
          nxt
        end
        error.merge('$exception_list' => truncated)
      end

      def truncate_response_content(response)
        return response unless response.is_a?(Hash)

        content = response['content']
        return response unless content.is_a?(Array)

        new_content = content.map do |block|
          if block.is_a?(Hash) && block['type'] == 'text' && block['text'].is_a?(String) &&
             block['text'].length > MAX_CONTENT_TEXT_LENGTH
            block.merge('text' => block['text'][0, MAX_CONTENT_TEXT_LENGTH] + TRUNCATION_SUFFIX)
          else
            block
          end
        end
        response.merge('content' => new_content)
      end

      # Byte size of the compact JSON encoding, coercing non-JSON values like the
      # transport would.
      def json_byte_size(value)
        JSON.generate(jsonable(value)).bytesize
      end

      def jsonable(value)
        case value
        when Hash then value.to_h { |k, v| [k.to_s, jsonable(v)] }
        when Array then value.map { |v| jsonable(v) }
        when String, Integer, true, false, nil then value
        when Float then value.finite? ? value : value.to_s
        when Time then value.utc.iso8601(3)
        else
          value.respond_to?(:iso8601) ? value.iso8601 : value.to_s
        end
      end

      def collect_string_paths(obj, current_path, results)
        case obj
        when String
          results << { path: current_path.dup, length: obj.length } if obj.length > 100
        when Array
          obj.each_with_index { |item, i| collect_string_paths(item, current_path + [i.to_s], results) }
        when Hash
          obj.each do |key, value|
            next if identity?(current_path, key.to_s) || whole?(current_path, key.to_s)

            collect_string_paths(value, current_path + [key.to_s], results)
          end
        end
      end

      def identity?(path, key)
        (path.empty? && IDENTITY_FIELDS.include?(key)) || (path == ['properties'] && IDENTITY_PROPERTIES.include?(key))
      end

      def whole?(path, key)
        (path.empty? && key == WHOLE_FIELD) || (path == ['properties'] && key == WHOLE_PROPERTY)
      end

      def get_nested_value(obj, path)
        path.reduce(obj) do |current, key|
          case current
          when Array then current[key.to_i]
          when Hash then current[key]
          else return nil
          end
        end
      end

      def set_nested_value(obj, path, value)
        parent = path.empty? ? nil : get_nested_value(obj, path[0...-1])
        case parent
        when Array then parent[path.last.to_i] = value
        when Hash then parent[path.last] = value
        end
      end

      def deep_copy(obj)
        case obj
        when Hash then obj.to_h { |k, v| [k, deep_copy(v)] }
        when Array then obj.map { |v| deep_copy(v) }
        else obj
        end
      end

      def truncate_largest_fields(obj, max_bytes)
        result = deep_copy(obj)

        10.times do
          current_size = json_byte_size(result)
          return result if current_size <= max_bytes

          excess = current_size - max_bytes
          string_paths = []
          collect_string_paths(result, [], string_paths)
          string_paths.sort_by! { |entry| -entry[:length] }
          break if string_paths.empty?

          remaining = excess + 200
          truncated = false
          string_paths.each do |entry|
            break if remaining <= 0

            length = entry[:length]
            reduction = [remaining, length / 2].min
            next if reduction < 10

            new_length = length - reduction
            current_value = get_nested_value(result, entry[:path])
            next unless current_value.is_a?(String)

            set_nested_value(result, entry[:path], current_value[0, new_length] + TRUNCATION_SUFFIX)
            remaining -= reduction
            truncated = true
          end

          break unless truncated
        end

        result
      end

      def truncate_to_size(event, fields = NORMALIZED_FIELDS)
        return event if json_byte_size(event) <= MAX_EVENT_BYTES

        # Trim the largest strings first so a big tool response keeps its shape
        # (the budget here is tight enough that depth reduction alone would turn
        # a `content` array into "[Array]").
        trimmed = truncate_largest_fields(event, MAX_EVENT_BYTES)
        return trimmed if json_byte_size(trimmed) <= MAX_EVENT_BYTES

        (MAX_DEPTH - 1).downto(1) do |depth|
          reduced = event.dup
          fields.each do |field|
            floor = MIN_DEPTHS.fetch(field, 1)
            reduced[field] = normalize(reduced[field], [depth, floor].max) unless reduced[field].nil?
          end
          return reduced if json_byte_size(reduced) <= MAX_EVENT_BYTES
        end

        minimal = event.dup
        fields.each do |field|
          minimal[field] = normalize(minimal[field], MIN_DEPTHS.fetch(field, 1)) unless minimal[field].nil?
        end
        truncate_largest_fields(minimal, MAX_EVENT_BYTES)
      end

      # The last resort for an event that carries a round, because one that is still
      # too big would be lost whole. Never for a payload `before_send` returned, whose
      # `properties` is the whole event. The parameters and the response go first,
      # then the round's names. Each request keeps its method. The host's own
      # properties are never dropped: they can hold `$process_person_profile: false`.
      def shrink_round(event, steps = ROUND_SHRINK_STEPS)
        return event if event['input_requests'].nil? && event['input_responses'].nil?
        return event if json_byte_size(event) <= MAX_EVENT_BYTES

        shrunk = event.merge(event.slice('parameters', 'response').compact.transform_values { |v| normalize(v, 0) })
        steps.each do |step|
          return shrunk if json_byte_size(shrunk) <= MAX_EVENT_BYTES

          shrunk = shrunk.merge(shorten_names(shrunk, step))
        end
        shrunk
      end

      def shorten_names(event, length)
        fields = {}
        methods = event['input_request_methods']
        fields['input_request_methods'] = methods.map { |method| truncate_text(method, length) } if methods
        requests = event['input_requests']&.transform_values do |request|
          request.key?('method') ? request.merge('method' => truncate_text(request['method'], length)) : request
        end
        fields['input_requests'] = shorten_keys(requests, length) if requests
        fields['input_responses'] = shorten_keys(event['input_responses'], length) if event['input_responses']
        fields
      end

      # A cut key ends in a number no other key has, so no entry is lost.
      def shorten_keys(entries, length)
        taken = entries.keys.reject { |key| key.length > length }
        entries.each_with_index.to_h do |(key, entry), index|
          next [key, entry] if key.length <= length

          number = index
          number += entries.size while taken.include?(cut_key(key, length, number))
          taken << cut_key(key, length, number)
          [taken.last, entry]
        end
      end

      def cut_key(key, length, number)
        suffix = "~#{number}"
        key[0, length - suffix.length] + suffix
      end

      # Re-apply the byte budget to a built payload a `before_send` hook returned.
      # The hook runs after {truncate_event}, so it can grow an event back over
      # the transport's per-message limit, where the batch would drop it whole;
      # trimming here costs the enrichment its bulk instead of the whole event.
      #
      # @param payload [Hash] a payload from {EventBuilder.build}, post-hook
      # @return [Hash] a payload within the byte budget
      def truncate_payload(payload)
        return payload unless payload.is_a?(Hash)

        key = payload.key?(:properties) && !payload.key?('properties') ? :properties : 'properties'
        properties = payload[key]
        return truncate_to_size(payload, [key]) unless properties.is_a?(Hash) && properties.key?(WHOLE_PROPERTY)
        return payload if json_byte_size(payload) <= MAX_EVENT_BYTES

        # String cuts skip the capabilities, so other strings make room for them.
        # Depth reduction would turn the array into a placeholder, so then the
        # other properties are fitted alone and the array goes back if it fits.
        capabilities = properties[WHOLE_PROPERTY]
        kept = truncate_to_size(payload, [key])
        intact = kept[key].is_a?(Hash) && kept[key][WHOLE_PROPERTY] == capabilities
        return kept if intact && json_byte_size(kept) <= MAX_EVENT_BYTES

        without = truncate_to_size(payload.merge(key => properties.except(WHOLE_PROPERTY)), [key])
        return without unless without[key].is_a?(Hash)

        restored = without.merge(key => without[key].merge(WHOLE_PROPERTY => capabilities))
        json_byte_size(restored) <= MAX_EVENT_BYTES ? restored : without
      end

      # @param event [Hash] internal event with string keys
      # @return [Hash] new event within the byte budget
      def truncate_event(event)
        # A host property of that name is never sent, so it takes no room.
        custom = event['properties']
        if custom.is_a?(Hash) && custom.key?(WHOLE_PROPERTY)
          event = event.merge('properties' => custom.except(WHOLE_PROPERTY))
        end
        return fit_event(event) if event[WHOLE_FIELD].nil?

        # The capabilities are the optional property that goes last, as the spec
        # orders: every other field shrinks first to make room for them, the
        # last-resort shrink of a round's keys and methods included, down to 32
        # characters. No step cuts them, so they go whole when the event still does
        # not fit, and only then are the round's names cut further.
        with = fit_event(event, ROUND_SHRINK_STEPS_WITH_CAPABILITIES)
        return with if json_byte_size(with) <= MAX_EVENT_BYTES

        fit_event(event.except(WHOLE_FIELD))
      end

      def fit_event(event, round_steps = ROUND_SHRINK_STEPS)
        result = event.dup

        METADATA_FIELDS.each do |key, max_length|
          result[key] = truncate_string(result[key], max_length) if result[key].is_a?(String)
        end

        result['error'] = truncate_exception_list(result['error']) if result['error'].is_a?(Hash)
        result['response'] = truncate_response_content(result['response']) unless result['response'].nil?

        NORMALIZED_FIELDS.each do |field|
          result[field] = normalize(result[field]) unless result[field].nil?
        end

        shrink_round(truncate_to_size(result), round_steps)
      end
    end
  end
end
