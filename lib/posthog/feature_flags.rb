# frozen_string_literal: true

require 'concurrent'
require 'net/http'
require 'json'
require 'posthog/version'
require 'posthog/logging'
require 'posthog/defaults'
require 'posthog/backoff_policy'
require 'posthog/feature_flag'
require 'posthog/feature_flag_result'
require 'posthog/flag_definition_cache'
require 'posthog/unresolved_flag_reason'
require 'posthog/flag_evaluation_errors'
require 'posthog/known_absent_property_keys'
require 'digest'

module PostHog
  # Polls and evaluates feature flag definitions for {PostHog::Client}.
  #
  # @api private
  class FeatureFlagsPoller
    include PostHog::Logging
    include PostHog::Utils

    # When several causes apply to one flag, the spec reports the first reason in this order, so
    # every SDK picks the same reason whatever order it inspects the filters in.
    UNRESOLVED_REASON_PRECEDENCE = [
      UnresolvedFlagReason::EXPERIENCE_CONTINUITY,
      UnresolvedFlagReason::UNSUPPORTED_DEFINITION,
      UnresolvedFlagReason::UNRESOLVED_DEPENDENCY,
      UnresolvedFlagReason::MISSING_CONTEXT
    ].freeze
    # Same bound as the other server SDKs.
    MAX_FLAG_DEPENDENCY_DEPTH = 100
    # Bounds each flag definition cache provider call, so a hung cache backend cannot stall loading, polling or
    # shutdown. Matches the other server SDKs.
    CACHE_PROVIDER_CALL_TIMEOUT_SECONDS = 10

    # A cache provider call timed out, was skipped because an earlier call has not returned, or raised an error
    # outside StandardError, such as NotImplementedError.
    class CacheProviderCallError < StandardError; end
    # Path-dependent results are not cached, so a cycle or an over-deep chain could repeat work. Past this many
    # dependency evaluations in one flag evaluation, the remaining dependencies are inconclusive.
    MAX_FLAG_DEPENDENCY_EVALUATIONS = 10_000
    # With polling disabled, a failed first load is retried on flag reads no sooner than this backoff after the
    # last failed attempt. It starts at the initial value and doubles after each failure, up to the maximum.
    INITIAL_LOAD_RETRY_BACKOFF_SECONDS = 5
    MAX_INITIAL_LOAD_RETRY_BACKOFF_SECONDS = 60
    # Cached for a dependency that requires the server, so a later lookup requires it too without re-evaluating.
    DEPENDENCY_REQUIRES_SERVER = Object.new.freeze

    # Operator groups that share one branch in both match_property_value and assert_filter_supported,
    # so the load-time check stays in step with evaluation.
    REGEX_OPERATORS = %w[regex not_regex].freeze
    NUMERIC_OPERATORS = %w[gt gte lt lte].freeze
    DATE_OPERATORS = %w[is_date_before is_date_after].freeze
    SEMVER_COMPARISON_OPERATORS = %w[semver_eq semver_neq semver_gt semver_gte semver_lt semver_lte].freeze
    SEMVER_RANGE_OPERATORS = %w[semver_tilde semver_caret semver_wildcard].freeze
    # Every property-filter operator this SDK evaluates locally.
    LOCAL_OPERATORS = (%w[exact is_not is_set is_not_set icontains not_icontains starts_with not_starts_with
                          ends_with not_ends_with] +
                       REGEX_OPERATORS + NUMERIC_OPERATORS + DATE_OPERATORS +
                       SEMVER_COMPARISON_OPERATORS + SEMVER_RANGE_OPERATORS).freeze

    SEMVER_MAX_U64 = (1 << 64) - 1
    # Unicode White_Space characters trimmed by the flags service (Rust str::trim).
    # Ruby's String#strip trims NUL and omits non-ASCII Unicode whitespace.
    SEMVER_NON_WHITESPACE = /[^\u0009-\u000D\u0020\u0085\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000]/
    SEMVER_INTEGER = '(?:0|[1-9][0-9]*)'
    SEMVER_PRE_RELEASE_PART = "(?:#{SEMVER_INTEGER}|[0-9]*[A-Za-z-][0-9A-Za-z-]*)".freeze
    SEMVER_PRE_RELEASE = "#{SEMVER_PRE_RELEASE_PART}(?:\\.#{SEMVER_PRE_RELEASE_PART})*".freeze
    SEMVER_BUILD = '[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*'
    SEMVER_VERSION_PATTERN = /\A
      (#{SEMVER_INTEGER})\.(#{SEMVER_INTEGER})\.(#{SEMVER_INTEGER})
      (?:-(#{SEMVER_PRE_RELEASE}))?
      (?:\+(#{SEMVER_BUILD}))?
    \z/x
    # A version requirement: a version that may end early, or in wildcard components.
    SEMVER_REQUIREMENT_PATTERN = /\A
      (?<major>#{SEMVER_INTEGER})
      (?:
        (?<any_minor>\.[xX*](?:\.[xX*])?)
        |\.(?<minor>#{SEMVER_INTEGER})
        (?:
          (?<any_patch>\.[xX*])
          |\.(?<patch>#{SEMVER_INTEGER})(?:-(?<pre>#{SEMVER_PRE_RELEASE}))?(?:\+#{SEMVER_BUILD})?
        )?
      )?
    \z/x
    SemverVersion = Struct.new(:major, :minor, :patch, :pre, :build)
    SemverRequirement = Struct.new(:kind, :major, :minor, :patch, :pre)
    private_constant :SEMVER_RANGE_OPERATORS, :SEMVER_MAX_U64, :SEMVER_NON_WHITESPACE,
                     :SEMVER_INTEGER, :SEMVER_PRE_RELEASE_PART, :SEMVER_PRE_RELEASE, :SEMVER_BUILD,
                     :SEMVER_VERSION_PATTERN, :SEMVER_REQUIREMENT_PATTERN, :SemverVersion, :SemverRequirement

    # @param polling_interval [Numeric, String, false, nil] Seconds between local feature flag definition polls.
    #   +0+ or +nil+ disables automatic polling (definitions still load once at startup and on manual reload, and
    #   flag reads retry a failed first load with a backoff). Values below
    #   {Defaults::FeatureFlags::MIN_POLLING_INTERVAL_SECONDS}, including negatives, are raised to that minimum.
    #   A numeric String is converted to a number; +false+, or any other value that is not a number, uses
    #   {Defaults::FeatureFlags::POLLING_INTERVAL_SECONDS} (with a warning, except for +false+).
    # @param secret_key [String, nil] Credential used to fetch local evaluation definitions. Accepts either a
    #   Personal API Key (`phx_...`) or a Project Secret API Key (`phs_...`).
    # @param project_api_key [String] Project API key.
    # @param host [String] PostHog API host URL.
    # @param feature_flag_request_timeout_seconds [Integer] Timeout for feature flag requests.
    # @param on_error [Proc, nil] Callback invoked as `on_error.call(status, error)`.
    # @param flag_definition_cache_provider [Object, nil] Optional {FlagDefinitionCacheProvider} implementation.
    # @param feature_flag_request_max_retries [Integer, nil] Retries after a transient network error or retryable
    #   HTTP response status on a flag request. Defaults to {Defaults::FeatureFlags::FLAG_REQUEST_MAX_RETRIES}.
    #   Set to 0 to disable retrying.
    # @param async_load [Boolean] When true, flag definitions are fetched only on the poller thread: an
    #   immediate first tick at construction, then the regular polling cadence, which keeps retrying until a
    #   load succeeds. With polling disabled, a background load runs at construction and, if it fails, flag
    #   reads retry it in the background with the same backoff as without async_load.
    # @param user_agent [String] User-Agent header sent with feature flag requests.
    # @param flag_definitions_update_mutex [Mutex] Internal lock shared with flag-called deduplication.
    # @param on_flag_definitions_updated [Proc, nil] Internal callback after definitions are applied or discarded,
    #   called while holding flag_definitions_update_mutex.
    def initialize(
      polling_interval,
      secret_key,
      project_api_key,
      host,
      feature_flag_request_timeout_seconds,
      on_error = nil,
      flag_definition_cache_provider: nil,
      feature_flag_request_max_retries: nil,
      async_load: false,
      user_agent: "posthog-ruby/#{PostHog::VERSION}",
      on_flag_definitions_updated: nil,
      flag_definitions_update_mutex: Mutex.new
    )
      # Without local evaluation no poller runs, so an interval needing correction is not worth a warning.
      @polling_interval = resolve_polling_interval(
        polling_interval,
        warn: !(secret_key.nil? && flag_definition_cache_provider.nil?)
      )
      @secret_key = secret_key
      @project_api_key = project_api_key
      @host = host
      @feature_flags = Concurrent::Array.new
      @group_type_mapping = Concurrent::Hash.new
      @cohorts = Concurrent::Hash.new
      @loaded_flags_successfully_once = Concurrent::AtomicBoolean.new
      # Unlike @loaded_flags_successfully_once, a quota-limited response does not reset this.
      @definitions_loaded_ever = Concurrent::AtomicBoolean.new
      @initial_load_retry_mutex = Mutex.new
      @initial_load_retry_backoff = INITIAL_LOAD_RETRY_BACKOFF_SECONDS
      @next_initial_load_retry_at = nil
      @loads_in_flight = 0
      # A fork drops the parent's load threads, so a child resets the load counter it inherited.
      @initial_load_retry_pid = Process.pid
      @feature_flags_by_key = nil
      @feature_flag_request_timeout_seconds = feature_flag_request_timeout_seconds
      @feature_flag_request_max_retries =
        feature_flag_request_max_retries || Defaults::FeatureFlags::FLAG_REQUEST_MAX_RETRIES
      @on_error = on_error || proc { |status, error| }
      @quota_limited = Concurrent::AtomicBoolean.new(false)
      @flags_etag = Concurrent::AtomicReference.new(nil)
      @flag_definitions_loaded_at = Concurrent::AtomicReference.new(nil)
      @async_load = async_load
      @user_agent = user_agent
      @on_flag_definitions_updated = on_flag_definitions_updated
      @flag_definitions_update_mutex = flag_definitions_update_mutex
      # Server-controlled gate for minimal `$feature_flag_called` events, read
      # from the top-level `minimal_flag_called_events` key of the local
      # evaluation definitions payload. false when the server does not send it.
      @minimal_flag_called_events = false
      # Definition fingerprint per flag key already warned about as never locally resolvable.
      @warned_unresolvable_flags = {}
      @definition_snapshot = Concurrent::AtomicReference.new({
        flags: @feature_flags, flags_by_key: @feature_flags_by_key,
        group_type_mapping: @group_type_mapping, cohorts: @cohorts,
        minimal_flag_called_events: @minimal_flag_called_events, property_matching_version: 1
      }.freeze)
      @flag_definition_cache_provider = flag_definition_cache_provider
      FlagDefinitionCacheProvider.validate!(@flag_definition_cache_provider) if @flag_definition_cache_provider
      @cache_provider_call_mutex = Mutex.new
      @cache_provider_call_finished = ConditionVariable.new
      @cache_provider_call_running = nil
      @cache_provider_call_abandoned = false
      @cache_provider_shutdown_deferred = false
      @cache_provider_call_pid = Process.pid
      @cache_provider_fork_mutex = Mutex.new

      @shut_down = Concurrent::AtomicBoolean.new(false)
      # nil when automatic polling is disabled.
      @task =
        if @polling_interval
          Concurrent::TimerTask.new(
            execution_interval: @polling_interval,
            run_now: @async_load
          ) { _load_feature_flags }
        end

      # Local evaluation can load definitions from either the API or an external cache.
      if @secret_key.nil? && @flag_definition_cache_provider.nil?
        logger.info 'No secret_key or flag_definition_cache_provider provided, disabling local evaluation'
        @loaded_flags_successfully_once.make_true
      else
        unless @polling_interval
          logger.warn(
            '[FEATURE FLAGS] Automatic flag definition polling is disabled; flag definitions refresh only when ' \
            'reload_feature_flags is called'
          )
        end
        # load once synchronously before timer, unless @async_load
        load_feature_flags unless @async_load
        if @task
          @task.execute
        elsif @async_load
          # Polling is disabled, so there is no timer tick to perform the async initial load. A failure starts
          # the same read-triggered retry backoff as a failed synchronous initial load.
          _load_feature_flags_without_polling(true, in_background: true)
        end
      end
    end

    def load_feature_flags(force_reload = false)
      return if @loaded_flags_successfully_once.true? && !force_reload

      if @task
        # With async_load, only the poller thread fetches until a load succeeds.
        return if @async_load && !force_reload

        return _load_feature_flags
      end

      _load_feature_flags_without_polling(force_reload, in_background: @async_load && !force_reload)
    end

    # Whether flag definitions are currently loaded. False until the first
    # successful load, and false again if a quota-limited (402) response
    # discards them.
    def definitions_loaded?
      !@flag_definitions_loaded_at.value.nil?
    end

    # Epoch milliseconds of the last successful definitions load, or nil.
    def flag_definitions_loaded_at
      @flag_definitions_loaded_at.value
    end

    attr_reader :feature_flags_by_key, :minimal_flag_called_events

    def get_feature_variants(
      distinct_id,
      groups = {},
      person_properties = {},
      group_properties = {},
      only_evaluate_locally = false,
      raise_on_error = false,
      known_absent: nil
    )
      groups, person_properties, group_properties = normalize_flag_evaluation_inputs(
        groups, person_properties, group_properties
      )
      # TODO: Convert to options hash for easier argument passing
      flags_data = get_all_flags_and_payloads(
        distinct_id,
        groups,
        person_properties,
        group_properties,
        only_evaluate_locally,
        raise_on_error,
        known_absent: known_absent
      )

      if flags_data.key?(:featureFlags)
        stringify_keys(flags_data[:featureFlags] || {})
      else
        logger.debug "Missing feature flags key: #{flags_data.to_json}"
        {}
      end
    end

    def get_feature_payloads(
      distinct_id,
      groups = {},
      person_properties = {},
      group_properties = {},
      _only_evaluate_locally = false,
      known_absent: nil, device_id: nil
    )
      flags_data = get_all_flags_and_payloads(
        distinct_id,
        groups,
        person_properties,
        group_properties,
        known_absent: known_absent, device_id: device_id
      )

      if flags_data.key?(:featureFlagPayloads)
        stringify_keys(flags_data[:featureFlagPayloads] || {})
      else
        logger.debug "Missing feature flag payloads key: #{flags_data.to_json}"
        {}
      end
    end

    def get_flags(distinct_id, groups = {}, person_properties = {}, group_properties = {}, flag_keys = nil,
                  disable_geoip = nil, known_absent: nil, device_id: nil)
      flag_keys = flag_keys.map(&:to_s) if flag_keys.is_a?(Array)
      groups, group_properties = without_non_finite_group_keys(groups, group_properties)
      request_data = {
        distinct_id: distinct_id,
        groups: groups,
        person_properties: person_properties,
        group_properties: group_properties
      }
      request_data.merge!(known_absent.request_fields) if known_absent
      device_id = FeatureFlagsPoller.usable_device_id(device_id)
      request_data[:device_id] = device_id unless device_id.nil?
      request_data[:flag_keys_to_evaluate] = flag_keys if flag_keys && !flag_keys.empty?
      # The flags endpoint treats an omitted/null value as false; serialize that same default explicitly.
      request_data[:geoip_disable] = disable_geoip.nil? ? false : disable_geoip

      flags_response = _request_feature_flag_evaluation(request_data)

      # Only normalize if we have flags in the response
      if flags_response[:flags]
        # v4 format
        flags_hash = flags_response[:flags].transform_values do |flag|
          FeatureFlag.new(flag)
        end
        flags_response[:flags] = flags_hash
        # Filter out flags that failed evaluation to avoid overwriting cached values
        successful_flags = flags_hash.reject { |_, flag| flag.failed == true }
        flags_response[:featureFlags] = successful_flags.transform_values(&:get_value).transform_keys(&:to_sym)
        flags_response[:featureFlagPayloads] = successful_flags.transform_values(&:payload).transform_keys(&:to_sym)
      elsif flags_response[:featureFlags]
        # v3 format
        flags_response[:featureFlags] = flags_response[:featureFlags] || {}
        flags_response[:featureFlagPayloads] = flags_response[:featureFlagPayloads] || {}
        flags_response[:flags] = flags_response[:featureFlags].to_h do |key, value|
          [key, FeatureFlag.from_value_and_payload(key, value, flags_response[:featureFlagPayloads][key])]
        end
      end

      flags_response
    end

    def get_remote_config_payload(flag_key)
      _request_remote_config_payload(flag_key.to_s)
    end

    def get_feature_flag(
      key,
      distinct_id,
      groups = {},
      person_properties = {},
      group_properties = {},
      only_evaluate_locally = false,
      snapshot: nil,
      known_absent: nil, device_id: nil
    )
      key = key.to_s

      # make sure they're loaded on first run
      load_feature_flags
      snapshot ||= _evaluation_snapshot

      response = nil
      payload = nil
      feature_flag = snapshot[:flags_by_key]&.[](key)

      unless feature_flag.nil?
        begin
          response = _compute_flag_locally(feature_flag, distinct_id, groups, person_properties, group_properties,
                                           snapshot: snapshot, known_absent: known_absent, device_id: device_id)
          payload = _compute_flag_payload_locally(key, response, snapshot: snapshot) unless response.nil?
          logger.debug "Successfully computed flag locally: #{key} -> #{response}"
        rescue RequiresServerEvaluation, InconclusiveMatchError => e
          logger.debug "Failed to compute flag #{key} locally: #{e}"
        rescue StandardError => e
          @on_error.call(-1, "Error computing flag locally: #{e}. #{e.backtrace.join("\n")}")
        end
      end

      flag_was_locally_evaluated = !response.nil?
      # Whether the flag is linked to an experiment, as reported by the server.
      # Locally-evaluated flags carry it in the stored definition; remotely
      # evaluated flags carry it in the response metadata. nil when the server
      # (an older deployment) does not report it.
      has_experiment = feature_flag[:has_experiment] if flag_was_locally_evaluated
      # Server-controlled gate for minimal `$feature_flag_called` events.
      # Locally-evaluated flags read it from the definitions payload; remotely
      # evaluated flags read it from the /flags response. nil when the signal
      # is unavailable, which fails safe to the full event.
      minimal_flag_called_events = snapshot[:minimal_flag_called_events] if flag_was_locally_evaluated

      request_id = nil
      evaluated_at = nil
      feature_flag_error = nil

      if !flag_was_locally_evaluated && !only_evaluate_locally
        begin
          errors = []
          flags_data = get_all_flags_and_payloads(distinct_id, groups, person_properties, group_properties,
                                                  only_evaluate_locally, true, known_absent: known_absent,
                                                                               device_id: device_id)
          if flags_data.key?(:featureFlags)
            flags = stringify_keys(flags_data[:featureFlags] || {})
            payloads = stringify_keys(flags_data[:featureFlagPayloads] || {})
            request_id = flags_data[:requestId]
            evaluated_at = flags_data[:evaluatedAt]
          else
            logger.debug "Missing feature flags key: #{flags_data.to_json}"
            flags = {}
            payloads = {}
          end

          status = flags_data[:status]
          errors << FeatureFlagError.api_error(status) if status && status >= 400
          errors << FeatureFlagError::ERRORS_WHILE_COMPUTING if flags_data[:errorsWhileComputingFlags]
          errors << FeatureFlagError::QUOTA_LIMITED if flags_data[:quotaLimited]&.include?('feature_flags')
          flag_detail = flags_data[:flagDetails]&.[](key.to_sym)
          failed = flag_detail&.failed == true && !flags.key?(key)
          if failed
            errors << FeatureFlagError::EVALUATION_FAILED
          elsif !flags.key?(key)
            errors << FeatureFlagError::FLAG_MISSING
          end

          response = flags[key]
          response = false if response.nil? && !failed
          payload = payloads[key]
          feature_flag_error = errors.join(',') unless errors.empty?

          has_experiment = flag_detail&.metadata&.has_experiment
          minimal_flag_called_events = flags_data[:minimalFlagCalledEvents]

          logger.debug "Successfully computed flag remotely: #{key} -> #{response}"
        rescue Timeout::Error => e
          @on_error.call(-1, "Timeout while fetching flags remotely: #{e}")
          feature_flag_error = FeatureFlagError::TIMEOUT
        rescue Errno::ECONNRESET, Errno::ECONNREFUSED, EOFError, SocketError => e
          @on_error.call(-1, "Connection error while fetching flags remotely: #{e}")
          feature_flag_error = FeatureFlagError::CONNECTION_ERROR
        rescue StandardError => e
          @on_error.call(-1, "Error computing flag remotely: #{e}. #{e.backtrace.join("\n")}")
          feature_flag_error = FeatureFlagError::UNKNOWN_ERROR
        end
      end

      [response, flag_was_locally_evaluated, request_id, evaluated_at, feature_flag_error, payload, has_experiment,
       minimal_flag_called_events]
    end

    def get_all_flags(
      distinct_id,
      groups = {},
      person_properties = {},
      group_properties = {},
      only_evaluate_locally = false,
      known_absent: nil, device_id: nil
    )
      # With polling disabled, a read is the only way to retry after a quota-limited load.
      load_feature_flags unless @task
      if @quota_limited.true?
        logger.debug 'Not fetching flags from server - quota limited'
        return {}
      end

      # returns a string hash of all flags
      response = get_all_flags_and_payloads(
        distinct_id,
        groups,
        person_properties,
        group_properties,
        only_evaluate_locally,
        known_absent: known_absent, device_id: device_id
      )

      response[:featureFlags]
    end

    def get_all_flags_and_payloads(
      distinct_id,
      groups = {},
      person_properties = {},
      group_properties = {},
      only_evaluate_locally = false,
      raise_on_error = false,
      known_absent: nil, device_id: nil
    )
      load_feature_flags
      snapshot = _evaluation_snapshot

      flags = {}
      payloads = {}
      fallback_to_server = snapshot[:flags].empty?
      request_id = nil # Only for /flags requests
      evaluated_at = nil # Only for /flags requests

      snapshot[:flags].each do |flag|
        match_value = _compute_flag_locally(flag, distinct_id, groups, person_properties, group_properties,
                                            snapshot: snapshot, known_absent: known_absent, device_id: device_id)
        flags[flag[:key]] = match_value
        match_payload = _compute_flag_payload_locally(flag[:key], match_value, snapshot: snapshot)
        payloads[flag[:key]] = match_payload if match_payload
      rescue RequiresServerEvaluation, InconclusiveMatchError
        fallback_to_server = true
      rescue StandardError => e
        @on_error.call(-1, "Error computing flag locally: #{e}. #{e.backtrace.join("\n")} ")
        fallback_to_server = true
      end

      errors_while_computing = false
      quota_limited = nil
      status_code = nil
      flag_details = nil
      minimal_flag_called_events = nil

      if fallback_to_server && !only_evaluate_locally
        begin
          flags_and_payloads = get_flags(distinct_id, groups, person_properties, group_properties,
                                         known_absent: known_absent, device_id: device_id)
          flag_details = flags_and_payloads[:flags]
          errors_while_computing = flags_and_payloads[:errorsWhileComputingFlags] || false
          quota_limited = flags_and_payloads[:quotaLimited]
          status_code = flags_and_payloads[:status]

          unless flags_and_payloads.key?(:featureFlags)
            raise StandardError, "Error flags response: #{flags_and_payloads}"
          end

          request_id = flags_and_payloads[:requestId]
          evaluated_at = flags_and_payloads[:evaluatedAt]
          minimal_flag_called_events = flags_and_payloads[:minimalFlagCalledEvents]

          # Check if feature_flags are quota limited
          if quota_limited&.include?('feature_flags')
            logger.warn '[FEATURE FLAGS] Quota limited for feature flags'
            flags = {}
            payloads = {}
          else
            server_flags = stringify_keys(flags_and_payloads[:featureFlags] || {})
            server_payloads = stringify_keys(flags_and_payloads[:featureFlagPayloads] || {})

            if errors_while_computing
              # Merge server results into locally-evaluated results so that flags which
              # failed server-side evaluation (already filtered out by get_flags) don't
              # overwrite valid locally-evaluated values.
              flags = stringify_keys(flags).merge(server_flags)
              payloads = stringify_keys(payloads).merge(server_payloads)
            else
              # A failed record must preserve a successful same-context local pair,
              # independently of the response-wide error bit.
              failed_keys = (flag_details || {}).select { |_, flag| flag.failed == true }.keys.map(&:to_s)
              flags = stringify_keys(flags).slice(*failed_keys).merge(server_flags)
              payloads = stringify_keys(payloads).slice(*failed_keys).merge(server_payloads)
            end
          end
        rescue StandardError => e
          @on_error.call(-1, "Error computing flag remotely: #{e}")
          raise if raise_on_error
        end
      end

      {
        featureFlags: flags,
        featureFlagPayloads: payloads,
        flagDetails: flag_details,
        requestId: request_id,
        evaluatedAt: evaluated_at,
        errorsWhileComputingFlags: errors_while_computing,
        quotaLimited: quota_limited,
        status: status_code,
        minimalFlagCalledEvents: minimal_flag_called_events
      }
    end

    def get_feature_flag_payload(
      key,
      distinct_id,
      match_value = nil,
      groups = {},
      person_properties = {},
      group_properties = {},
      only_evaluate_locally = false,
      known_absent: nil, device_id: nil
    )
      key = key.to_s
      load_feature_flags
      snapshot = _evaluation_snapshot

      if match_value.nil?
        match_value = get_feature_flag(
          key,
          distinct_id,
          groups,
          person_properties,
          group_properties,
          true,
          snapshot: snapshot,
          known_absent: known_absent, device_id: device_id
        )[0]
      end
      response = nil
      response = _compute_flag_payload_locally(key, match_value, snapshot: snapshot) unless match_value.nil?
      if response.nil? && !only_evaluate_locally
        flags_payloads = get_feature_payloads(distinct_id, groups, person_properties, group_properties,
                                              known_absent: known_absent, device_id: device_id)
        response = flags_payloads[key.downcase] || nil
      end
      # This getter hands back the payload in its stored, serialized form, so
      # validate it rather than decoding it: a payload that isn't valid JSON
      # reads as no payload here too.
      FeatureFlagResult.validate_serialized_payload(response)
    end

    # @param timeout [Numeric, nil] Maximum seconds to wait for the cache provider shutdown, which is
    #   also bounded by {CACHE_PROVIDER_CALL_TIMEOUT_SECONDS} and may finish after this method returns.
    def shutdown_poller(timeout: nil)
      start_poller_shutdown&.join(timeout)
    end

    # Stops polling at once and starts the cache provider shutdown without waiting for it.
    #
    # @return [Thread, nil] the thread running the cache provider shutdown, bounded by
    #   {CACHE_PROVIDER_CALL_TIMEOUT_SECONDS}, or nil without a provider.
    def start_poller_shutdown
      @shut_down.make_true
      @task&.shutdown
      return unless @flag_definition_cache_provider

      Thread.new { _shutdown_cache_provider }
    rescue ThreadError => e
      _log_cache_provider_shutdown_error(e)
      nil
    end

    # Class methods

    # A usable group key is a non-empty string or a finite number, as it is sent to the server as JSON. A
    # Symbol is sent as its string. Any other key counts as no key, matching the server: conditions
    # aggregated on that group type are skipped.
    def self.usable_group_key?(group_key)
      case group_key
      when String, Symbol
        !group_key.empty?
      when Numeric
        group_key.finite?
      else
        false
      end
    end

    # A device id is usable only as a non-empty string; anything else counts as missing.
    def self.usable_device_id(device_id)
      device_id.is_a?(String) && !device_id.empty? ? device_id : nil
    end

    # Only the exact value "device_id" buckets person conditions on the device id.
    def self.device_bucketed?(flag, flag_filters = flag[:filters] || {})
      identifier = flag[:bucketing_identifier]
      # A malformed flag fails when it is evaluated, not while the definitions load.
      identifier ||= flag_filters[:bucketing_identifier] if flag_filters.is_a?(Hash)
      identifier == 'device_id'
    end

    def self.pick_unresolved_reason(current, reason)
      return reason if current.nil?

      UNRESOLVED_REASON_PRECEDENCE.index(reason) < UNRESOLVED_REASON_PRECEDENCE.index(current) ? reason : current
    end

    def self.compare(lhs, rhs, operator)
      case operator
      when 'gt'
        lhs > rhs
      when 'gte'
        lhs >= rhs
      when 'lt'
        lhs < rhs
      when 'lte'
        lhs <= rhs
      else
        raise "Invalid operator: #{operator}"
      end
    end

    def self.parse_finite_number(value)
      case value
      when String
        return unless /\A[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?\z/.match?(value)
      when Integer, Float
        # JSON numbers remain supported alongside numeric strings.
      else
        return unless defined?(::BigDecimal) && value.is_a?(::BigDecimal)
      end

      number = value.to_f
      number if number.finite?
    end
    private_class_method :parse_finite_number

    def self.relative_date_parse_for_feature_flag_matching(value)
      match = /^-?([0-9]+)([a-z])$/.match(value)
      parsed_dt = DateTime.now.new_offset(0)
      return unless match

      number = match[1].to_i

      if number >= 10_000
        # Guard against overflow, disallow numbers greater than 10_000
        return nil
      end

      interval = match[2]
      case interval
      when 'h'
        parsed_dt -= (number / 24.0)
      when 'd'
        parsed_dt = parsed_dt.prev_day(number)
      when 'w'
        parsed_dt = parsed_dt.prev_day(number * 7)
      when 'm'
        parsed_dt = subtract_months(parsed_dt, number)
      when 'y'
        parsed_dt = subtract_years(parsed_dt, number)
      else
        return nil
      end

      parsed_dt
    end

    # Steps back one month at a time and clamps the day after every step, as the
    # SDK spec requires: March 31 minus two months is January 28. A single
    # prev_month(2) clamps once and lands on January 31.
    def self.subtract_months(date_time, months)
      steps = 0
      # Every month has at least 28 days, so once the day is 28 or less no step
      # can clamp it again and the rest can be done in one jump.
      while steps < months && date_time.day > 28
        date_time = date_time.prev_month
        steps += 1
      end
      date_time.prev_month(months - steps)
    end
    private_class_method :subtract_months

    # Years work the same way. Only February 29 can clamp, and only on the first
    # step, so one step followed by a single jump matches stepping every year.
    def self.subtract_years(date_time, years)
      return date_time if years.zero?

      date_time.prev_year.prev_year(years - 1)
    end
    private_class_method :subtract_years

    # Convert a semver operand to a valid UTF-8 string, or nil when it cannot parse as semver.
    def self.semver_operand_string(value)
      text = case value
             when nil, true, false, Array, Hash
               return nil
             when String
               value
             when Symbol
               value.name
             when Integer
               return value.to_s
             when Float
               return value.finite? ? value.to_s : nil
             else
               value.to_s
             end
      return nil unless text.is_a?(String) && text.valid_encoding?

      text.encoding == Encoding::UTF_8 ? text : text.encode(Encoding::UTF_8)
    rescue EncodingError
      nil
    end
    private_class_method :semver_operand_string

    def self.semver_u64?(digits)
      stripped = digits.sub(/\A0+/, '')
      stripped.length <= 20 && stripped.to_i <= SEMVER_MAX_U64
    end
    private_class_method :semver_u64?

    # Drops one leading lowercase 'v' before trimming Unicode White_Space, matching the flags service.
    def self.trim_semver(text)
      stripped = text.start_with?('v') ? text.byteslice(1, text.bytesize - 1) : text
      first = stripped.index(SEMVER_NON_WHITESPACE)
      first ? stripped[first..stripped.rindex(SEMVER_NON_WHITESPACE)] : ''
    end
    private_class_method :trim_semver

    def self.strip_semver_leading_zeros(part)
      return part unless part.match?(/\A[0-9]+\z/)

      stripped = part.sub(/\A0+/, '')
      stripped.empty? ? '0' : stripped
    end
    private_class_method :strip_semver_leading_zeros

    def self.canonical_semver(version)
      suffix_index = version.index(/[-+]/)
      core = suffix_index ? version[0, suffix_index] : version
      suffix = suffix_index ? version[suffix_index..] : ''
      parts = core.empty? ? [''] : core.split('.', -1).map { |part| strip_semver_leading_zeros(part) }
      parts << '0' while parts.length < 3
      "#{parts.join('.')}#{suffix}"
    end
    private_class_method :canonical_semver

    # Parse a version the way the flags service does, or nil when it is not a valid semver.
    def self.parse_semver_version(value)
      text = semver_operand_string(value)
      return nil if text.nil?

      match = SEMVER_VERSION_PATTERN.match(canonical_semver(trim_semver(text)))
      return nil unless match

      major_s, minor_s, patch_s, pre, build = match.captures
      return nil unless semver_u64?(major_s) && semver_u64?(minor_s) && semver_u64?(patch_s)

      SemverVersion.new(major_s.to_i, minor_s.to_i, patch_s.to_i, pre || '', build || '')
    end
    private_class_method :parse_semver_version

    # Order pre-releases per SemVer 2.0.0: a release sorts above each of its pre-releases,
    # numeric identifiers compare numerically and sort below alphanumeric identifiers.
    def self.semver_pre_release_key(pre)
      return [1] if pre.empty?

      [
        0,
        pre.split('.', -1).map do |part|
          part.match?(/\A[0-9]+\z/) ? [0, part.length, part] : [1, part]
        end
      ]
    end
    private_class_method :semver_pre_release_key

    # Order build metadata per the Rust semver crate (used by the flags service):
    # empty metadata sorts below non-empty; dot-separated identifiers compare numeric parts
    # numerically (breaking ties by original length) and sort them below non-numeric parts.
    def self.semver_build_key(build)
      return [] if build.empty?

      build.split('.', -1).map do |part|
        if part.match?(/\A[0-9]+\z/)
          digits = part.sub(/\A0+/, '')
          [0, digits.length, digits, part.length]
        else
          [1, part]
        end
      end
    end
    private_class_method :semver_build_key

    def self.semver_version_key(version)
      [
        version.major,
        version.minor,
        version.patch,
        semver_pre_release_key(version.pre),
        semver_build_key(version.build)
      ]
    end
    private_class_method :semver_version_key

    def self.parse_semver_requirement(text, kind)
      return SemverRequirement.new('wildcard', nil, nil, nil, '') if kind.nil? && %w[* x X].include?(text)

      match = SEMVER_REQUIREMENT_PATTERN.match(text)
      return nil unless match

      major_s = match[:major]
      minor_s = match[:minor]
      patch_s = match[:patch]
      return nil unless [major_s, minor_s, patch_s].compact.all? { |number| semver_u64?(number) }

      if kind.nil?
        # Without a wildcard token the flags service reads a bare version as a caret range.
        kind = match[:any_minor] || match[:any_patch] ? 'wildcard' : 'caret'
      end

      SemverRequirement.new(
        kind,
        major_s.to_i,
        minor_s&.to_i,
        patch_s&.to_i,
        match[:pre] || ''
      )
    end
    private_class_method :parse_semver_requirement

    def self.semver_in_range?(version, requirement)
      return true if requirement.major.nil?
      return false unless version.major == requirement.major

      if requirement.kind == 'wildcard'
        return (requirement.minor.nil? || version.minor == requirement.minor) &&
               (requirement.patch.nil? || version.patch == requirement.patch) &&
               version.pre == requirement.pre
      end

      reached = (semver_pre_release_key(version.pre) <=> semver_pre_release_key(requirement.pre)) >= 0
      if requirement.kind == 'tilde'
        return false if !requirement.minor.nil? && version.minor != requirement.minor
        return version.patch > requirement.patch if !requirement.patch.nil? && version.patch != requirement.patch

        return reached
      end

      # A caret range keeps the leftmost non-zero component.
      return true if requirement.minor.nil?

      if requirement.patch.nil?
        return requirement.major.positive? ? version.minor >= requirement.minor : version.minor == requirement.minor
      end

      if requirement.major.positive?
        return version.minor > requirement.minor if version.minor != requirement.minor
        return version.patch > requirement.patch if version.patch != requirement.patch
      elsif requirement.minor.positive?
        return false if version.minor != requirement.minor
        return version.patch > requirement.patch if version.patch != requirement.patch
      elsif version.minor != requirement.minor || version.patch != requirement.patch
        return false
      end

      reached
    end
    private_class_method :semver_in_range?

    def self.semver_satisfies?(version, requirement)
      return false unless semver_in_range?(version, requirement)

      # A pre-release matches only a range that names a pre-release of the same version.
      version.pre.empty? ||
        (!requirement.pre.empty? &&
          version.major == requirement.major &&
          version.minor == requirement.minor &&
          version.patch == requirement.patch)
    end
    private_class_method :semver_satisfies?

    # Parse a semver condition/filter value into a version sort key (for comparison operators)
    # or a SemverRequirement (for range operators), raising UNSUPPORTED_DEFINITION on invalid filters.
    def self.parse_semver_filter(operator, value)
      if SEMVER_COMPARISON_OPERATORS.include?(operator)
        parsed = parse_semver_version(value)
        if parsed.nil?
          raise InconclusiveMatchError.new('Invalid semver format',
                                           reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
        end
        return semver_version_key(parsed)
      end

      requirement =
        if operator == 'semver_wildcard'
          text = semver_operand_string(value)
          if text
            trimmed = trim_semver(text)
            normalized = if trimmed.empty?
                           ''
                         else
                           trimmed.split('.', -1).map { |part| strip_semver_leading_zeros(part) }.join('.')
                         end
            parse_semver_requirement(normalized.tr('*', 'x'), nil)
          end
        else
          parsed = parse_semver_version(value)
          if parsed
            SemverRequirement.new(
              operator.delete_prefix('semver_'),
              parsed.major,
              parsed.minor,
              parsed.patch,
              parsed.pre
            )
          end
        end

      if requirement.nil?
        message = operator == 'semver_wildcard' ? 'Invalid semver wildcard format' : 'Invalid semver format'
        raise InconclusiveMatchError.new(message, reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
      end

      requirement
    end
    private_class_method :parse_semver_filter

    # Service legacy classifies the entire filter, not individual array members.
    def self.boolean_like?(value)
      case value
      when true, false then true
      when String then %w[true false].include?(value.downcase)
      when Array then value.all? { |member| boolean_like?(member) }
      else false
      end
    end

    def self.legacy_truthy?(value)
      case value
      when true then true
      when String then value.downcase == 'true'
      when Array then value.all? { |member| legacy_truthy?(member) }
      else false
      end
    end

    def self.sorted_composite(value)
      case value
      when Hash
        value.transform_keys(&:to_s).sort.to_h.transform_values { |member| sorted_composite(member) }
      when Array
        value.map { |member| sorted_composite(member) }
      else
        value
      end
    end

    def self.property_string(value)
      # Keep numeric normalization unchanged; null and composites need JSON rather
      # than Ruby's nil.to_s / Array#to_s representations.
      case value
      when nil, Array, Hash then JSON.generate(sorted_composite(value))
      else value.to_s
      end.downcase
    end

    def self.string_operand(value)
      value.nil? ? 'null' : value.to_s
    end
    private_class_method :string_operand

    def self.exact_property_match?(filter, value, property_matching_version)
      return legacy_truthy?(filter) == legacy_truthy?(value) if property_matching_version != 2 && boolean_like?(filter)
      return legacy_truthy?(value) if filter.is_a?(Array) && filter.empty?

      if filter.is_a?(Array)
        filter.any? { |member| property_string(member) == property_string(value) }
      else
        property_string(filter) == property_string(value)
      end
    end

    private_class_method :boolean_like?, :legacy_truthy?, :sorted_composite, :property_string, :exact_property_match?

    # @param known_absent_scope [PostHog::KnownAbsentPropertyKeys::Scope, nil] Keys of property_values known
    #   to be absent. A filter the scope covers resolves definitively by operator, even when property_values
    #   has a value for it.
    def self.match_property(property, property_values, cohort_properties = {}, property_matching_version: 1,
                            known_absent_scope: nil)
      # only looks for matches where key exists in property_values

      # Handle cohort properties
      if extract_value(property, :type) == 'cohort'
        return match_cohort(property, property_values, cohort_properties,
                            property_matching_version: property_matching_version,
                            known_absent_scope: known_absent_scope)
      end

      # An unsupported filter type stays inconclusive even when its key is listed known absent.
      assert_property_filter_type_supported(property)

      if known_absent_scope&.covers?(property)
        # Like the flags service, a listed key resolves without parsing the condition value. An operator
        # this SDK does not implement stays inconclusive, so it still falls back to the server.
        operator = property[:operator] || property['operator'] || 'exact'
        assert_operator_supported(operator)
        assert_condition_value_present(property, operator)
        return KnownAbsentPropertyKeys::MATCHING_OPERATORS.include?(operator)
      end

      begin
        match_property_value(property, property_values, property_matching_version)
      rescue InconclusiveMatchError => e
        # An unusable filter outranks missing context, so check the filter before blaming the context.
        assert_filter_supported(property) if e.reason == UnresolvedFlagReason::MISSING_CONTEXT
        raise
      end
    end

    # An omitted or JSON null condition value leaves a value-requiring operator inconclusive, even for a
    # known-absent key, because is_not would otherwise match.
    def self.assert_condition_value_present(property, operator)
      return if %w[is_set is_not_set].include?(operator)
      return unless (property.key?(:value) ? property[:value] : property['value']).nil?

      raise InconclusiveMatchError.new("Missing condition value for operator #{operator}",
                                       reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
    end
    private_class_method :assert_condition_value_present

    def self.match_property_value(property, property_values, property_matching_version)
      key = property[:key] || property['key']
      key = key.to_s if key.is_a?(Numeric)
      key = key.to_sym
      value = property.key?(:value) ? property[:value] : property['value']
      operator = property[:operator] || property['operator'] || 'exact'
      override_value = property_values.fetch(key) do
        property_values.fetch(key.to_s) do
          raise InconclusiveMatchError.new("Property #{key} not found in property_values",
                                           reason: UnresolvedFlagReason::MISSING_CONTEXT)
        end
      end
      return false if operator == 'is_not_set'

      case operator
      when 'exact', 'is_not'
        matches = exact_property_match?(value, override_value, property_matching_version)
        operator == 'exact' ? matches : !matches
      when 'is_set'
        true
      when 'icontains'
        string_operand(override_value).downcase(:ascii).include?(value.to_s.downcase(:ascii))
      when 'not_icontains'
        !string_operand(override_value).downcase(:ascii).include?(value.to_s.downcase(:ascii))
      when 'starts_with'
        string_operand(override_value).downcase(:ascii).start_with?(value.to_s.downcase(:ascii))
      when 'not_starts_with'
        !string_operand(override_value).downcase(:ascii).start_with?(value.to_s.downcase(:ascii))
      when 'ends_with'
        string_operand(override_value).downcase(:ascii).end_with?(value.to_s.downcase(:ascii))
      when 'not_ends_with'
        !string_operand(override_value).downcase(:ascii).end_with?(value.to_s.downcase(:ascii))
      when *REGEX_OPERATORS
        matched = match_regex(value.to_s, string_operand(override_value))
        return false if matched.nil?

        operator == 'regex' ? matched : !matched
      when *NUMERIC_OPERATORS
        parsed_value = parse_numeric_filter(value)
        parsed_override = parse_finite_number(override_value)
        return false if parsed_override.nil?

        compare(parsed_override, parsed_value, operator)
      when *DATE_OPERATORS
        # Parses the filter before the context, so a bad filter reports unsupported_definition even
        # when the context value is bad too.
        parsed_date = parse_date_filter(value)
        override_date = PostHog::Utils.convert_to_datetime(override_value.to_s,
                                                           reason: UnresolvedFlagReason::MISSING_CONTEXT)

        if operator == 'is_date_before'
          override_date < parsed_date
        elsif operator == 'is_date_after'
          override_date > parsed_date
        end
      when *SEMVER_COMPARISON_OPERATORS
        flag_key = parse_semver_filter(operator, value)
        override_parsed = parse_semver_version(override_value)
        return false if override_parsed.nil?

        override_key = semver_version_key(override_parsed)
        case operator
        when 'semver_eq'
          override_key == flag_key
        when 'semver_neq'
          override_key != flag_key
        when 'semver_gt'
          (override_key <=> flag_key) == 1
        when 'semver_gte'
          (override_key <=> flag_key) >= 0
        when 'semver_lt'
          (override_key <=> flag_key) == -1
        when 'semver_lte'
          (override_key <=> flag_key) <= 0
        end
      when *SEMVER_RANGE_OPERATORS
        requirement = parse_semver_filter(operator, value)
        override_parsed = parse_semver_version(override_value)
        return false if override_parsed.nil?

        semver_satisfies?(override_parsed, requirement)
      else
        raise InconclusiveMatchError.new("Unknown operator: #{operator}",
                                         reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
      end
    end
    private_class_method :match_property_value

    def self.assert_operator_supported(operator)
      return if LOCAL_OPERATORS.include?(operator)

      raise InconclusiveMatchError.new("Unknown operator: #{operator}",
                                       reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
    end

    # Filter types matched against the person or group properties the call passes. A missing, null, or empty
    # type is a person filter. Cohort and flag filters have their own matching. Any other type, such as
    # person_metadata (a value the flags service reads from the persons table, not from person properties),
    # can't be evaluated locally: matching it against a caller property with the same key could disagree
    # with the flags service.
    PROPERTY_FILTER_TYPES = [nil, '', 'person', 'group'].freeze
    private_constant :PROPERTY_FILTER_TYPES

    def self.assert_property_filter_type_supported(property)
      type = extract_value(property, :type)
      # A cohort group checks a flag filter as an ordinary property, so it keeps that matching here.
      return if PROPERTY_FILTER_TYPES.include?(type) || type == 'flag'

      raise InconclusiveMatchError.new(
        "Can't evaluate a '#{type}' filter on '#{extract_value(property, :key)}' locally",
        reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION
      )
    end

    # Raises an unsupported_definition error when local evaluation cannot use the filter, whatever
    # the call passes: an unknown operator, or a filter value that the operator cannot parse.
    def self.assert_filter_supported(property)
      value = property.key?(:value) ? property[:value] : property['value']
      operator = property[:operator] || property['operator'] || 'exact'
      assert_operator_supported(operator)
      case operator
      when *REGEX_OPERATORS
        # An empty input is the most portable one, so this raises only for a pattern that needs the
        # server whatever the value. Compile without matching, so a server-supplied pattern never runs
        # while definitions load.
        pattern = value.to_s
        compile_regex(pattern, '') unless pattern.empty?
      when *NUMERIC_OPERATORS
        parse_numeric_filter(value)
      when *DATE_OPERATORS
        parse_date_filter(value)
      when *SEMVER_COMPARISON_OPERATORS, *SEMVER_RANGE_OPERATORS
        parse_semver_filter(operator, value)
      end
    end

    def self.parse_numeric_filter(value)
      parsed_value = parse_finite_number(value)
      if parsed_value.nil?
        raise InconclusiveMatchError.new('Invalid numeric condition',
                                         reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
      end

      parsed_value
    end
    private_class_method :parse_numeric_filter

    def self.parse_date_filter(value)
      parsed_date = relative_date_parse_for_feature_flag_matching(value.to_s) ||
                    PostHog::Utils.convert_to_datetime(value.to_s,
                                                       reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
      return parsed_date if parsed_date

      raise InconclusiveMatchError.new('Invalid date format', reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
    end
    private_class_method :parse_date_filter

    def self.match_regex(pattern, value)
      return true if pattern.empty?

      regex = compile_regex(pattern, value)
      return nil if regex.nil?

      !regex.match(value).nil?
    rescue InconclusiveMatchError
      raise
    rescue StandardError
      raise InconclusiveMatchError.new('Regex execution requires server evaluation',
                                       reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
    end
    private_class_method :match_regex

    # Returns nil for a pattern that Ruby cannot compile.
    def self.compile_regex(pattern, value)
      unless portable_regex?(pattern, value)
        raise InconclusiveMatchError.new('Regex compatibility requires server evaluation',
                                         reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
      end

      Regexp.new(pattern)
    rescue RegexpError => e
      # Ruby's repeat-count limit is smaller than the service's syntax limit.
      if e.message.include?('too big')
        raise InconclusiveMatchError.new('Regex compilation requires server evaluation',
                                         reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
      end

      nil
    rescue InconclusiveMatchError
      raise
    rescue StandardError
      # For example, a pattern with an invalid byte sequence.
      raise InconclusiveMatchError.new('Regex compatibility requires server evaluation',
                                       reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
    end
    private_class_method :compile_regex

    # Native compilation alone cannot establish compatibility with the flags service's Rust engine.
    # Keep ordinary scalar matching local, but defer engine-specific syntax and backtracking assertions.
    def self.portable_regex?(pattern, value)
      # Ruby string offsets repeatedly traverse multibyte prefixes; tokenize once for constant-time lookahead.
      characters = pattern.chars
      ascii_input = value.ascii_only?
      newline_input = value.include?("\n")
      class_start = nil
      previous_token = nil
      index = 0
      while index < characters.length
        character = characters[index]
        if character == '\\'
          index += 1
          escaped = characters[index]
          break if escaped.nil?

          if escaped == 'x'
            hex = characters[index + 1, 2]&.join
            return false unless hex&.match?(/\A[0-9a-fA-F]{2}\z/) && hex.to_i(16) < 128

            index += 2
          elsif 'dDsSwW'.include?(escaped)
            # Ruby shorthand classes are ASCII-oriented, unlike the service's Unicode classes.
            return false unless ascii_input
          elsif class_start.nil?
            return false if 'bB'.include?(escaped) # Even short ASCII inputs can exceed the service's boundary budget.
            return false unless 'Azfnrtv'.include?(escaped) || escaped.match?(/[\x20-\x2f:;=?@\x5b-\x60\x7b-\x7e]/)
          else
            return false unless 'bfnrtv\\.^$|?*+(){}[]-'.include?(escaped)
          end
          previous_token = class_start.nil? && %w[A z].include?(escaped) ? :assertion : :literal
        elsif character == '['
          return false unless class_start.nil?

          class_start = index
        elsif character == ']' && class_start
          content_start = class_start + (characters[class_start + 1] == '^' ? 2 : 1)
          return false if index == content_start

          class_start = nil
          previous_token = :literal
        elsif class_start
          return false if %w[&& -- ~~].include?(characters[index, 2].join)
        else
          token = character
          if character == '(' && characters[index + 1] == '?'
            return false unless characters[index + 2] == ':'

            index += 2
          elsif character == '{'
            repetition_end = regex_repetition_end(characters, index)
            return false unless repetition_end && ![nil, '|', '('].include?(previous_token)
            return false if %i[assertion empty_group repetition lazy_repetition
                               bounded_repetition].include?(previous_token)

            index = repetition_end
            token = :bounded_repetition
          elsif '*+?'.include?(character)
            # A leading quantifier is invalid in both engines, regardless of the remaining syntax.
            return true if [nil, '|', '('].include?(previous_token)
            return false if %i[assertion empty_group].include?(previous_token)

            repeated = %i[repetition lazy_repetition bounded_repetition].include?(previous_token)
            return false if repeated && !(character == '?' && previous_token == :repetition)

            token = :repetition
            token = :lazy_repetition if repeated
          elsif '^$'.include?(character)
            # Ruby ^/$ are line anchors even without a multiline option; Rust's defaults are absolute.
            return false if newline_input

            token = :assertion
          elsif character == ')' && ['(', :empty_group].include?(previous_token)
            token = :empty_group
          end
          previous_token = token
        end
        index += 1
      end
      true
    end
    private_class_method :portable_regex?

    def self.regex_repetition_end(characters, index)
      index += 1
      return nil unless characters[index]&.match?(/\A[0-9]\z/)

      count = 0
      comma = false
      while index < characters.length
        character = characters[index]
        digit = character.ord - 48
        if digit.between?(0, 9)
          count = (count * 10) + digit
          return nil if count > 0xffffffff
        elsif character == ',' && !comma
          comma = true
          count = 0
        elsif character == '}'
          return index
        else
          return nil
        end
        index += 1
      end
      nil
    end
    private_class_method :regex_repetition_end

    def self.match_cohort(property, property_values, cohort_properties, property_matching_version: 1,
                          known_absent_scope: nil)
      # Cohort properties are in the form of property groups like this:
      # {
      #   "cohort_id" => {
      #     "type" => "AND|OR",
      #     "values" => [{
      #        "key" => "property_name", "value" => "property_value"
      #     }]
      #   }
      # }
      cohort_id = extract_value(property, :value).to_s
      property_group = find_cohort_property(cohort_properties, cohort_id)

      unless property_group
        raise RequiresServerEvaluation.new(
          "cohort #{cohort_id} not found in local cohorts - likely a static cohort that requires server evaluation",
          reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION
        )
      end

      assert_cohort_flag_leaves_parse(property_group, cohort_properties, Set.new)
      match_property_group(property_group, property_values, cohort_properties,
                           property_matching_version: property_matching_version,
                           known_absent_scope: known_absent_scope)
    end

    def self.match_property_group(property_group, property_values, cohort_properties, property_matching_version: 1,
                                  known_absent_scope: nil)
      return true if property_group.nil? || property_group.empty?

      group_type = extract_value(property_group, :type)
      properties = extract_value(property_group, :values)

      return true if properties.nil? || properties.empty?

      if nested_property_group?(properties)
        property_group_items_match?(properties, group_type) do |group|
          match_property_group(group, property_values, cohort_properties,
                               property_matching_version: property_matching_version,
                               known_absent_scope: known_absent_scope)
        end
      else
        property_group_items_match?(properties, group_type) do |prop|
          matches = if cohort_flag_dependency?(prop)
                      false
                    else
                      match_property(prop, property_values, cohort_properties,
                                     property_matching_version: property_matching_version,
                                     known_absent_scope: known_absent_scope)
                    end
          extract_value(prop, :negation) ? !matches : matches
        end
      end
    end

    # The flags service doesn't resolve a flag dependency inside a cohort. Its property matcher
    # rejects flag_evaluates_to, which makes the leaf a definitive non-match.
    def self.cohort_flag_dependency?(property)
      extract_value(property, :type) == 'flag' && extract_value(property, :operator) == 'flag_evaluates_to'
    end

    def self.unparsable_cohort_flag_leaf?(property)
      return false unless extract_value(property, :type) == 'flag'

      key = extract_value(property, :key)
      !(key.is_a?(String) || key.is_a?(Numeric))
    end

    # The flags service parses every leaf of a cohort and of the cohorts it references before it
    # evaluates any of them, so a flag leaf without a string or numeric key fails the cohort even when
    # another leaf would decide it. It skips groups of a type it can't evaluate.
    # RequiresServerEvaluation isn't an InconclusiveMatchError, so no group swallows it.
    def self.assert_cohort_flag_leaves_parse(property_group, cohort_properties, visited_cohort_ids)
      return unless %w[AND OR].include?(extract_value(property_group, :type))

      (extract_value(property_group, :values) || []).each do |item|
        next unless item.is_a?(Hash)

        if item.key?(:values) || item.key?('values')
          assert_cohort_flag_leaves_parse(item, cohort_properties, visited_cohort_ids)
        elsif extract_value(item, :type) == 'cohort'
          cohort_id = extract_value(item, :value).to_s
          referenced = find_cohort_property(cohort_properties, cohort_id)
          next if referenced.nil? || !visited_cohort_ids.add?(cohort_id)

          assert_cohort_flag_leaves_parse(referenced, cohort_properties, visited_cohort_ids)
        elsif unparsable_cohort_flag_leaf?(item)
          raise RequiresServerEvaluation.new(
            "Can't parse a cohort flag filter with key #{extract_value(item, :key).inspect}",
            reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION
          )
        end
      end
    end

    def self.extract_value(hash, key)
      return nil unless hash.is_a?(Hash)

      hash[key] || hash[key.to_s]
    end

    def self.find_cohort_property(cohort_properties, cohort_id)
      return nil unless cohort_properties.is_a?(Hash)

      cohort_properties[cohort_id] || cohort_properties[cohort_id.to_sym]
    end

    def self.nested_property_group?(properties)
      return false unless properties&.any?

      first_property = properties[0]
      return false unless first_property.is_a?(Hash)

      first_property.key?(:values) || first_property.key?('values')
    end

    # Combines the items of a cohort property group with AND or OR. The block evaluates one item.
    # RequiresServerEvaluation is not an InconclusiveMatchError, so it propagates at once.
    def self.property_group_items_match?(items, group_type)
      unless %w[AND OR].include?(group_type)
        raise InconclusiveMatchError.new("Unknown property group type: #{group_type}",
                                         reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
      end

      inconclusive_reason = nil
      items.each do |item|
        matches = yield(item)
        if group_type == 'AND'
          return false unless matches
        elsif matches
          return true
        end
      rescue InconclusiveMatchError => e
        PostHog::Logging.logger&.debug("Failed to compute property #{item} locally: #{e}")
        inconclusive_reason = pick_unresolved_reason(inconclusive_reason, e.reason)
      end

      unless inconclusive_reason.nil?
        raise InconclusiveMatchError.new("can't match cohort without a given cohort property value",
                                         reason: inconclusive_reason)
      end

      group_type == 'AND'
    end

    # Evaluates a flag dependency property. The dependency_chain is only checked for missing definitions, not
    # walked: only the flag named by property[:key] is evaluated, and its value is compared with property[:value].
    #
    # @param property [Hash] Flag property with type="flag" and dependency_chain
    # @param evaluation_cache [Hash] Cache for storing evaluation results
    # @param distinct_id [String] The distinct ID being evaluated
    # @param properties [Hash] Person properties for evaluation
    # @param cohort_properties [Hash] Cohort properties for evaluation
    # @param context [Hash, nil] The evaluation inputs of the top-level flag. Each dependency is evaluated from
    #   them like a standalone flag, with its own aggregation, bucketing identifier and properties, as the flags
    #   service does.
    # @return [Boolean] True if the referenced flag's value matches property[:value], false otherwise
    def evaluate_flag_dependency(property, evaluation_cache, distinct_id, properties, _cohort_properties = {},
                                 snapshot: _evaluation_snapshot, context: nil, dependency_evaluation: nil)
      context ||= { distinct_id: distinct_id, groups: {}, person_properties: properties, group_properties: {},
                    known_absent: nil, device_id: nil }
      dependency_evaluation ||= DependencyEvaluation.new
      if snapshot[:flags_by_key].nil? || evaluation_cache.nil?
        # Cannot evaluate flag dependencies without required context
        raise InconclusiveMatchError.new(
          "Cannot evaluate flag dependency on '#{property[:key] || 'unknown'}' " \
          'without feature flags loaded or evaluation_cache',
          reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION
        )
      end

      # A dependency with no definition outranks one that is only inconclusive, so this checks the whole
      # chain before evaluating any of it. Nothing is cached for it, so a later lookup reports the same.
      definition_error = FeatureFlagsPoller.flag_dependency_definition_error(property, snapshot[:flags_by_key])
      unless definition_error.nil?
        raise InconclusiveMatchError.new(definition_error, reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
      end

      # Like the flags service, only the referenced flag is evaluated, with full flag evaluation. Its own
      # conditions evaluate the flags they depend on, so a flag it skips, such as the release conditions of an
      # enrollment flag, never decides the comparison.
      dep_flag_key = property[:key]
      actual_value = if evaluation_cache.key?(dep_flag_key)
                       cached_flag_dependency_value(dep_flag_key, evaluation_cache)
                     else
                       evaluate_flag_dependency_value(dep_flag_key, evaluation_cache, snapshot, context,
                                                      dependency_evaluation)
                     end

      self.class.matches_dependency_value(property[:value], actual_value)
    end

    def cached_flag_dependency_value(dep_flag_key, evaluation_cache)
      value = evaluation_cache[dep_flag_key]
      if value.equal?(DEPENDENCY_REQUIRES_SERVER)
        raise RequiresServerEvaluation.new("Flag dependency '#{dep_flag_key}' requires server evaluation",
                                           reason: UnresolvedFlagReason::UNRESOLVED_DEPENDENCY)
      end
      if value.nil?
        raise InconclusiveMatchError.new("Flag dependency '#{dep_flag_key}' was previously inconclusive",
                                         reason: UnresolvedFlagReason::UNRESOLVED_DEPENDENCY)
      end

      value
    end

    def evaluate_flag_dependency_value(dep_flag_key, evaluation_cache, snapshot, context, dependency_evaluation)
      dep_flag = snapshot[:flags_by_key][dep_flag_key]
      # Same check as in _compute_flag_locally.
      return evaluation_cache[dep_flag_key] = false unless dep_flag[:active]

      if dep_flag[:ensure_experience_continuity]
        evaluation_cache[dep_flag_key] = nil
        raise InconclusiveMatchError.new(
          "Cannot evaluate flag dependency '#{dep_flag_key}' - flag has experience continuity enabled",
          reason: UnresolvedFlagReason::UNRESOLVED_DEPENDENCY
        )
      end

      evaluate_uncached_flag_dependency(dep_flag_key, dep_flag, evaluation_cache, snapshot, context,
                                        dependency_evaluation)
    end

    # Per-evaluation bookkeeping for flag dependencies, kept apart from the result cache. A cycle depends on the
    # path to a flag, so the flags on it are not cached. A result computed while the depth limit or budget cut
    # something off below it is kept as a depth-limited result instead of cached, with the depth and resolution
    # version it was computed at. Reusing a failure at the same or deeper depth is a conservative approximation that
    # keeps the work linear: a deeper cut-off could hide what failed, so it stays inconclusive and defers to the
    # server. A value is reused only at exactly the same depth, where re-evaluation would give the same result, so
    # values are kept per depth and a failure keeps the shallowest depth it was seen at. Both hold only until a key
    # that was cut off or has a depth-limited result is resolved, which bumps the resolution version.
    class DependencyEvaluation
      attr_reader :in_progress, :resolution_version
      attr_accessor :evaluations, :cycles, :depth_limits

      def initialize(flag_key = nil)
        @path = flag_key.nil? ? [] : [flag_key]
        @in_progress = Set.new(@path)
        @cycle_edges = Set.new
        # Allocated on first use: most evaluations never hit the depth limit or budget.
        @depth_limited_values = nil
        @depth_limited_failures = nil
        @depth_limited_keys = nil
        @resolution_version = 0
        @evaluations = 0
        @cycles = 0
        @depth_limits = 0
      end

      def store_depth_limited_value(flag_key, depth, value, resolution_version)
        (@depth_limited_values ||= {})[[flag_key, depth]] = { value: value, resolution_version: resolution_version }
        add_depth_limited_key(flag_key)
      end

      def store_depth_limited_failure(flag_key, depth, error, resolution_version)
        @depth_limited_failures ||= {}
        stored = @depth_limited_failures[flag_key]
        unless !stored.nil? && stored[:resolution_version] == resolution_version && stored[:depth] <= depth
          @depth_limited_failures[flag_key] = { error: error, depth: depth, resolution_version: resolution_version }
        end
        add_depth_limited_key(flag_key)
      end

      # The stored value from exactly this depth, or else the stored failure from this depth or shallower, while
      # the resolution version is unchanged.
      def depth_limited_result(flag_key, depth)
        value = @depth_limited_values&.[]([flag_key, depth])
        return value if !value.nil? && value[:resolution_version] == @resolution_version

        failure = @depth_limited_failures&.[](flag_key)
        failure if !failure.nil? && failure[:resolution_version] == @resolution_version && failure[:depth] <= depth
      end

      # Called when a flag's result is cached. Results that a cut-off of this flag limited may now differ.
      def resolved!(flag_key)
        @resolution_version += 1 if @depth_limited_keys&.delete?(flag_key)
      end

      # The flag whose conditions are being evaluated, or nil before the first one is entered.
      def current_flag
        @path.last
      end

      def enter(flag_key)
        @path.push(flag_key)
        @in_progress.add(flag_key)
      end

      def exit_flag
        @in_progress.delete(@path.pop)
      end

      # Every flag on a cycle has a circular definition, so the flag that closes it reports unsupported_definition.
      def cycle!(flag_key)
        @cycles += 1
        cycle_path = @path.drop(@path.index(flag_key))
        cycle_path.each_cons(2) { |edge| @cycle_edges.add(edge) }
        raise InconclusiveMatchError.new("Circular dependency detected for flag '#{flag_key}'",
                                         reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
      end

      def cycle_edge?(parent_key, flag_key)
        @cycle_edges.include?([parent_key, flag_key])
      end

      def depth_limit!(flag_key, message)
        @depth_limits += 1
        add_depth_limited_key(flag_key)
        raise InconclusiveMatchError.new(message, reason: UnresolvedFlagReason::UNRESOLVED_DEPENDENCY)
      end

      private

      def add_depth_limited_key(flag_key)
        (@depth_limited_keys ||= Set.new).add(flag_key)
      end
    end

    def evaluate_uncached_flag_dependency(dep_flag_key, dep_flag, evaluation_cache, snapshot, context,
                                          dependency_evaluation)
      dependency_evaluation.cycle!(dep_flag_key) if dependency_evaluation.in_progress.include?(dep_flag_key)
      if dependency_evaluation.evaluations >= MAX_FLAG_DEPENDENCY_EVALUATIONS
        dependency_evaluation.depth_limit!(dep_flag_key,
                                           "Evaluated more than #{MAX_FLAG_DEPENDENCY_EVALUATIONS} flag dependencies")
      end
      # The top-level flag is in progress too, so the depth is one less than the number of flags in progress.
      entry_depth = dependency_evaluation.in_progress.size
      # Deeper chains are inconclusive, so a long chain can't exhaust the stack.
      if entry_depth > MAX_FLAG_DEPENDENCY_DEPTH
        dependency_evaluation.depth_limit!(
          dep_flag_key, "Flag dependency chain for '#{dep_flag_key}' is deeper than #{MAX_FLAG_DEPENDENCY_DEPTH}"
        )
      end
      stored = dependency_evaluation.depth_limited_result(dep_flag_key, entry_depth)
      unless stored.nil?
        # The reused result is depth-limited, so the flags that depend on it are too.
        dependency_evaluation.depth_limits += 1
        raise stored[:error] if stored.key?(:error)

        return stored[:value]
      end

      dependency_evaluation.evaluations += 1
      cycles = dependency_evaluation.cycles
      depth_limits = dependency_evaluation.depth_limits
      resolution_version = dependency_evaluation.resolution_version
      parent_key = dependency_evaluation.current_flag
      # Whether a result can be cached: not when a cycle or the depth limit or budget was hit below it. A cycle's
      # result is dropped; a depth-limited one is stored with the depth and the resolution version from before
      # the flag was evaluated, so a key its own conditions resolved still invalidates it.
      cacheable = lambda do |outcome|
        next false unless dependency_evaluation.cycles == cycles

        if dependency_evaluation.depth_limits == depth_limits
          dependency_evaluation.resolved!(dep_flag_key)
          next true
        end

        if outcome.key?(:error)
          dependency_evaluation.store_depth_limited_failure(dep_flag_key, entry_depth, outcome[:error],
                                                            resolution_version)
        else
          dependency_evaluation.store_depth_limited_value(dep_flag_key, entry_depth, outcome[:value],
                                                          resolution_version)
        end
        false
      end
      dependency_evaluation.enter(dep_flag_key)
      begin
        dep_result = _compute_flag_locally(
          dep_flag, context[:distinct_id], context[:groups], context[:person_properties], context[:group_properties],
          snapshot: snapshot, known_absent: context[:known_absent], evaluation_cache: evaluation_cache,
          dependency_evaluation: dependency_evaluation, device_id: context[:device_id]
        )
      rescue RequiresServerEvaluation => e
        error = RequiresServerEvaluation.new("Cannot evaluate flag dependency '#{dep_flag_key}': #{e.message}",
                                             reason: UnresolvedFlagReason::UNRESOLVED_DEPENDENCY)
        evaluation_cache[dep_flag_key] = DEPENDENCY_REQUIRES_SERVER if cacheable.call(error: error)
        raise error
      rescue InconclusiveMatchError => e
        # A flag whose dependency leads back to it is on the cycle, so it has a circular definition itself.
        on_cycle = dependency_evaluation.cycles != cycles &&
                   dependency_evaluation.cycle_edge?(parent_key, dep_flag_key)
        reason = on_cycle ? UnresolvedFlagReason::UNSUPPORTED_DEFINITION : UnresolvedFlagReason::UNRESOLVED_DEPENDENCY
        error = InconclusiveMatchError.new("Cannot evaluate flag dependency '#{dep_flag_key}': #{e.message}",
                                           reason: reason)
        evaluation_cache[dep_flag_key] = nil if cacheable.call(error: error)
        raise error
      ensure
        dependency_evaluation.exit_flag
      end

      evaluation_cache[dep_flag_key] = dep_result if cacheable.call(value: dep_result)
      dep_result
    end

    def self.matches_dependency_value(expected_value, actual_value)
      # Check if the actual flag value matches the expected dependency value.
      #
      # - String variant case: check for exact match or boolean true
      # - Boolean case: must match expected boolean value
      #
      # @param expected_value [Object] The expected value from the property
      # @param actual_value [Object] The actual value returned by the flag evaluation
      # @return [Boolean] True if the values match according to flag dependency rules

      # String variant case - check for exact match or boolean true
      if actual_value.is_a?(String) && !actual_value.empty?
        if expected_value.is_a?(TrueClass) || expected_value.is_a?(FalseClass)
          # Any variant matches boolean true
          return expected_value
        elsif expected_value.is_a?(String)
          # variants are case-sensitive, hence our comparison is too
          return actual_value == expected_value
        else
          return false
        end

      # Boolean case - must match expected boolean value
      elsif actual_value.is_a?(TrueClass) || actual_value.is_a?(FalseClass)
        return actual_value == expected_value if expected_value.is_a?(TrueClass) || expected_value.is_a?(FalseClass)
      end

      # Default case
      false
    end

    def self.feature_enrollment?(flag)
      (flag[:filters] || {})[:feature_enrollment] == true
    end

    # An early-access feature flag resolves to the person's enrollment: only true or "true" means enrolled,
    # and any other present value, nil included, means opted out. Without the property only /flags knows
    # the stored enrollment.
    def self.feature_enrollment_key(flag)
      "$feature_enrollment/#{flag[:key]}"
    end

    def self.feature_enrolled?(flag, person_properties)
      enrollment_key = feature_enrollment_key(flag)
      enrollment = person_properties.fetch(enrollment_key.to_sym) do
        person_properties.fetch(enrollment_key) do
          raise InconclusiveMatchError.new(
            "Flag has feature enrollment and '#{enrollment_key}' was not passed",
            reason: UnresolvedFlagReason::MISSING_CONTEXT
          )
        end
      end
      [true, 'true'].include?(enrollment)
    end

    # The unresolved reason that comes from the flag's definition alone, so it is known when
    # definitions load. Matches the reason local evaluation reports for the same cause.
    # ignore_feature_enrollment is for a call whose known-absent enrollment key lets the release conditions decide.
    def self.definition_unresolved_reason(flag, flags_by_key, cohorts, group_type_mapping,
                                          ignore_feature_enrollment: false)
      return nil unless flag[:active]
      return UnresolvedFlagReason::EXPERIENCE_CONTINUITY if flag[:ensure_experience_continuity]

      flag_filters = flag[:filters] || {}
      # Enrollment decides the flag before its group aggregation and release conditions are read.
      return nil if !ignore_feature_enrollment && feature_enrollment?(flag)

      aggregation = flag_filters[:aggregation_group_type_index]
      if !aggregation.nil? && group_type_mapping[aggregation.to_s.to_sym].nil?
        return UnresolvedFlagReason::UNSUPPORTED_DEFINITION
      end

      unsupported = (flag_filters[:groups] || []).any? do |condition|
        person_condition = condition.fetch(:aggregation_group_type_index, aggregation).nil?
        (condition[:properties] || []).any? do |property|
          (person_condition && index_less_group_filter?(property)) ||
            unsupported_property?(property, flags_by_key, cohorts, Set.new)
        end
      end
      unsupported ? UnresolvedFlagReason::UNSUPPORTED_DEFINITION : nil
    end

    # Why a flag dependency filter can never evaluate locally, whatever the call passes, or nil.
    # Evaluation and the load-time warning both use it, so the warning matches the reason evaluation reports.
    def self.flag_dependency_definition_error(property, flags_by_key)
      operator = property[:operator]
      return "Operator #{operator} not supported for flag dependencies" if operator != 'flag_evaluates_to'

      key = property[:key] || 'unknown'
      dependency_chain = property[:dependency_chain]
      unless property.key?(:dependency_chain)
        return "Flag dependency property for '#{key}' is missing required 'dependency_chain' field"
      end
      unless dependency_chain.is_a?(Array)
        return "Flag dependency property for '#{key}' has an invalid 'dependency_chain' field"
      end
      return "Circular dependency detected for flag '#{key}'" if dependency_chain.empty?

      missing_dependency = if flags_by_key[property[:key]].nil?
                             key
                           else
                             dependency_chain.find { |dep_flag_key| flags_by_key[dep_flag_key].nil? }
                           end
      return nil if missing_dependency.nil?

      "Cannot evaluate flag dependency '#{missing_dependency}' - flag not found in local flags"
    end

    # In a person condition an index-less group filter has no group type to read.
    def self.index_less_group_filter?(property)
      property[:type] == 'group' && property[:group_type_index].nil?
    end

    def self.unsupported_property?(property, flags_by_key, cohorts, visited_cohort_ids)
      case property[:type]
      when 'flag'
        !flag_dependency_definition_error(property, flags_by_key).nil?
      when 'cohort'
        cohort_id = property[:value].to_s
        property_group = find_cohort_property(cohorts, cohort_id)
        return true if property_group.nil?
        return false unless visited_cohort_ids.add?(cohort_id)

        unsupported_property_group?(property_group, flags_by_key, cohorts, visited_cohort_ids)
      else
        unsupported_filter?(property)
      end
    end

    def self.unsupported_property_group?(property_group, flags_by_key, cohorts, visited_cohort_ids)
      properties = extract_value(property_group, :values)
      return false if properties.nil? || properties.empty?
      return true unless %w[AND OR].include?(extract_value(property_group, :type))

      if nested_property_group?(properties)
        return properties.any? do |group|
          unsupported_property_group?(group, flags_by_key, cohorts, visited_cohort_ids)
        end
      end

      properties.any? do |property|
        filter = PostHog::Utils.symbolize_keys(property)
        if filter[:type] == 'cohort'
          unsupported_property?(filter, flags_by_key, cohorts, visited_cohort_ids)
        elsif unparsable_cohort_flag_leaf?(filter)
          true
        elsif cohort_flag_dependency?(filter)
          false
        else
          # Like evaluation, a cohort group checks any other flag filter as an ordinary property.
          unsupported_filter?(filter)
        end
      end
    end

    def self.unsupported_filter?(property)
      assert_property_filter_type_supported(property)
      assert_filter_supported(property)
      false
    rescue InconclusiveMatchError
      true
    end

    private_class_method :extract_value, :cohort_flag_dependency?, :unparsable_cohort_flag_leaf?,
                         :index_less_group_filter?,
                         :assert_cohort_flag_leaves_parse,
                         :find_cohort_property, :nested_property_group?,
                         :property_group_items_match?, :assert_property_filter_type_supported,
                         :assert_filter_supported, :assert_operator_supported,
                         :unsupported_property?, :unsupported_property_group?, :unsupported_filter?

    # Publish/capture all matching state together so a poll cannot switch semantics
    # (or dependency/cohort definitions) halfway through one local evaluation.
    def _evaluation_snapshot
      @definition_snapshot.value
    end

    def _compute_flag_locally(flag, distinct_id, groups = {}, person_properties = {}, group_properties = {},
                              snapshot: _evaluation_snapshot, known_absent: nil, evaluation_cache: nil,
                              dependency_evaluation: nil, device_id: nil)
      # An inactive flag is false whatever its experience continuity setting.
      return false unless flag[:active]

      if flag[:ensure_experience_continuity]
        raise RequiresServerEvaluation.new('Flag has experience continuity enabled',
                                           reason: UnresolvedFlagReason::EXPERIENCE_CONTINUITY)
      end

      person_properties ||= {}
      # Enrollment is a person property, so group-aggregated flags read it from the person too. A known-absent
      # enrollment key means not enrolled, so the holdout and release conditions decide the flag.
      if self.class.feature_enrollment?(flag) &&
         !known_absent&.person_keys&.include?(self.class.feature_enrollment_key(flag))
        return self.class.feature_enrolled?(flag, person_properties)
      end

      evaluation_cache ||= {}
      flag_filters = flag[:filters] || {}
      # An explicit device id wins; otherwise use the `$device_id` person property, as /flags does.
      # Without a device-bucketed flag in the definitions (dependencies included), no flag reads it.
      device_id = if snapshot[:has_device_bucketed_flags] == false
                    nil
                  else
                    FeatureFlagsPoller.usable_device_id(device_id) ||
                      FeatureFlagsPoller.usable_device_id(
                        person_properties&.fetch(:$device_id, nil) || person_properties&.fetch('$device_id', nil)
                      )
                  end
      context = { distinct_id: distinct_id, groups: groups, person_properties: person_properties,
                  group_properties: group_properties, known_absent: known_absent, device_id: device_id }

      aggregation_group_type_index = flag_filters[:aggregation_group_type_index]
      if aggregation_group_type_index.nil?
        return match_feature_flag_properties(flag, distinct_id, person_properties_with_distinct_id(context),
                                             evaluation_cache,
                                             snapshot[:cohorts], groups: groups, group_properties: group_properties,
                                                                 snapshot: snapshot, known_absent: known_absent,
                                                                 known_absent_scope: known_absent&.person_scope,
                                                                 context: context,
                                                                 dependency_evaluation: dependency_evaluation,
                                                                 device_id: device_id)
      end

      group_name = snapshot[:group_type_mapping][aggregation_group_type_index.to_s.to_sym]

      if group_name.nil?
        logger.warn(
          "[FEATURE FLAGS] Unknown group type index #{aggregation_group_type_index} for feature flag #{flag[:key]}"
        )
        # failover to `/flags/`
        raise InconclusiveMatchError.new('Flag has unknown group type index',
                                         reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
      end

      group_name_symbol = group_name.to_sym

      # Without a usable group key, conditions aggregated on the group are skipped one by one below, so a
      # person condition can still match. The holdout runs first and buckets on the group key, so a holdout
      # that excludes anyone can't be resolved without one.
      if holdout_excludes_anyone?(flag_filters[:holdout]) &&
         !FeatureFlagsPoller.usable_group_key?(groups[group_name_symbol])
        reason = _definition_unresolved_reason(flag, snapshot) || UnresolvedFlagReason::MISSING_CONTEXT
        raise InconclusiveMatchError.new('Flag has a holdout bucketed on a group key that was not passed in',
                                         reason: reason)
      end

      focused_group_properties = group_properties[group_name_symbol]
      match_feature_flag_properties(flag, groups[group_name_symbol], focused_group_properties, evaluation_cache,
                                    snapshot[:cohorts], groups: groups, group_properties: group_properties,
                                                        snapshot: snapshot, known_absent: known_absent,
                                                        known_absent_scope: known_absent&.group_scope(
                                                          group_name, aggregation_group_type_index
                                                        ), context: context,
                                                        dependency_evaluation: dependency_evaluation,
                                                        device_id: device_id)
    end

    def _compute_flag_payload_locally(key, match_value, snapshot: _evaluation_snapshot)
      return nil if snapshot[:flags_by_key].nil?

      key = key.to_s
      response = nil
      if [true, false].include? match_value
        response = snapshot[:flags_by_key].dig(key, :filters, :payloads, match_value.to_s.to_sym)
      elsif match_value.is_a? String
        response = snapshot[:flags_by_key].dig(key, :filters, :payloads, match_value.to_sym)
      end
      response
    end

    # known_absent_scope holds the listed keys for `properties`; known_absent holds every listing, so a
    # condition aggregated by another group type can use that group type's keys. `device_id` is the resolved
    # device id, or nil when none is usable.
    def match_feature_flag_properties(flag, distinct_id, properties, evaluation_cache, cohort_properties = {},
                                      groups: {}, group_properties: {}, snapshot: _evaluation_snapshot,
                                      known_absent: nil, known_absent_scope: nil, context: nil,
                                      dependency_evaluation: nil, device_id: nil)
      dependency_evaluation ||= DependencyEvaluation.new(flag[:key])
      flag_filters = flag[:filters] || {}
      flag_aggregation = flag_filters[:aggregation_group_type_index]
      device_bucketed = FeatureFlagsPoller.device_bucketed?(flag, flag_filters)

      # Holdouts precede release conditions: a held-out identifier is excluded from
      # the flag's targeting entirely rather than bucketed into one of its variants.
      # The per-condition aggregation handled below never changes holdout membership,
      # so this uses the flag-level bucketing identity the caller resolved.
      if (holdout = flag_filters[:holdout])
        person_device_bucketed = flag_aggregation.nil? && device_bucketed
        begin
          holdout_variant = holdout_variant_for(holdout, person_device_bucketed ? device_id : distinct_id,
                                                missing_device_id: person_device_bucketed && device_id.nil?)
        rescue InconclusiveMatchError => e
          # No condition can be checked without the holdout, so a cause in the definition outranks it.
          definition_reason = _definition_unresolved_reason(flag, snapshot)
          raise e if definition_reason.nil?

          raise InconclusiveMatchError.new(
            e.message, reason: FeatureFlagsPoller.pick_unresolved_reason(e.reason, definition_reason)
          )
        end
        return holdout_variant unless holdout_variant.nil?
      end

      flag_conditions = flag_filters[:groups] || []
      early_exit = flag_filters[:early_exit] == true
      inconclusive_reason = nil
      result = nil

      # NOTE: This NEEDS to be `each` because `each_key` breaks
      flag_conditions.each do |condition|
        # Per-condition aggregation overrides only when the condition explicitly
        # sets its own aggregation_group_type_index (mixed targeting). When absent,
        # use the properties/bucketing already resolved by the caller.
        condition_aggregation = condition.fetch(:aggregation_group_type_index, flag_aggregation)

        effective_properties = properties
        effective_bucketing = distinct_id
        effective_known_absent_scope = known_absent_scope

        if condition_aggregation.nil?
          # A person condition under a group flag uses the person, not the group the caller resolved.
          unless flag_aggregation.nil? || context.nil?
            effective_properties = person_properties_with_distinct_id(context)
            effective_bucketing = context[:distinct_id]
            effective_known_absent_scope = known_absent&.person_scope
          end
        else
          # A condition aggregated on a group without a usable key is skipped, and later conditions still run.
          group_name = snapshot[:group_type_mapping][condition_aggregation.to_s.to_sym]
          if group_name.nil? || !FeatureFlagsPoller.usable_group_key?(groups[group_name.to_sym])
            logger.debug do
              "[FEATURE FLAGS] Skipping group condition for flag '#{flag[:key]}': " \
                "group type index #{condition_aggregation} not available"
            end
            next
          end
          if condition_aggregation != flag_aggregation
            # Missing group properties don't skip the condition: each filter decides, as on the flags service.
            group_key = groups[group_name.to_sym]
            effective_properties = { '$group_key': group_key }.merge(group_properties[group_name.to_sym] || {})
            effective_bucketing = group_key
            effective_known_absent_scope = known_absent&.group_scope(group_name, condition_aggregation)
          end
        end

        condition_distinct_id = effective_bucketing
        missing_device_id = false
        # A person condition of a device-bucketed flag hashes the device id. Without one, it is
        # inconclusive once its filters match, whatever its rollout or variants, rather than
        # bucketed on the distinct id.
        if condition_aggregation.nil? && device_bucketed
          if device_id.nil?
            missing_device_id = true
          else
            effective_bucketing = device_id
          end
        end

        outcome =
          if device_bucketed
            condition_match_outcome(flag, condition_distinct_id, condition, effective_properties, evaluation_cache,
                                    cohort_properties, snapshot: snapshot, context: context,
                                                       known_absent_scope: effective_known_absent_scope,
                                                       bucketing_value: effective_bucketing,
                                                       missing_device_id: missing_device_id,
                                                       dependency_evaluation: dependency_evaluation,
                                                       condition_aggregation: condition_aggregation)
          else
            # Without device bucketing the condition hashes its distinct id; skipping the extra keywords
            # keeps the common path as cheap as before.
            condition_match_outcome(flag, condition_distinct_id, condition, effective_properties, evaluation_cache,
                                    cohort_properties, snapshot: snapshot, context: context,
                                                       known_absent_scope: effective_known_absent_scope,
                                                       dependency_evaluation: dependency_evaluation,
                                                       condition_aggregation: condition_aggregation)
          end
        case outcome
        when :match
          variant_override = condition[:variant]
          flag_multivariate = flag_filters[:multivariate] || {}
          flag_variants = flag_multivariate[:variants] || []
          variant = if flag_variants.map { |variant| variant[:key] }.include?(condition[:variant])
                      variant_override
                    else
                      get_matching_variant(flag, effective_bucketing)
                    end
          result = variant || true
          break
        when :out_of_rollout_bound
          break if early_exit
        end
      rescue RequiresServerEvaluation => e
        # Static cohort or other missing server-side data - must fallback to API. Evaluation stops here and
        # skips filters it did not reach, so the flag's definition still counts toward the reason.
        reason = FeatureFlagsPoller.pick_unresolved_reason(inconclusive_reason, e.reason)
        definition_reason = _definition_unresolved_reason(flag, snapshot)
        reason = FeatureFlagsPoller.pick_unresolved_reason(reason, definition_reason) unless definition_reason.nil?
        raise RequiresServerEvaluation.new(e.message, reason: reason)
      rescue InconclusiveMatchError => e
        # Evaluation error (bad regex, invalid date, missing property, etc.)
        # Track that we had an inconclusive match, but try other conditions
        inconclusive_reason = FeatureFlagsPoller.pick_unresolved_reason(inconclusive_reason, e.reason)
      end

      if !result.nil?
        return result
      elsif !inconclusive_reason.nil?
        raise InconclusiveMatchError.new("Can't determine if feature flag is enabled or not with given properties",
                                         reason: inconclusive_reason)
      end

      # We can only return False when all conditions are False
      false
    end

    def person_properties_with_distinct_id(context)
      person_properties = context[:person_properties] || {}
      return person_properties if person_properties.key?(:distinct_id) || person_properties.key?('distinct_id')

      person_properties.merge(distinct_id: context[:distinct_id])
    end

    # Called once evaluation is past the enrollment check, so enrollment never hides a release condition's cause.
    def _definition_unresolved_reason(flag, snapshot)
      self.class.definition_unresolved_reason(flag, snapshot[:flags_by_key] || {}, snapshot[:cohorts],
                                              snapshot[:group_type_mapping], ignore_feature_enrollment: true)
    rescue StandardError
      # A malformed definition must not stop the fallback to the server.
      nil
    end

    def condition_match(flag, distinct_id, condition, properties, evaluation_cache, cohort_properties = {},
                        snapshot: _evaluation_snapshot)
      condition_match_outcome(flag, distinct_id, condition, properties, evaluation_cache,
                              cohort_properties, snapshot: snapshot) == :match
    end

    # Evaluates a single condition group and returns a tri-state outcome:
    #   :match                 - property filters matched AND the rollout included the user
    #   :no_match              - a property filter did NOT match
    #   :out_of_rollout_bound  - property filters matched (or there were none) but the
    #                            rollout percentage excluded the user
    # Distinguishing :no_match from :out_of_rollout_bound lets the caller implement the
    # early_exit behavior (mirrors the server-side Rust evaluation engine).
    #
    # `bucketing_value` is hashed for the rollout. `missing_device_id` marks a person condition of a
    # device-bucketed flag without a device id, so it is inconclusive once its filters match.
    def condition_match_outcome(flag, distinct_id, condition, properties, evaluation_cache, cohort_properties = {},
                                snapshot: _evaluation_snapshot, known_absent_scope: nil, context: nil,
                                bucketing_value: distinct_id, missing_device_id: false,
                                dependency_evaluation: nil, condition_aggregation: nil)
      rollout_percentage = condition[:rollout_percentage]

      unless (condition[:properties] || []).empty?
        # Filters in a condition have no defined order, so an inconclusive filter does not stop the
        # loop: a later filter can still rule the condition out or carry a higher-precedence reason.
        inconclusive_reason = nil
        server_evaluation_error = nil
        condition[:properties].each do |prop|
          matches =
            if prop[:type] == 'flag'
              evaluate_flag_dependency(prop, evaluation_cache, distinct_id, properties, cohort_properties,
                                       snapshot: snapshot, context: context,
                                       dependency_evaluation: dependency_evaluation)
            elsif reads_condition_properties?(prop, condition_aggregation, context)
              FeatureFlagsPoller.match_property(prop, properties, cohort_properties,
                                                property_matching_version: snapshot[:property_matching_version],
                                                known_absent_scope: known_absent_scope)
            else
              filter_properties, filter_scope = filter_property_source(prop, properties, known_absent_scope,
                                                                       condition_aggregation, context, snapshot)
              !filter_properties.nil? &&
                FeatureFlagsPoller.match_property(prop, filter_properties, cohort_properties,
                                                  property_matching_version: snapshot[:property_matching_version],
                                                  known_absent_scope: filter_scope)
            end
          return :no_match unless matches
        rescue RequiresServerEvaluation => e
          # Fall back to the server only when this is the first filter that could not be checked, as
          # when the loop stopped there. After another inconclusive filter, later conditions must still
          # be able to resolve the flag locally.
          server_evaluation_error ||= e if inconclusive_reason.nil?
          inconclusive_reason = FeatureFlagsPoller.pick_unresolved_reason(inconclusive_reason, e.reason)
        rescue InconclusiveMatchError => e
          inconclusive_reason = FeatureFlagsPoller.pick_unresolved_reason(inconclusive_reason, e.reason)
        rescue StandardError
          raise if inconclusive_reason.nil?

          # The condition is already inconclusive, so an unexpected error in a later filter must not
          # fail the whole flag. Later conditions can still resolve it.
          break
        end

        # Raise the original error type: match_feature_flag_properties stops at it and falls back to the
        # server instead of trying later conditions. A later filter can still carry a higher-precedence reason.
        unless server_evaluation_error.nil?
          raise RequiresServerEvaluation.new(server_evaluation_error.message, reason: inconclusive_reason)
        end
        unless inconclusive_reason.nil?
          raise InconclusiveMatchError.new("Can't determine if a condition of flag #{flag[:key]} matches",
                                           reason: inconclusive_reason)
        end
      end

      if missing_device_id
        raise InconclusiveMatchError.new("Can't bucket a condition of flag #{flag[:key]} without a device id",
                                         reason: UnresolvedFlagReason::MISSING_CONTEXT)
      end

      if !rollout_percentage.nil? && (_hash(flag[:key], bucketing_value) > (rollout_percentage.to_f / 100))
        return :out_of_rollout_bound
      end

      :match
    end

    # The common case, checked without allocating on the per-filter hot path.
    def reads_condition_properties?(property, condition_aggregation, context)
      return true if context.nil?

      case property[:type]
      when 'person' then condition_aggregation.nil?
      when 'group'
        filter_index = property[:group_type_index]
        filter_index.nil? ? !condition_aggregation.nil? : filter_index.to_s == condition_aggregation.to_s
      else true
      end
    end

    # Like the flags service, a filter reads the properties of its own type, not those of the condition's
    # aggregation: a person filter reads the person, and a group filter reads the group type it names.
    # Returns the properties and known-absent scope for the filter, or nil properties for a definitive no-match.
    def filter_property_source(property, properties, known_absent_scope, condition_aggregation, context, snapshot)
      return [properties, known_absent_scope] if context.nil?

      type = property[:type]
      known_absent = context[:known_absent]
      # Like posthog-rs, a filter without a type keeps reading the condition's properties, as older definitions expect.
      if type == 'person'
        return [properties, known_absent_scope] if condition_aggregation.nil?

        return [person_properties_with_distinct_id(context), known_absent&.person_scope]
      end
      return [properties, known_absent_scope] unless type == 'group'

      filter_index = property[:group_type_index]
      if filter_index.nil?
        return [properties, known_absent_scope] unless condition_aggregation.nil?

        raise InconclusiveMatchError.new(
          "Can't evaluate group filter '#{property[:key]}' without a group type index in a person condition",
          reason: UnresolvedFlagReason::UNSUPPORTED_DEFINITION
        )
      end
      return [properties, known_absent_scope] if filter_index.to_s == condition_aggregation.to_s

      other_group_type_source(property, filter_index, context, snapshot)
    end

    def other_group_type_source(property, filter_index, context, snapshot)
      key = property[:key].to_s
      group_name = snapshot[:group_type_mapping][filter_index.to_s.to_sym]
      if group_name.nil?
        # The filter has no group type to read. Without group context the flags service reads every key absent.
        return [nil, nil] if group_context?(context)

        return [{}, KnownAbsentPropertyKeys::Scope.new(Set[key], filter_index)]
      end

      group_properties = context[:group_properties][group_name.to_sym] || {}
      listed = context[:known_absent]&.group_keys(group_name) || Set.new
      if FeatureFlagsPoller.usable_group_key?(context[:groups][group_name.to_sym])
        return [group_properties, KnownAbsentPropertyKeys::Scope.new(listed, filter_index)]
      end

      # Without a key for that group type, the supplied properties are all the flags service has.
      supplied = group_properties.key?(key.to_sym) || group_properties.key?(key)
      listed |= [key] unless supplied
      [group_properties, KnownAbsentPropertyKeys::Scope.new(listed, filter_index)]
    end

    # The flags service adds a supplied group key as `$group_key`, so an unusable injected key isn't context.
    def group_context?(context)
      return true if context[:groups].values.any? { |group_key| FeatureFlagsPoller.usable_group_key?(group_key) }

      context[:group_properties].values.any? do |group_properties|
        group_properties.any? do |name, value|
          name.to_s != '$group_key' || FeatureFlagsPoller.usable_group_key?(value)
        end
      end
    end

    # This function takes a distinct_id and a feature flag key and returns a float between 0 and 1.
    # Given the same distinct_id and key, it'll always return the same float. These floats are
    # uniformly distributed between 0 and 1, so if we want to show this feature to 20% of traffic
    # we can do _hash(key, distinct_id) < 0.2
    def _hash(key, distinct_id, salt = '')
      hash_key = Digest::SHA1.hexdigest "#{key}.#{distinct_id}#{salt}"
      (Integer(hash_key[0..14], 16).to_f / 0xfffffffffffffff)
    end

    # An experiment holdout excludes an identifier from the flag's release conditions
    # entirely, resolving it to the synthetic variant "holdout-<id>". That variant does
    # not need to exist in `filters.multivariate.variants`. Returns nil when the flag has
    # no usable holdout or the identifier falls outside it, leaving ordinary evaluation
    # unchanged.
    def holdout_variant_for(holdout, bucketing_value, missing_device_id: false)
      return nil if holdout.nil?

      percentage = holdout_exclusion_percentage(holdout)
      return nil if percentage.nil?

      if missing_device_id
        # A device-bucketed person flag without a device id: hashing another identity would
        # hold out the wrong population. Even 100% is inconclusive, as for a missing group key.
        return nil if percentage.zero?

        raise InconclusiveMatchError.new("Can't evaluate a device-bucketed holdout without a device id",
                                         reason: UnresolvedFlagReason::MISSING_CONTEXT)
      end
      # The server treats 100 as everyone without hashing, so a full holdout can't miss on a hash boundary.
      return nil if percentage < 100 && _holdout_hash(bucketing_value) > (percentage / 100)

      "holdout-#{holdout[:id]}"
    end

    def holdout_excludes_anyone?(holdout)
      percentage = holdout_exclusion_percentage(holdout)
      !percentage.nil? && percentage.positive?
    end

    # The exclusion percentage of a usable holdout, or nil. The server clamps an out-of-range percentage
    # rather than rejecting it. Fractional percentages are kept as-is.
    def holdout_exclusion_percentage(holdout)
      return nil unless holdout.is_a?(Hash)

      exclusion_percentage = holdout[:exclusion_percentage]
      return nil if holdout[:id].nil? || !exclusion_percentage.is_a?(Numeric)

      exclusion_percentage.to_f.clamp(0, 100)
    end

    # Holdout membership hashes `holdout-<bucketing value>` with no separator, salt, flag
    # key or holdout id taking part, so one identity lands in the same holdout population
    # on every flag, the way the server buckets it. The dot-separated flag hash above
    # selects a different population and must not be reused here.
    def _holdout_hash(bucketing_value)
      hash_key = Digest::SHA1.hexdigest "holdout-#{bucketing_value}"
      (Integer(hash_key[0..14], 16).to_f / 0xfffffffffffffff)
    end

    def get_matching_variant(flag, distinct_id)
      hash_value = _hash(flag[:key], distinct_id, 'variant')
      matching_variant = variant_lookup_table(flag).find do |variant|
        hash_value >= variant[:value_min] and hash_value < variant[:value_max]
      end
      matching_variant.nil? ? nil : matching_variant[:key]
    end

    def variant_lookup_table(flag)
      lookup_table = []
      value_min = 0
      flag_filters = flag[:filters] || {}
      variants = flag_filters[:multivariate] || {}
      multivariates = variants[:variants] || []
      multivariates.each do |variant|
        value_max = value_min + (variant[:rollout_percentage].to_f / 100)
        lookup_table << { value_min: value_min, value_max: value_max, key: variant[:key] }
        value_min = value_max
      end
      lookup_table
    end

    # Calls +method_name+ on the cache provider in its own thread and waits at most
    # CACHE_PROVIDER_CALL_TIMEOUT_SECONDS for it, raising CacheProviderCallError past that. Only one call
    # runs at a time: while a call the SDK stopped waiting for is still running, later calls raise
    # CacheProviderCallError, at once or, with +wait_for_idle+, once that call outlasts the same deadline; a
    # +shutdown+ that outlasts it is deferred until that call returns. Once shutting down, only +shutdown+ is called.
    # A result returned after the caller stopped waiting is discarded, and an error raised then is logged. Errors
    # raised in time are re-raised, any outside StandardError, fatal ones included, wrapped in CacheProviderCallError,
    # so no provider error ever propagates past the SDK's fallbacks.
    def _call_cache_provider(method_name, *args, wait_for_idle: false)
      deadline = monotonic_time + CACHE_PROVIDER_CALL_TIMEOUT_SECONDS
      _forget_parent_cache_provider_call
      call_token = Object.new
      results = Thread::Queue.new
      # Claiming the slot and starting the worker that frees it happen with interrupts such as Timeout.timeout held
      # off, so an interrupt can't leave the slot claimed with no worker to free it. Waiting for an earlier call
      # inside still takes them, so a caller can be cut short there.
      outcome = nil
      started = false
      begin
        Thread.handle_interrupt(Object => :never) do
          _claim_cache_provider_call(call_token, deadline, method_name, wait_for_idle)
          begin
            _start_cache_provider_call(call_token, deadline, results, method_name, args)
            started = true
          ensure
            _release_cache_provider_call(call_token) unless started
          end
        end
        outcome = results.pop(timeout: [deadline - monotonic_time, 0].max)
      ensure
        # Also when the caller is cut short, such as by Timeout.timeout around a reload, including by an interrupt
        # held off until the worker started, so later calls skip the stuck call rather than each waiting for it.
        if started && outcome.nil?
          # Interrupts are held off so one can't skip marking the call abandoned, and the rescue only swallows the
          # logger's own failure; a Ctrl-C or Timeout that arrives meanwhile is delivered once the block exits.
          Thread.handle_interrupt(Object => :never) do
            late_outcome = _abandon_cache_provider_call(call_token, results)
            begin
              _log_late_cache_provider_error(method_name, late_outcome[1]) if late_outcome&.[](1)
            rescue Exception # rubocop:disable Lint/RescueException -- must not replace the caller's own exception
              nil
            end
          end
        end
      end
      if outcome.nil?
        raise CacheProviderCallError,
              "#{method_name} did not return within #{CACHE_PROVIDER_CALL_TIMEOUT_SECONDS} seconds"
      end

      value, error = outcome
      case error
      when nil then value
      when StandardError then raise error
      else raise CacheProviderCallError, "#{error.class}: #{error.message}", cause: error
      end
    end

    def _claim_cache_provider_call(call_token, deadline, method_name, wait_for_idle)
      shutdown = method_name == :shutdown
      @cache_provider_call_mutex.synchronize do
        loop do
          # Provider shutdown may already have closed its connections.
          raise CacheProviderCallError, 'the client is shutting down' if !shutdown && @shut_down.true?
          break unless @cache_provider_call_running

          remaining = deadline - monotonic_time
          # A call still within its own limit is waited for, so overlapping reloads and polls take turns. One the SDK
          # already gave up on is stuck, so only shutdown waits for it.
          unless remaining.positive? && (wait_for_idle || !@cache_provider_call_abandoned)
            if shutdown
              @cache_provider_shutdown_deferred = true
              raise CacheProviderCallError,
                    'an earlier cache provider call has not returned; shutdown runs once it returns'
            end
            raise CacheProviderCallError, 'an earlier cache provider call has not returned'
          end

          Thread.handle_interrupt(Object => :immediate) do
            @cache_provider_call_finished.wait(@cache_provider_call_mutex, remaining)
          end
        end
        # Shutdown still runs when the slot frees up right at its deadline; nothing would run it later.
        if !wait_for_idle && monotonic_time >= deadline
          raise CacheProviderCallError, 'an earlier cache provider call has not returned'
        end

        @cache_provider_call_running = call_token
        @cache_provider_call_abandoned = false
      end
    end

    def _start_cache_provider_call(call_token, deadline, results, method_name, args)
      Thread.new do
        outcome = [nil, nil]
        begin
          # The worker inherits the caller's held-off interrupts; the provider gets them back, so its own
          # Timeout.timeout still works.
          outcome = Thread.handle_interrupt(Object => :immediate) do
            [@flag_definition_cache_provider.public_send(method_name, *args), nil]
          end
        rescue Exception => e # rubocop:disable Lint/RescueException -- every provider error is contained
          outcome = [nil, e]
        ensure
          late, run_deferred_shutdown =
            _finish_cache_provider_call(call_token, results, outcome, monotonic_time >= deadline)
          begin
            # The caller stopped waiting, so nobody else will see this error.
            _log_late_cache_provider_error(method_name, outcome[1]) if late && outcome[1]
          ensure
            begin
              # A worker killed at process exit is aborting and can't be interrupted again, so a hung provider
              # shutdown here would hang the exit.
              _run_deferred_cache_provider_shutdown if run_deferred_shutdown && Thread.current.status != 'aborting'
            ensure
              _release_cache_provider_call(call_token) if run_deferred_shutdown
            end
          end
        end
      end
    end

    # Ends the worker's call: publishes its outcome unless the caller stopped waiting, and frees the slot unless a
    # deferred shutdown is to run in it next. Returns whether the outcome came too late, and whether to run that
    # shutdown, which runs at most once.
    def _finish_cache_provider_call(call_token, results, outcome, past_deadline)
      @cache_provider_call_mutex.synchronize do
        own_call = @cache_provider_call_running.equal?(call_token)
        late = past_deadline || (own_call && @cache_provider_call_abandoned)
        run_deferred_shutdown = own_call && @cache_provider_shutdown_deferred
        @cache_provider_shutdown_deferred = false if run_deferred_shutdown
        if own_call && !run_deferred_shutdown
          @cache_provider_call_running = nil
          @cache_provider_call_abandoned = false
          @cache_provider_call_finished.broadcast
        end
        # Published under the lock, so a caller giving up at the same moment finds either the call still running
        # or its outcome in the queue.
        results << (late ? nil : outcome)
        [late, run_deferred_shutdown]
      end
    end

    def _run_deferred_cache_provider_shutdown
      Thread.handle_interrupt(Object => :immediate) { @flag_definition_cache_provider.shutdown }
    rescue Exception => e # rubocop:disable Lint/RescueException -- every provider error is contained
      _log_cache_provider_shutdown_error("#{e.class}: #{e.message}")
    end

    # @return [Numeric, nil] the effective polling interval, or nil when automatic polling is disabled.
    def resolve_polling_interval(polling_interval, warn:)
      return nil if polling_interval.nil?

      default = Defaults::FeatureFlags::POLLING_INTERVAL_SECONDS
      # +false+ meant the default before nil and 0 disabled polling, e.g. from `Rails.env.production? && 60`.
      return default if polling_interval == false

      # is_a? rather than `case/when Numeric`, which does not match ActiveSupport::Duration.
      unless polling_interval.is_a?(Numeric)
        # A numeric String, e.g. from an environment variable, was accepted by Concurrent::TimerTask before.
        parsed = Float(polling_interval, exception: false) if polling_interval.is_a?(String)
        if parsed.nil?
          if warn
            logger.warn(
              "[FEATURE FLAGS] feature_flags_polling_interval #{polling_interval.inspect} is not a number; " \
              "using the default #{default} seconds"
            )
          end
          return default
        end
        polling_interval = parsed
      end

      return nil if polling_interval.zero?

      minimum = Defaults::FeatureFlags::MIN_POLLING_INTERVAL_SECONDS
      return polling_interval if polling_interval >= minimum

      if warn
        logger.warn(
          "[FEATURE FLAGS] feature_flags_polling_interval #{polling_interval} is below the minimum; " \
          "raised to #{minimum} seconds"
        )
      end
      minimum
    end

    # With polling disabled, flag reads retry a failed first load only when no load is in flight and the
    # backoff since the last failed attempt has passed. Manual reloads skip these checks. With in_background,
    # the load runs on a background thread so the caller does not wait for it.
    def _load_feature_flags_without_polling(force_reload, in_background: false)
      return if !force_reload && @definitions_loaded_ever.true?

      @initial_load_retry_mutex.synchronize do
        if @initial_load_retry_pid != Process.pid
          @initial_load_retry_pid = Process.pid
          @loads_in_flight = 0
        end
        unless force_reload
          return if @definitions_loaded_ever.true? || @loads_in_flight.positive?
          return if @next_initial_load_retry_at && monotonic_time < @next_initial_load_retry_at
        end
        @loads_in_flight += 1
      end

      if in_background
        Concurrent::Promises.future { _run_load_without_polling(skip_if_shut_down: true) }
      else
        _run_load_without_polling
      end
    end

    def _run_load_without_polling(skip_if_shut_down: false)
      _load_feature_flags unless skip_if_shut_down && @shut_down.true?
    ensure
      @initial_load_retry_mutex.synchronize do
        @loads_in_flight -= 1
        unless @definitions_loaded_ever.true?
          @next_initial_load_retry_at = monotonic_time + @initial_load_retry_backoff
          @initial_load_retry_backoff = [@initial_load_retry_backoff * 2, MAX_INITIAL_LOAD_RETRY_BACKOFF_SECONDS].min
        end
      end
    end

    def _log_late_cache_provider_error(method_name, error)
      logger.error(
        "[FEATURE FLAGS] Cache provider #{method_name} failed after the SDK stopped waiting: " \
        "#{error.class}: #{error.message}"
      )
    rescue StandardError
      nil
    end

    # Marks the caller's own call as stuck. By the time the caller gave up, that call may have ended and another
    # started, which must not be marked; its outcome, already published, is returned instead.
    def _abandon_cache_provider_call(call_token, results)
      @cache_provider_call_mutex.synchronize do
        @cache_provider_call_finished.broadcast
        if @cache_provider_call_running.equal?(call_token)
          @cache_provider_call_abandoned = true
          next nil
        end

        results.pop(timeout: 0)
      end
    end

    def _release_cache_provider_call(call_token)
      @cache_provider_call_mutex.synchronize do
        next unless @cache_provider_call_running.equal?(call_token)

        @cache_provider_call_running = nil
        @cache_provider_call_abandoned = false
        @cache_provider_call_finished.broadcast
      end
    end

    # A forked child inherits the parent's call state, but not the thread that would clear it. Only the thread that
    # forked survives in the child, so the parent's lock is free there; the fork lock makes one thread reset the state.
    def _forget_parent_cache_provider_call
      return if @cache_provider_call_pid == Process.pid

      @cache_provider_fork_mutex.synchronize do
        next if @cache_provider_call_pid == Process.pid

        @cache_provider_call_mutex = Mutex.new
        @cache_provider_call_finished = ConditionVariable.new
        @cache_provider_call_running = nil
        @cache_provider_call_abandoned = false
        @cache_provider_shutdown_deferred = false
        @cache_provider_call_pid = Process.pid
      end
    end

    def _shutdown_cache_provider
      _call_cache_provider(:shutdown, wait_for_idle: true)
    rescue StandardError => e
      _log_cache_provider_shutdown_error(e)
    end

    # Logging can fail on a closed log device at exit, which must not escape Client#shutdown.
    def _log_cache_provider_shutdown_error(error)
      logger.error("[FEATURE FLAGS] Cache provider shutdown error: #{error}")
    rescue StandardError
      nil
    end

    # A load still in flight when shutdown starts stops before it fetches, reads or stores definitions, so it
    # neither starts a request nor reaches the cache provider after provider shutdown.
    def _load_feature_flags
      return if @shut_down.true?

      should_fetch = true

      if @flag_definition_cache_provider
        begin
          # Cache-only readers must not acquire or renew fetch leadership.
          should_fetch = @secret_key && _call_cache_provider(:should_fetch_flag_definitions?)
        rescue StandardError => e
          logger.error("[FEATURE FLAGS] Cache provider should_fetch error: #{e}")
          should_fetch = true
        end
      end

      return if @shut_down.true?
      return _fetch_and_apply_flag_definitions if should_fetch
      return if _apply_cached_flag_definitions
      return if @shut_down.true?

      # Emergency fallback: only a keyed client with nothing loaded fetches past a negative decision.
      _fetch_and_apply_flag_definitions if @secret_key && !definitions_loaded?
    end

    # Returns true when the provider supplied definitions that were applied. A miss or read
    # error leaves any loaded definitions in place.
    def _apply_cached_flag_definitions
      cached_data = _call_cache_provider(:flag_definitions)
      if cached_data.nil?
        logger.debug '[FEATURE FLAGS] External cache has no flag definitions'
        return false
      end

      unless cached_data.is_a?(Hash) && get_by_symbol_or_string_key(cached_data, 'flags').is_a?(Array)
        raise ArgumentError, 'Cached flag definitions must contain a flags array'
      end

      logger.debug '[FEATURE FLAGS] Using cached flag definitions from external cache'
      _apply_flag_definitions(cached_data)
      true
    rescue StandardError => e
      logger.error("[FEATURE FLAGS] Cache provider get error: #{e}")
      false
    end

    def _fetch_and_apply_flag_definitions
      unless @secret_key
        logger.warn '[FEATURE FLAGS] A secret_key is required to fetch flag definitions from PostHog'
        return
      end

      begin
        res = _request_feature_flag_definitions(etag: @flags_etag.value)
      rescue StandardError => e
        @on_error.call(-1, e.to_s)
        return
      end

      # Handle 304 Not Modified - flags haven't changed, skip processing
      # Only update ETag if the 304 response includes one
      if res[:not_modified]
        @flags_etag.value = res[:etag] if res[:etag]
        logger.debug '[FEATURE FLAGS] Flags not modified (304), using cached data'
        return
      end

      # Handle quota limits with 402 status
      if res.is_a?(Hash) && res[:status] == 402
        logger.warn(
          '[FEATURE FLAGS] Feature flags quota limit exceeded - unsetting all local flags. ' \
          'Learn more about billing limits at https://posthog.com/docs/billing/limits-alerts'
        )
        @flag_definitions_update_mutex.synchronize do
          definitions_were_loaded = definitions_loaded?
          @feature_flags = Concurrent::Array.new
          @feature_flags_by_key = {}
          @group_type_mapping = Concurrent::Hash.new
          @cohorts = Concurrent::Hash.new
          @flag_definitions_loaded_at.value = nil
          @minimal_flag_called_events = false
          @definition_snapshot.value = {
            flags: @feature_flags, flags_by_key: @feature_flags_by_key,
            group_type_mapping: @group_type_mapping, cohorts: @cohorts,
            minimal_flag_called_events: false, property_matching_version: 1
          }.freeze
          @loaded_flags_successfully_once.make_false
          @quota_limited.make_true
          @on_flag_definitions_updated&.call if definitions_were_loaded
        end
        return
      end

      if res.key?(:flags)
        # Only update ETag on successful responses with flag data
        @flags_etag.value = res[:etag]

        _apply_flag_definitions(res)
        _store_in_cache_provider
      else
        logger.debug "Failed to load feature flags: #{res}"
      end
    end

    def _store_in_cache_provider
      return unless @flag_definition_cache_provider
      return if @shut_down.true?

      begin
        snapshot = _evaluation_snapshot
        data = {
          flags: snapshot[:flags].to_a,
          group_type_mapping: snapshot[:group_type_mapping].to_h,
          cohorts: snapshot[:cohorts].to_h,
          minimal_flag_called_events: snapshot[:minimal_flag_called_events],
          property_matching_version: snapshot[:property_matching_version]
        }
        _call_cache_provider(:on_flag_definitions_received, data)
      rescue StandardError => e
        logger.error("[FEATURE FLAGS] Cache provider store error: #{e}")
      end
    end

    def _apply_flag_definitions(data)
      flags = get_by_symbol_or_string_key(data, 'flags') || []
      group_type_mapping = get_by_symbol_or_string_key(data, 'group_type_mapping') || {}
      cohorts = get_by_symbol_or_string_key(data, 'cohorts') || {}
      minimal_flag_called_events = get_by_symbol_or_string_key(data, 'minimal_flag_called_events')

      property_matching_version = get_by_symbol_or_string_key(data, 'property_matching_version') || 1
      new_flags = Concurrent::Array.new(flags.map { |f| deep_symbolize_keys(f) })
      new_by_key = {}
      new_flags.each do |flag|
        new_by_key[flag[:key]] = flag unless flag[:key].nil?
      end
      new_group_type_mapping = Concurrent::Hash[deep_symbolize_keys(group_type_mapping)]
      new_cohorts = Concurrent::Hash[deep_symbolize_keys(cohorts)]
      unresolvable_flags = _unresolvable_flags(new_flags, new_by_key, new_cohorts, new_group_type_mapping)
      has_device_bucketed_flags = new_flags.any? { |flag| FeatureFlagsPoller.device_bucketed?(flag) }
      unwarned_flags = nil

      # A read of the new definitions must not record its event before the tracker reset.
      @flag_definitions_update_mutex.synchronize do
        @definition_snapshot.value = {
          flags: new_flags, flags_by_key: new_by_key,
          group_type_mapping: new_group_type_mapping, cohorts: new_cohorts,
          minimal_flag_called_events: minimal_flag_called_events == true,
          property_matching_version: property_matching_version,
          has_device_bucketed_flags: has_device_bucketed_flags
        }.freeze
        @feature_flags = new_flags
        @feature_flags_by_key = new_by_key
        @group_type_mapping = new_group_type_mapping
        @cohorts = new_cohorts
        @minimal_flag_called_events = minimal_flag_called_events == true
        @flag_definitions_loaded_at.value = (Time.now.to_f * 1000).to_i
        @loaded_flags_successfully_once.make_true if @loaded_flags_successfully_once.false?
        @definitions_loaded_ever.make_true
        @quota_limited.make_false
        # Rebuilt from the current definitions, so a flag that is deleted or becomes resolvable is
        # forgotten and warns again if it later returns to an unresolvable definition.
        unwarned_flags = unresolvable_flags.reject { |key, entry| @warned_unresolvable_flags[key] == entry }
        @warned_unresolvable_flags = unresolvable_flags
        @on_flag_definitions_updated&.call
      end
      _warn_about_unresolvable_flags(unwarned_flags)
      logger.debug "Loaded #{new_flags.length} feature flags and #{new_cohorts.length} cohorts"
    end

    # Flag key => [reason, definition] for each flag that local evaluation never resolves. Hash#== compares
    # the definition by content and ignores key order, so a reordered copy does not warn again.
    def _unresolvable_flags(flags, flags_by_key, cohorts, group_type_mapping)
      flags.each_with_object({}) do |flag, unresolvable|
        next if flag[:evaluation_runtime] == 'client'

        reason = self.class.definition_unresolved_reason(flag, flags_by_key, cohorts, group_type_mapping)
        next if reason.nil? || flag[:key].nil?

        unresolvable[flag[:key]] = [reason, flag]
      rescue StandardError
        # Evaluation reports a definition this malformed when the flag is used.
        next
      end
    end

    def _warn_about_unresolvable_flags(unresolvable_flags)
      keys_by_reason = unresolvable_flags.keys.group_by { |key| unresolvable_flags[key].first }

      experience_continuity_keys = keys_by_reason[UnresolvedFlagReason::EXPERIENCE_CONTINUITY]
      if experience_continuity_keys
        logger.warn(
          "[FEATURE FLAGS] #{experience_continuity_keys.length} flag(s) have experience continuity enabled and " \
          "can't be evaluated locally (reason: #{UnresolvedFlagReason::EXPERIENCE_CONTINUITY}): " \
          "#{experience_continuity_keys.join(', ')}. Evaluating them makes a remote request, or leaves them " \
          'unresolved with only_evaluate_locally: true. To evaluate them locally, disable experience continuity ' \
          'on these flags in PostHog.'
        )
      end

      unsupported_definition_keys = keys_by_reason[UnresolvedFlagReason::UNSUPPORTED_DEFINITION]
      return unless unsupported_definition_keys

      logger.warn(
        "[FEATURE FLAGS] #{unsupported_definition_keys.length} flag(s) use something local evaluation doesn't " \
        'support, such as a static cohort, an unknown operator or filter type, a malformed value, or a missing or ' \
        "circular flag dependency (reason: #{UnresolvedFlagReason::UNSUPPORTED_DEFINITION}): " \
        "#{unsupported_definition_keys.join(', ')}. Evaluating them makes a remote request when evaluation " \
        'reaches that part, or leaves them unresolved with only_evaluate_locally: true. To evaluate them ' \
        'locally, change these flags in PostHog or upgrade posthog-ruby.'
      )
    end

    def _request_feature_flag_definitions(etag: nil)
      uri = URI("#{@host}/flags/definitions")
      uri.query = URI.encode_www_form([['token', @project_api_key], %w[send_cohorts true]])
      req = Net::HTTP::Get.new(uri)
      req['Authorization'] = "Bearer #{@secret_key}"
      req['If-None-Match'] = etag if etag

      _request(uri, req, nil, include_etag: true)
    end

    # JSON has no NaN or infinity, so a non-finite group key would fail the whole request. It counts as no key
    # locally, so it's left out of the request too.
    def without_non_finite_group_keys(groups, group_properties)
      non_finite = groups&.select { |_name, key| key.is_a?(Float) && !key.finite? }
      return [groups, group_properties] if non_finite.nil? || non_finite.empty?

      group_properties = group_properties.to_h do |name, properties|
        next [name, properties] unless non_finite.key?(name) && properties.is_a?(Hash)

        [name, properties.reject { |key, value| key.to_s == '$group_key' && value.equal?(non_finite[name]) }]
      end
      [groups.except(*non_finite.keys), group_properties]
    end

    def _request_feature_flag_evaluation(data = {})
      uri = URI("#{@host}/flags/?v=2")
      req = Net::HTTP::Post.new(uri)
      req['Content-Type'] = 'application/json'
      data['token'] = @project_api_key
      req.body = data.to_json

      _request(
        uri,
        req,
        @feature_flag_request_timeout_seconds,
        retry_status_codes: RETRYABLE_FLAGS_REQUEST_STATUS_CODES
      )
    end

    def _request_remote_config_payload(flag_key)
      # The project token is checked before the secret key, so a client that can't send anything
      # doesn't also complain about a credential it would never have used.
      return nil if _blank_credential?(@project_api_key)

      if _blank_credential?(@secret_key)
        logger.warn('[FEATURE FLAGS] You have to specify a secret_key or personal_api_key to read a remote ' \
                    'config payload.')
        return nil
      end

      flag_key_bytes = flag_key.b
      if ['', '.', '..'].include?(flag_key_bytes)
        logger.error("[FEATURE FLAGS] Remote config requires a non-empty, non-dot flag key, got #{flag_key.inspect}")
        return nil
      end

      segment = flag_key_bytes.gsub(/[^A-Za-z0-9\-._~]/n) { |byte| format('%%%02X', byte.ord) }
      uri = URI("#{@host}/api/projects/@current/feature_flags/#{segment}/remote_config")
      uri.query = URI.encode_www_form([['token', @project_api_key]])
      req = Net::HTTP::Get.new(uri)
      req['Content-Type'] = 'application/json'
      req['Authorization'] = "Bearer #{@secret_key}"
      req['User-Agent'] = @user_agent

      # This capability has its own request path rather than sharing `_request`, whose status merging,
      # retries and re-raising are shaped for the flags endpoints: a remote config read sends exactly one
      # request, returns the payload as PostHog holds it, and never raises at the caller.
      _remote_config_payload_response(uri, req)
    end

    # A credential that is missing, empty or only whitespace counts as not set.
    def _blank_credential?(value)
      value.nil? || value.to_s.strip.empty?
    end

    def _remote_config_payload_response(uri, req)
      request_timeout = @feature_flag_request_timeout_seconds || 10

      Net::HTTP.start(
        uri.hostname,
        uri.port,
        use_ssl: uri.scheme == 'https',
        open_timeout: request_timeout,
        read_timeout: request_timeout,
        write_timeout: request_timeout
      ) do |http|
        res = http.request(req)
        status_code = res.code.to_i
        unless (200..299).cover?(status_code)
          logger.error(
            "[FEATURE FLAGS] Unable to read remote config payload from #{_mask_tokens_in_url(uri.to_s)}: " \
            "HTTP #{status_code}"
          )
          return nil
        end

        # A flag with no payload answers 200 with an empty body. That is no payload, not a failure.
        body = res.body.to_s
        return nil if body.strip.empty?

        return _decode_remote_config_payload(body)
      end
    rescue StandardError => e
      logger.error("[FEATURE FLAGS] Unable to read remote config payload from #{_mask_tokens_in_url(uri.to_s)}: #{e}")
      nil
    end

    # The endpoint answers with a JSON string holding the payload's JSON text, so a decoded String is
    # parsed once more. A string that isn't JSON is the payload itself and comes back unchanged.
    def _decode_remote_config_payload(body)
      decoded = JSON.parse(body, symbolize_names: true)
      return decoded unless decoded.is_a?(String)

      begin
        JSON.parse(decoded, symbolize_names: true)
      rescue JSON::ParserError
        decoded
      end
    end

    # Transient network errors that are safe to retry. Flag requests are
    # retry-safe (stateless reads and evaluations, no server-side mutation), so
    # a one-off blip (TCP retransmit, TLS jitter, an edge/proxy hiccup) should
    # be absorbed by a retry rather than surfaced to the caller.
    RETRYABLE_REQUEST_ERRORS = [
      Timeout::Error, # covers Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout
      Errno::ECONNRESET,
      EOFError
    ].freeze
    RETRYABLE_FLAGS_REQUEST_STATUS_CODES = [502, 504].freeze

    def _request(uri, request_object, timeout = nil, include_etag: false, retry_status_codes: [])
      request_object['User-Agent'] = @user_agent
      request_timeout = timeout || 10
      backoff_policy = nil
      attempts = 0

      loop do
        attempts += 1
        Net::HTTP.start(
          uri.hostname,
          uri.port,
          use_ssl: uri.scheme == 'https',
          open_timeout: request_timeout,
          read_timeout: request_timeout,
          write_timeout: request_timeout
        ) do |http|
          res = http.request(request_object)
          status_code = res.code.to_i
          etag = include_etag ? res['ETag'] : nil

          if retry_status_codes.include?(status_code) && attempts <= @feature_flag_request_max_retries
            backoff_policy ||= BackoffPolicy.new
            interval = backoff_policy.next_interval.to_f / 1000
            logger.debug(
              "Retrying request to #{_mask_tokens_in_url(uri.to_s)} after HTTP #{status_code} (attempt #{attempts})"
            )
            sleep(interval)
            next
          end

          # Handle 304 Not Modified - return special response indicating no change
          if status_code == 304
            logger.debug("#{request_object.method} #{_mask_tokens_in_url(uri.to_s)} returned 304 Not Modified")
            return { not_modified: true, etag: etag, status: status_code }
          end

          # Parse response body to hash
          begin
            response = JSON.parse(res.body, symbolize_names: true)
            # Only add status (and etag if requested) if response is a hash
            extra_fields = { status: status_code }
            extra_fields[:etag] = etag if include_etag
            response = response.merge(extra_fields) if response.is_a?(Hash)
            return response
          rescue JSON::ParserError
            # Handle case when response isn't valid JSON
            error_response = { error: 'Invalid JSON response', body: res.body, status: status_code }
            error_response[:etag] = etag if include_etag
            return error_response
          end
        end
      rescue *RETRYABLE_REQUEST_ERRORS => e
        if attempts <= @feature_flag_request_max_retries
          backoff_policy ||= BackoffPolicy.new
          interval = backoff_policy.next_interval.to_f / 1000
          logger.debug("Retrying request to #{_mask_tokens_in_url(uri.to_s)} after #{e.class} (attempt #{attempts})")
          sleep(interval)
          next
        end
        logger.debug("Unable to complete request to #{_mask_tokens_in_url(uri.to_s)}")
        raise
      rescue Errno::EINVAL,
             Net::HTTPBadResponse,
             Net::HTTPHeaderSyntaxError,
             Net::ProtocolError
        logger.debug("Unable to complete request to #{_mask_tokens_in_url(uri.to_s)}")
        raise
      end
    end

    def _mask_tokens_in_url(url)
      url.gsub(/token=([^&]{10})[^&]*/, 'token=\1...')
    end
  end
end
