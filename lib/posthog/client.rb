# frozen_string_literal: true

require 'time'
require 'json'
require 'securerandom'

require 'posthog/defaults'
require 'posthog/logging'
require 'posthog/utils'
require 'posthog/send_worker'
require 'posthog/noop_worker'
require 'posthog/message_batch'
require 'posthog/transport'
require 'posthog/feature_flags'
require 'posthog/feature_flag_evaluations'
require 'posthog/send_feature_flags_options'
require 'posthog/exception_capture'
require 'posthog/emails'
require 'posthog/internal/context'
require 'posthog/internal/exit_flush'

module PostHog
  class Client
    include PostHog::Utils
    include PostHog::Logging

    # Strict allowlist of properties kept on minimal `$feature_flag_called`
    # events (server-gated, non-experiment flags only). Everything else —
    # context properties, `$feature/<key>`, payloads, system metadata — is
    # stripped. Includes symbol forms so allowlisted properties supplied
    # through context with symbol keys survive.
    MINIMAL_FLAG_CALLED_EVENT_PROPERTIES = %w[
      $feature_flag
      $feature_flag_response
      $feature_flag_has_experiment
      $feature_flag_id
      $feature_flag_version
      $feature_flag_reason
      $feature_flag_request_id
      $feature_flag_evaluated_at
      $feature_flag_error
      locally_evaluated
      $groups
      $process_person_profile
      $session_id
      $is_server
      $lib
      $lib_version
      $release_id
    ].flat_map { |key| [key, key.to_sym] }.freeze
    private_constant :MINIMAL_FLAG_CALLED_EVENT_PROPERTIES

    # Events whose whole purpose is a person, alias or group update. PostHog drops them when person
    # processing is off, so a configured `$process_person_profile` never reaches them.
    IDENTITY_EVENTS = %w[$identify $create_alias $merge_dangerously $groupidentify $set $set_once].freeze
    private_constant :IDENTITY_EVENTS

    PROCESS_PERSON_PROFILE_PROPERTY = '$process_person_profile'
    private_constant :PROCESS_PERSON_PROFILE_PROPERTY

    # Holds the id that `posthog-cli release resolve` prints. Error tracking
    # links an exception to its release by this id, because a Ruby app has no
    # build step that could inject it.
    RELEASE_ID_ENV_VAR = 'POSTHOG_RELEASE_ID'
    private_constant :RELEASE_ID_ENV_VAR

    CAPTURED_EXCEPTION_IVAR = :@posthog_exception_captured
    private_constant :CAPTURED_EXCEPTION_IVAR

    # Thread-safe tracking of client instances per API key for singleton warnings
    @instances_by_api_key = {}
    @instances_mutex = Mutex.new

    class << self
      # Resets instance tracking. Used primarily for testing.
      # In production, instance counts persist for the lifetime of the process.
      def reset_instance_tracking!
        @instances_mutex.synchronize do
          @instances_by_api_key = {}
        end
      end

      def _increment_instance_count(api_key)
        @instances_mutex.synchronize do
          count = @instances_by_api_key[api_key] || 0
          @instances_by_api_key[api_key] = count + 1
          count
        end
      end

      def _decrement_instance_count(api_key)
        @instances_mutex.synchronize do
          count = (@instances_by_api_key[api_key] || 1) - 1
          @instances_by_api_key[api_key] = [count, 0].max
        end
      end
    end

    # @param opts [Hash] Client configuration.
    # @option opts [String, nil] :api_key Your project's API key. Missing or blank values disable the client.
    # @option opts [String, nil] :secret_key The credential used to fetch local feature flag definitions and remote
    #   config. Accepts either a Personal API Key (`phx_...`) or a Project Secret API Key (`phs_...`). Not required
    #   for local evaluation when definitions are read from +:flag_definition_cache_provider+.
    # @option opts [String, nil] :personal_api_key
    #   @deprecated Use +:secret_key+ instead. Retained as an alias; when both are supplied, +:secret_key+ wins.
    # @option opts [String] :host Fully qualified hostname of the PostHog server. Defaults to `https://us.i.posthog.com`.
    # @option opts [Integer] :max_queue_size Maximum number of calls to remain queued. Defaults to 10_000.
    # @option opts [Integer] :batch_size Maximum number of events to send in one async batch.
    # @option opts [Numeric] :flush_interval_seconds Maximum seconds to wait for an async batch to fill before sending.
    #   Defaults to 5.
    # @option opts [Boolean] :test_mode +true+ if messages should remain queued for testing. This also turns off
    #   the automatic flush at process exit. Defaults to +false+.
    # @option opts [Boolean] :sync_mode +true+ to send events synchronously on the calling thread. Useful in
    #   forking environments like Sidekiq and Resque. Defaults to +false+.
    # @option opts [Proc] :on_error Callback invoked as `on_error.call(status, error)` for API or serialization errors.
    # @option opts [Numeric, nil] :feature_flags_polling_interval How often to poll for feature flag definition
    #   changes, in seconds. Defaults to 30 when omitted. Values below 5 (including negatives) are raised to 5
    #   with a warning. +0+ or an explicit +nil+ disables automatic polling and logs a warning: definitions still
    #   load once at startup and on {#reload_feature_flags}. If the startup load fails, flag reads retry it no
    #   sooner than 5 seconds after the last failed attempt, doubling up to 60 seconds, until a load succeeds.
    #   A numeric String such as +'30'+ is converted to a number. +false+, or a String that is not a number, uses
    #   the 30-second default; a non-numeric String also logs a warning.
    # @option opts [Integer] :feature_flag_request_timeout_seconds How long to wait for feature flag evaluation,
    #   in seconds. Defaults to 3.
    # @option opts [Integer] :max_retries How many times to retry batch uploads after the first send attempt.
    #   Defaults to the transport default. Set to 0 to disable retrying.
    # @option opts [Integer] :feature_flag_request_max_retries How many times to retry a flag request after a
    #   transient network error. Each retry sleeps on the calling thread before retrying, so this adds to
    #   worst-case latency. Defaults to 1. Set to 0 to disable retrying.
    # @option opts [Boolean] :feature_flags_async_load +true+ to fetch feature flag definitions for local
    #   evaluation only on the poller's background thread instead of the calling thread. The constructor
    #   returns without waiting for definitions: the poller fetches immediately on boot and, if that fails,
    #   keeps retrying on its regular polling interval until a load succeeds (with polling disabled, flag reads
    #   retry a failed boot fetch in the background with the backoff described above). Until then local evaluation
    #   treats definitions as absent (check {#feature_flags_loaded?}), so evaluations return nil with
    #   +only_evaluate_locally: true+, or fall back to the remote flags endpoint (which still runs on the
    #   calling thread) without it. Defaults to +false+.
    # @option opts [Proc] :before_send A callback that receives the event hash and should return either a modified
    #   hash to be sent to PostHog or nil to prevent the event from being sent. e.g. `before_send: ->(event) { event }`.
    # @option opts [Boolean] :disable_singleton_warning +true+ to suppress the warning when multiple clients share
    #   the same API key. Use only when you intentionally need multiple clients. Defaults to +false+.
    # @option opts [Boolean] :skip_ssl_verification +true+ to disable SSL certificate verification for requests.
    #   Intended only for local development or custom deployments.
    # @option opts [Boolean] :compress_request Set to +false+ to disable gzip compression for batch uploads.
    # @option opts [Object] :flag_definition_cache_provider An object implementing the {FlagDefinitionCacheProvider}
    #   interface for distributed flag definition caching.
    # @option opts [String, nil] :app_host Your PostHog app host, such as `https://posthog.example.com`, for {#emails}.
    #   Needed only when +:host+ is not PostHog Cloud, such as a reverse proxy, which must not receive the secret key.
    # @option opts [Numeric] :email_request_timeout_seconds How long each {#emails} request may take, in seconds.
    #   Defaults to 15.
    # @option opts [Integer] :email_request_max_retries How many times {#emails} retries a request after a network
    #   error, a rate limit or an unavailable service. Defaults to 2. Set to 0 when a job runner already retries.
    # @option opts [String, nil] :migrated_from The email provider you moved from, such as `resend`. {#emails} sends
    #   it with every request.
    # @option opts [Hash, nil] :super_properties Properties attached to every event this client produces —
    #   `capture`, `capture_exception`, `identify`, `alias`, `group_identify`, and the AI and MCP integrations
    #   that capture through the same path. They apply from initialization, are held for the client's lifetime,
    #   and are never written to disk. A property the caller passes on the call, or one the request context
    #   carries, wins over the configured value for the same key, and so do the properties the SDK stamps
    #   itself (`$lib`, `$lib_version`, `$is_server`). A configured `$process_person_profile` is left off the
    #   identity events (`$identify`, `$create_alias`, `$merge_dangerously`, `$groupidentify`, `$set` and
    #   `$set_once`), because a `false` there would stop them from taking effect. A value that is not a Hash is
    #   ignored with a warning. e.g. `super_properties: { 'environment' => 'production' }`.
    # @option opts [Boolean] :is_server +true+ to stamp captured events with `$is_server => true` so PostHog
    #   attributes them as server-side. Defaults to +true+. Set to +false+ when running posthog-ruby as a
    #   client/CLI so the device OS is attributed normally and `$is_server` is omitted.
    # @option opts [Hash] :error_tracking Error tracking configuration. +:release+ is the release that
    #   `$exception` events report, as one of two forms:
    #   - +{ id: release_id }+, the id that `posthog-cli release resolve` prints.
    #   - +{ name: name, version: version, build: build }+, the `--release-name`, `--release-version`
    #     and optional `--build` that the release was created with. A Git commit SHA can be the version.
    #   The release must already exist in the project, because this option does not create it. Values are
    #   strings, and surrounding whitespace is trimmed. An option that matches neither form is ignored with a
    #   warning. A release that the exception or the request context already sets has precedence over this
    #   option. A +$release_id+ key set to +nil+ also has precedence, so the exception gets no release from
    #   this option. This option has precedence over +POSTHOG_RELEASE_ID+. Other events do not get it.
    #   e.g. `error_tracking: { release: { name: 'my-app', version: ENV.fetch('GIT_SHA') } }`.
    def initialize(opts = {})
      symbolize_keys!(opts)

      opts[:api_key] = normalize_string_option(opts[:api_key])
      opts[:secret_key] = normalize_string_option(opts[:secret_key], blank_as_nil: true)
      opts[:personal_api_key] = normalize_string_option(opts[:personal_api_key], blank_as_nil: true)
      opts[:host] = normalize_host_option(opts[:host])

      if opts[:secret_key].nil? && !opts[:personal_api_key].nil?
        logger.warn(
          'The :personal_api_key option is deprecated; use :secret_key instead. It accepts either a ' \
          'Personal API Key (phx_...) or a Project Secret API Key (phs_...).'
        )
      end
      secret_key = opts[:secret_key] || opts[:personal_api_key]

      @queue = Queue.new
      @queue_mutex = Mutex.new
      @queue_pid = Process.pid
      @api_key = opts[:api_key]
      @disabled = @api_key.nil? || @api_key.empty?
      @max_queue_size = opts[:max_queue_size] || Defaults::Queue::MAX_SIZE
      @lib = opts[:_lib] || 'posthog-ruby'
      @lib_version = (opts[:_lib_version] || PostHog::VERSION).to_s
      @headers = Defaults::Request::HEADERS.merge('User-Agent' => "#{@lib}/#{@lib_version}")
      # Built before the worker, the instance count and the flags poller start, so a bad email option raises
      # before anything runs or sends the secret key.
      @emails = Emails.new(
        secret_key: secret_key,
        host: opts[:host],
        app_host: opts[:app_host],
        timeout: opts[:email_request_timeout_seconds] || Defaults::Emails::REQUEST_TIMEOUT_SECONDS,
        max_retries: opts[:email_request_max_retries] || Defaults::Emails::REQUEST_MAX_RETRIES,
        migrated_from: opts[:migrated_from],
        user_agent: @headers['User-Agent'],
        disabled: @disabled,
        skip_ssl_verification: opts[:skip_ssl_verification] == true
      )
      @worker_mutex = Mutex.new
      @shutdown_mutex = Mutex.new
      @shutdown_condition = ConditionVariable.new
      @shutdown = false
      @shutdown_complete = false
      @shutdown_result = false
      @sync_mode = opts[:sync_mode] == true && !opts[:test_mode] && !@disabled
      @on_error = opts[:on_error] || proc { |status, error| }
      @upload_progress = Concurrent::AtomicReference.new([0, 0].freeze)
      @worker = if opts[:test_mode] || @disabled
                  NoopWorker.new(@queue)
                elsif @sync_mode
                  nil
                else
                  SendWorker.new(@queue, @api_key, opts.merge(headers: @headers, _upload_progress: @upload_progress))
                end
      if @sync_mode
        @transport = Transport.new(
          api_host: opts[:host],
          headers: @headers,
          skip_ssl_verification: opts[:skip_ssl_verification],
          retries: opts.key?(:max_retries) ? opts[:max_retries].to_i + 1 : 3,
          compress_request: opts[:compress_request]
        )
        @sync_lock = Mutex.new
      end
      @worker_thread = nil
      @feature_flags_poller = nil
      @secret_key = secret_key
      @personal_api_key = secret_key
      @flag_definition_cache_provider = opts[:flag_definition_cache_provider]

      if @disabled && !opts[:silence_disabled_client_error]
        logger.error('api_key is missing or empty after trimming whitespace; check your project API key')
      end

      # Warn when multiple clients are created with the same API key (can cause dropped events)
      unless @disabled || opts[:test_mode] || opts[:disable_singleton_warning]
        previous_count = PostHog::Client._increment_instance_count(@api_key)
        @instance_registered = true
        if previous_count >= 1
          logger.warn(
            'Multiple PostHog client instances detected for the same API key. ' \
            'This can cause dropped events and inconsistent behavior. ' \
            'Use a singleton pattern: instantiate once and reuse the client. ' \
            'See https://posthog.com/docs/libraries/ruby'
          )
        end
      end

      # Initialize tracking before the poller can load definitions (including async loads).
      @distinct_id_has_sent_flag_calls_mutex = Mutex.new
      @distinct_id_has_sent_flag_calls = SizeLimitedHash.new(Defaults::MAX_HASH_SIZE) do |hash, key|
        hash[key] = SizeLimitedArray.new(Defaults::MAX_HASH_SIZE)
      end

      unless @disabled
        @feature_flags_poller =
          FeatureFlagsPoller.new(
            if opts.key?(:feature_flags_polling_interval)
              opts[:feature_flags_polling_interval]
            else
              Defaults::FeatureFlags::POLLING_INTERVAL_SECONDS
            end,
            secret_key,
            @api_key,
            opts[:host],
            opts[:feature_flag_request_timeout_seconds] || Defaults::FeatureFlags::FLAG_REQUEST_TIMEOUT_SECONDS,
            opts[:on_error],
            flag_definition_cache_provider: @flag_definition_cache_provider,
            feature_flag_request_max_retries: opts[:feature_flag_request_max_retries],
            async_load: opts[:feature_flags_async_load] == true,
            user_agent: @headers['User-Agent'],
            flag_definitions_update_mutex: @distinct_id_has_sent_flag_calls_mutex,
            on_flag_definitions_updated: -> { @distinct_id_has_sent_flag_calls.clear }
          )
      end

      @before_send = opts[:before_send]
      @super_properties = normalize_super_properties(opts[:super_properties])
      @is_server = opts.fetch(:is_server, true) != false
      release_id = normalize_string_option(ENV.fetch(RELEASE_ID_ENV_VAR, nil), blank_as_nil: true)
      @env_release_properties = ({ '$release_id' => release_id }.freeze if release_id)
      @error_tracking_release_properties = error_tracking_release_properties(opts[:error_tracking])
      @deprecation_emitted_for = Concurrent::Set.new
      Internal::ExitFlush.register(self) if @worker.is_a?(SendWorker)
    end

    # Sends transactional email from email templates made in PostHog or from content your code rendered, and reads
    # the status of each email sent. Needs +:secret_key+, a project secret API key with the
    # `transactional_email:write` scope.
    #
    # @return [PostHog::Emails]
    attr_reader :emails

    # When sync_mode is enabled, waits until any in-flight request completes or
    # timeout is hit.
    #
    # Otherwise, waits until the worker has cleared the queue, uploads repeatedly fail,
    # or timeout is hit.
    # Note: The asynchronous wait polls and can be starved if another thread is
    # actively continuing to enqueue new events.
    #
    # Queued events are also sent automatically when the process exits, for up to
    # 5 seconds. A forked child drops the queue it inherits from its parent, so
    # call flush before +Process.daemon+, or before a fork when the parent then
    # exits with +exit!+.
    #
    # @param timeout [Numeric, nil] Maximum seconds to wait for pending events
    #   to be sent, or +nil+ to wait indefinitely.
    # @return [Boolean] +true+ if all pending events were sent, +false+ if the
    #   timeout elapsed first or an upload failed during this flush.
    def flush(timeout: nil)
      deadline = timeout && (monotonic_time + timeout)
      return synchronized_within?(deadline) {} if @sync_mode # rubocop:disable Lint/EmptyBlock

      if @worker.is_a?(NoopWorker)
        clear
        return true
      end

      @queue_mutex.synchronize { drop_events_inherited_from_parent }
      initial_failures = @upload_progress.value.last
      loop do
        consecutive_failures, failures = @upload_progress.value
        return false if !shutdown? && consecutive_failures >= 2 && failures - initial_failures >= 2
        return @upload_progress.value.last == initial_failures unless events_pending?

        ensure_worker_running
        @worker.request_flush
        remaining = deadline && (deadline - monotonic_time)
        return false if remaining && remaining <= 0

        sleep(remaining ? remaining.clamp(0, 0.1) : 0.1)
      end
    end

    # Clears the queue without waiting.
    #
    # Use only in test mode.
    #
    # @return [void]
    def clear
      @queue_mutex.synchronize { @queue.clear }
    end

    # @!macro common_attrs
    #   @option attrs [String] :message_id Deprecated. Use `:uuid` instead. If `:uuid` is absent or
    #     invalid and `:message_id` is a valid UUID, it is sent as `uuid` for backwards compatibility.
    #     If neither value is valid, the SDK generates a `uuid`. SDK metadata is sent as `$lib` and
    #     `$lib_version` properties.
    #   @option attrs [Time] :timestamp When the event occurred (optional). UTC is preferred;
    #     non-UTC values are converted to the equivalent UTC instant before serialization.
    #   @option attrs [String] :distinct_id The ID for this user in your database

    # Captures an event
    #
    # @param [Hash] attrs
    #
    # @option attrs [String] :event Event name
    # @option attrs [Hash] :properties Event properties (optional)
    # @option attrs [Hash] :groups Group analytics mapping from group type to group key (optional)
    # @option attrs [Boolean, Hash, SendFeatureFlagsOptions] :send_feature_flags
    #   Deprecated. Whether to send feature flags with this event, or configuration for feature flag evaluation
    #   (optional)
    # @option attrs [PostHog::FeatureFlagEvaluations] :flags A snapshot returned by
    #   {#evaluate_flags}. When present, `$feature/<key>` and `$active_feature_flags` are
    #   attached from the snapshot without making an additional /flags request, and this
    #   takes precedence over `:send_feature_flags`.
    # @option attrs [String] :uuid ID that uniquely identifies an event;
    #                             events in PostHog are deduplicated by the
    #                             combination of teamId, timestamp date,
    #                             event name, distinct id, and UUID
    # @note If `:distinct_id` is omitted, request/context distinct_id is used when
    #   available; otherwise a UUID is generated and the event is marked personless
    #   with `$process_person_profile: false`.
    # @return [Boolean] Whether the event was queued or sent.
    # @macro common_attrs
    def capture(attrs)
      return false if @disabled

      symbolize_keys! attrs
      minimal_flag_called_event = attrs.delete(:_minimal_flag_called_event) == true
      # Integrations that ride on a host application's client (e.g. PostHog::MCP)
      # may relabel a single event's `$lib`/`$lib_version` without relabeling the
      # client or its User-Agent.
      lib_override = attrs.delete(:_lib)
      lib_version_override = attrs.delete(:_lib_version)
      enrich_capture_attrs_with_context(attrs)
      attrs[:properties] = with_super_properties(attrs[:properties], event: attrs[:event])

      # Precedence: an explicit `flags` snapshot always wins, regardless of
      # `send_feature_flags`. The snapshot guarantees the event carries the same
      # values the developer branched on with no additional network call.
      if attrs[:flags]
        if attrs[:flags].is_a?(FeatureFlagEvaluations)
          if attrs[:send_feature_flags]
            logger.warn(
              '[FEATURE FLAGS] Both `flags` and `send_feature_flags` were passed to ' \
              'capture(); using `flags` and ignoring `send_feature_flags`.'
            )
          end
          snapshot_props = attrs[:flags]._get_event_properties
          attrs[:properties] = snapshot_props.merge(attrs[:properties] || {})
          attrs.delete(:flags)
          attrs.delete(:send_feature_flags)
        else
          logger.warn(
            '[FEATURE FLAGS] capture(flags:) expects a PostHog::FeatureFlagEvaluations snapshot ' \
            "from `client.evaluate_flags(...)`; got #{attrs[:flags].class}. Ignoring."
          )
          attrs.delete(:flags)
        end
      end

      send_feature_flags_param = attrs[:send_feature_flags]
      if send_feature_flags_param && !@disabled
        _emit_deprecation(
          :capture_send_feature_flags,
          '`send_feature_flags` on `capture` is deprecated and will be removed in a future major ' \
          'version. Pass a `flags` snapshot from `client.evaluate_flags(...)` instead — it ' \
          'avoids a second `/flags` request per capture and guarantees the event carries the ' \
          'exact flag values your code branched on.'
        )
        options = case send_feature_flags_param
                  when true then SendFeatureFlagsOptions.new
                  when Hash then SendFeatureFlagsOptions.from_hash(send_feature_flags_param)
                  when SendFeatureFlagsOptions then send_feature_flags_param
                  end
        feature_variants = options && _capture_feature_variants(attrs[:distinct_id], attrs[:groups], options)
        attrs[:feature_variants] = feature_variants if feature_variants
      end

      attrs[:is_server] = @is_server
      attrs[:lib] = lib_override || @lib
      attrs[:lib_version] = (lib_version_override || @lib_version).to_s
      message = FieldParser.parse_for_capture(attrs)
      # Minimal events are built from the allowlist after full assembly so
      # context properties and parser-added metadata can never leak in.
      if minimal_flag_called_event
        message[:properties] = message[:properties].slice(*MINIMAL_FLAG_CALLED_EVENT_PROPERTIES)
      end
      enqueue(message)
    end

    # Captures an exception as an event
    #
    # @param [Exception, String, Object] exception The exception to capture, a string message, or exception-like object
    # @param [String] distinct_id The ID for the user (optional, defaults to request/context distinct_id
    #   or a generated UUID)
    # @param [Hash] additional_properties Additional properties to include with the exception event (optional)
    # @param flags [PostHog::FeatureFlagEvaluations, nil] A snapshot returned by {#evaluate_flags}.
    #   Forwarded to the inner {#capture} call so the captured `$exception` event carries the
    #   same `$feature/<key>` and `$active_feature_flags` properties as the snapshot.
    # @param mechanism [Hash, nil] How the exception was captured, e.g.
    #   `{ 'type' => 'rails', 'handled' => false }` for automatic integrations.
    #   Defaults to `{ 'type' => 'generic', 'handled' => true }` for manual captures.
    # @return [Boolean, nil] Whether the exception event was queued or sent, or nil if the input could not be parsed.
    def capture_exception(exception, distinct_id = nil, additional_properties = {}, flags: nil, mechanism: nil)
      return false if @disabled || exception_captured?(exception)

      exception_list = ExceptionCapture.build_exception_list(exception, mechanism: mechanism)

      return if exception_list.nil?

      properties = { '$exception_list' => exception_list }.merge(active_trace_properties)
      properties.merge!(additional_properties) if additional_properties && !additional_properties.empty?

      event_data = {
        distinct_id: distinct_id,
        event: '$exception',
        properties: properties,
        timestamp: Time.now
      }
      event_data[:flags] = flags if flags

      capture(event_data).tap do |captured|
        mark_exception_captured(exception) if captured
      end
    end

    # Identifies a user
    #
    # @param [Hash] attrs
    #
    # @option attrs [Hash] :properties User properties (optional)
    # @return [Boolean] Whether the identify event was queued or sent.
    # @macro common_attrs
    def identify(attrs)
      return false if @disabled

      symbolize_keys! attrs
      attrs[:is_server] = @is_server
      attrs[:lib] = @lib
      attrs[:lib_version] = @lib_version
      enqueue(with_event_super_properties(FieldParser.parse_for_identify(attrs)))
    end

    # Identifies a group
    #
    # @param [Hash] attrs
    #
    # @option attrs [String] :group_type Group type
    # @option attrs [String] :group_key Group key
    # @option attrs [Hash] :properties Group properties (optional)
    # @option attrs [String] :distinct_id Distinct ID (optional)
    # @return [Boolean] Whether the group identify event was queued or sent.
    # @macro common_attrs
    def group_identify(attrs)
      return false if @disabled

      symbolize_keys! attrs
      attrs[:is_server] = @is_server
      attrs[:lib] = @lib
      attrs[:lib_version] = @lib_version
      enqueue(with_event_super_properties(FieldParser.parse_for_group_identify(attrs)))
    end

    # Aliases a user from one id to another
    #
    # @param [Hash] attrs
    #
    # @option attrs [String] :alias The alias to give the distinct id
    # @return [Boolean] Whether the alias event was queued or sent.
    # @macro common_attrs
    def alias(attrs)
      return false if @disabled

      symbolize_keys! attrs
      attrs[:is_server] = @is_server
      attrs[:lib] = @lib
      attrs[:lib_version] = @lib_version
      enqueue(with_event_super_properties(FieldParser.parse_for_alias(attrs)))
    end

    # @return [Hash] Pops the last message from the queue. Intended for test mode.
    def dequeue_last_message
      @queue.pop
    end

    # @return [Integer] Number of messages in the queue. Intended for test mode.
    def queued_messages
      @queue.length
    end

    # @deprecated Use {#evaluate_flags} and {FeatureFlagEvaluations#enabled?} instead.
    # @param flag_key [String, Symbol] The unique key of the feature flag.
    # @param distinct_id [String] The distinct id of the user.
    # @param groups [Hash] Group analytics mapping from group type to group key.
    # @param person_properties [Hash] Properties to use when evaluating the user locally or remotely.
    # @param group_properties [Hash] Properties to use when evaluating groups locally or remotely.
    # @param only_evaluate_locally [Boolean] Skip the remote /flags call.
    # @param person_property_keys_known_absent [Array<String, Symbol>, Set<String, Symbol>, nil] Person property
    #   keys known to be absent. See {#evaluate_flags}.
    # @param group_property_keys_known_absent [Hash{String, Symbol => Array<String, Symbol>, Set<String, Symbol>}, nil]
    #   Group property keys known to be absent, by group type. See {#evaluate_flags}.
    # @param send_feature_flag_events [Boolean] Whether to capture `$feature_flag_called` for this access.
    # @param device_id [String, nil] Device id for flags that bucket on device id. Defaults to the `$device_id`
    #   person property. An explicit device id is sent to /flags.
    # @return [Boolean, nil] Whether the flag is enabled, or nil when the flag could not be evaluated.
    # TODO: In future version, rename to `feature_flag_enabled?`
    def is_feature_enabled( # rubocop:disable Naming/PredicatePrefix
      flag_key,
      distinct_id,
      groups: {},
      person_properties: {},
      group_properties: {},
      only_evaluate_locally: false,
      send_feature_flag_events: true,
      device_id: nil,
      person_property_keys_known_absent: nil,
      group_property_keys_known_absent: nil
    )
      _emit_deprecation(
        :is_feature_enabled,
        '`is_feature_enabled` is deprecated and will be removed in a future major version. ' \
        'Use `client.evaluate_flags(distinct_id, ...)` and call `flags.enabled?(key)` instead — ' \
        'this consolidates flag evaluation into a single `/flags` request per incoming request.'
      )
      # Bypass the public `get_feature_flag` so the user only sees a single deprecation
      # warning per call, not a cascade.
      result = _get_feature_flag_result(
        flag_key, distinct_id,
        groups: groups, person_properties: person_properties, group_properties: group_properties,
        only_evaluate_locally: only_evaluate_locally, send_feature_flag_events: send_feature_flag_events,
        device_id: device_id,
        person_property_keys_known_absent: person_property_keys_known_absent,
        group_property_keys_known_absent: group_property_keys_known_absent
      )
      response = result&.value
      return nil if response.nil?

      !!response
    end

    # @param flag_key [String, Symbol] The unique flag key of the remote config feature flag.
    # @return [Hash] The parsed remote config payload response.
    def get_remote_config_payload(flag_key)
      return nil if @disabled

      @feature_flags_poller.get_remote_config_payload(flag_key.to_s)
    end

    # Returns whether the given feature flag is enabled for the given user or not
    #
    # @param [String, Symbol] key The key of the feature flag
    # @param [String] distinct_id The distinct id of the user
    # @param [Hash] groups
    # @param [Hash] person_properties key-value pairs of properties to associate with the user.
    # @param [Hash] group_properties
    # @param only_evaluate_locally [Boolean] Skip the remote /flags call.
    # @param person_property_keys_known_absent [Array<String, Symbol>, Set<String, Symbol>, nil] Person property
    #   keys known to be absent. See {#evaluate_flags}.
    # @param group_property_keys_known_absent [Hash{String, Symbol => Array<String, Symbol>, Set<String, Symbol>}, nil]
    #   Group property keys known to be absent, by group type. See {#evaluate_flags}.
    # @param send_feature_flag_events [Boolean] Whether to capture `$feature_flag_called` for this access.
    # @param device_id [String, nil] Device id for flags that bucket on device id. Defaults to the `$device_id`
    #   person property. An explicit device id is sent to /flags.
    #
    # @return [String, Boolean, nil] The value of the feature flag
    #
    # The provided properties are used to calculate feature flags locally, if possible.
    #
    # `groups` are a mapping from group type to group key. So, if you have a group type of "organization"
    # and a group key of "5",
    # you would pass groups={"organization": "5"}.
    # `group_properties` take the format: { group_type_name: { group_properties } }
    # So, for example, if you have the group type "organization" and the group key "5", with the properties name,
    # and employee count, you'll send these as:
    # ```ruby
    #     group_properties: {"organization": {"name": "PostHog", "employees": 11}}
    # ```
    # @deprecated Use {#evaluate_flags} and {FeatureFlagEvaluations#get_flag} instead.
    def get_feature_flag(
      key,
      distinct_id,
      groups: {},
      person_properties: {},
      group_properties: {},
      only_evaluate_locally: false,
      send_feature_flag_events: true,
      device_id: nil,
      person_property_keys_known_absent: nil,
      group_property_keys_known_absent: nil
    )
      _emit_deprecation(
        :get_feature_flag,
        '`get_feature_flag` is deprecated and will be removed in a future major version. ' \
        'Use `client.evaluate_flags(distinct_id, ...)` and call `flags.get_flag(key)` instead — ' \
        'this consolidates flag evaluation into a single `/flags` request per incoming request.'
      )
      # Bypass the public `get_feature_flag_result` so the user only sees one deprecation warning.
      result = _get_feature_flag_result(
        key, distinct_id,
        groups: groups, person_properties: person_properties, group_properties: group_properties,
        only_evaluate_locally: only_evaluate_locally, send_feature_flag_events: send_feature_flag_events,
        device_id: device_id,
        person_property_keys_known_absent: person_property_keys_known_absent,
        group_property_keys_known_absent: group_property_keys_known_absent
      )
      result&.value
    end

    # @deprecated Use {#evaluate_flags} and {FeatureFlagEvaluations#get_flag} /
    #   {FeatureFlagEvaluations#get_flag_payload} instead.
    # @param key [String, Symbol] The unique key of the feature flag.
    # @param distinct_id [String] The distinct id of the user.
    # @param groups [Hash] Group analytics mapping from group type to group key.
    # @param person_properties [Hash] Properties to use when evaluating the user locally or remotely.
    # @param group_properties [Hash] Properties to use when evaluating groups locally or remotely.
    # @param only_evaluate_locally [Boolean] Skip the remote /flags call.
    # @param person_property_keys_known_absent [Array<String, Symbol>, Set<String, Symbol>, nil] Person property
    #   keys known to be absent. See {#evaluate_flags}.
    # @param group_property_keys_known_absent [Hash{String, Symbol => Array<String, Symbol>, Set<String, Symbol>}, nil]
    #   Group property keys known to be absent, by group type. See {#evaluate_flags}.
    # @param send_feature_flag_events [Boolean] Whether to capture `$feature_flag_called` for this access.
    # @param device_id [String, nil] Device id for flags that bucket on device id. Defaults to the `$device_id`
    #   person property. An explicit device id is sent to /flags.
    # @return [PostHog::FeatureFlagResult, nil]
    def get_feature_flag_result(
      key,
      distinct_id,
      groups: {},
      person_properties: {},
      group_properties: {},
      only_evaluate_locally: false,
      send_feature_flag_events: true,
      device_id: nil,
      person_property_keys_known_absent: nil,
      group_property_keys_known_absent: nil
    )
      _emit_deprecation(
        :get_feature_flag_result,
        '`get_feature_flag_result` is deprecated and will be removed in a future major version. ' \
        'Use `client.evaluate_flags(distinct_id, ...)` and call `flags.get_flag(key)` / ' \
        '`flags.get_flag_payload(key)` instead — this consolidates flag evaluation into a single ' \
        '`/flags` request per incoming request.'
      )
      return nil if @disabled

      _get_feature_flag_result(
        key, distinct_id,
        groups: groups, person_properties: person_properties, group_properties: group_properties,
        only_evaluate_locally: only_evaluate_locally, send_feature_flag_events: send_feature_flag_events,
        device_id: device_id,
        person_property_keys_known_absent: person_property_keys_known_absent,
        group_property_keys_known_absent: group_property_keys_known_absent
      )
    end

    # Evaluate feature flags for a distinct id and return a snapshot.
    #
    # The returned {PostHog::FeatureFlagEvaluations} can be queried with
    # `is_enabled` / `get_flag` / `get_flag_payload`, narrowed with
    # `only_accessed` / `only`, and passed to {#capture} via the `flags:` option
    # to attach `$feature/<key>` and `$active_feature_flags` without an extra
    # /flags request.
    #
    # @param [String] distinct_id The distinct id of the user
    # @param [Hash] groups
    # @param [Hash] person_properties key-value pairs of properties to associate with the user
    # @param [Hash] group_properties
    # @param [Boolean] only_evaluate_locally Skip the remote /flags call entirely. Flags that local evaluation
    #   cannot resolve are left out of the snapshot and listed in {FeatureFlagEvaluations#unresolved_flags}.
    # @param [Boolean, nil] disable_geoip When true, disables GeoIP lookup for remote evaluation and stamps captured
    #   access events.
    # @param [Array<String, Symbol>, nil] flag_keys When set, scopes evaluation to only these flag keys.
    #   An empty array returns an empty snapshot without evaluating flags; +nil+ evaluates all flags.
    #   Distinct from {FeatureFlagEvaluations#only}, which filters the already-fetched snapshot in memory.
    # @param device_id [String, nil] Device id for flags that bucket on device id. Defaults to the `$device_id`
    #   person property. An explicit device id is sent to /flags.
    # @param [Array<String, Symbol>, Set<String, Symbol>, nil] person_property_keys_known_absent Person property keys
    #   the caller knows are absent for this evaluation. A listed key is absent even when +person_properties+
    #   has a value for it, so local evaluation resolves it definitively: +is_not_set+ and the negated operators
    #   (+is_not+, +not_icontains+, +not_starts_with+, +not_ends_with+, +not_regex+) match, and every other
    #   operator the SDK evaluates locally doesn't. An operator it can't evaluate locally, or a filter without a
    #   condition value on an operator that needs one, still falls back to +/flags+. Keys starting with
    #   +__posthog_person_metadata__+ are ignored. Sent to +/flags+ on remote evaluation. At most 1000 keys,
    #   counting duplicates; a longer list raises +ArgumentError+ and is never truncated.
    # @param [Hash{String, Symbol => Array<String, Symbol>, Set<String, Symbol>}, nil] group_property_keys_known_absent
    #   Group property keys known to be absent, by group type name. Each group type's keys apply only to that
    #   group type and follow the same rules and 1000-key limit as +person_property_keys_known_absent+.
    # @return [PostHog::FeatureFlagEvaluations]
    def evaluate_flags(
      distinct_id,
      groups: {},
      person_properties: {},
      group_properties: {},
      only_evaluate_locally: false,
      disable_geoip: nil,
      flag_keys: nil,
      device_id: nil,
      person_property_keys_known_absent: nil,
      group_property_keys_known_absent: nil
    )
      host = _feature_flag_evaluations_host

      if distinct_id.nil? || distinct_id.to_s.empty?
        return FeatureFlagEvaluations.new(host: host, distinct_id: '', flags: {})
      end

      return FeatureFlagEvaluations.new(host: host, distinct_id: distinct_id, flags: {}, groups: groups) if @disabled

      known_absent = KnownAbsentPropertyKeys.build(person_property_keys_known_absent,
                                                   group_property_keys_known_absent)

      if flag_keys && flag_keys.empty?
        return FeatureFlagEvaluations.new(
          host: host, distinct_id: distinct_id, flags: {}, groups: groups, disable_geoip: disable_geoip
        )
      end

      groups, person_properties, group_properties = add_local_person_and_group_properties(
        groups, person_properties, group_properties
      )

      records = {}
      locally_evaluated_keys = Set.new
      unresolved_flags = {}
      flag_keys_set = flag_keys&.to_set(&:to_s)

      @feature_flags_poller.load_feature_flags
      definition_snapshot = @feature_flags_poller._evaluation_snapshot
      poller_flags_by_key = definition_snapshot[:flags_by_key] || {}

      poller_flags_by_key.each do |key, definition|
        next if flag_keys_set && !flag_keys_set.include?(key.to_s)

        begin
          match = @feature_flags_poller.send(
            :_compute_flag_locally,
            definition, distinct_id, groups, person_properties, group_properties,
            snapshot: definition_snapshot, known_absent: known_absent, device_id: device_id
          )
        rescue PostHog::RequiresServerEvaluation, PostHog::InconclusiveMatchError => e
          unresolved_flags[key.to_s] = e.reason
          next
        rescue StandardError
          next
        end

        next if match.nil?

        records[key.to_s] = FeatureFlagEvaluations::EvaluatedFlagRecord.new(
          key: key.to_s,
          enabled: match.is_a?(String) || (match ? true : false),
          variant: match.is_a?(String) ? match : nil,
          payload: FeatureFlagResult.parse_payload(
            @feature_flags_poller.send(:_compute_flag_payload_locally, key, match, snapshot: definition_snapshot)
          ),
          id: definition[:id],
          version: nil,
          reason: FeatureFlagEvaluations::EVALUATED_LOCALLY_REASON,
          locally_evaluated: true,
          has_experiment: definition[:has_experiment]
        )
        locally_evaluated_keys << key.to_s
      end

      request_id = nil
      evaluated_at = nil
      errors_while_computing = false
      quota_limited = false
      # Server-controlled gate for minimal `$feature_flag_called` events. When
      # the snapshot uses a remote /flags response, the response's top-level
      # `minimalFlagCalledEvents` field governs; a local-only snapshot reads
      # the gate polled with the flag definitions.
      minimal_flag_called_events = definition_snapshot[:minimal_flag_called_events]

      # Skip the remote `/flags` round-trip when the caller scoped the request
      # to a fixed set of `flag_keys` and we've already resolved every one of
      # them locally. Without `flag_keys` set, we can't know whether the server
      # has flags we don't have definitions for, so we still hit `/flags`.
      all_requested_flags_resolved_locally = flag_keys_set && (flag_keys_set - locally_evaluated_keys).empty?

      if !only_evaluate_locally && !all_requested_flags_resolved_locally
        # The gate is team-level, so the /flags response gate supersedes the
        # poller gate for mixed snapshots — both signals come from the same
        # server and agree in steady state. When the response omits the gate,
        # the whole snapshot fails safe to full events.
        minimal_flag_called_events = false
        begin
          flags_response = @feature_flags_poller.get_flags(
            distinct_id, groups, person_properties, group_properties, flag_keys, disable_geoip,
            known_absent: known_absent, device_id: device_id
          )
          minimal_flag_called_events = flags_response[:minimalFlagCalledEvents] == true
          request_id = flags_response[:requestId]
          evaluated_at = flags_response[:evaluatedAt]
          errors_while_computing = flags_response[:errorsWhileComputingFlags] == true
          quota_limited = (flags_response[:quotaLimited] || []).include?('feature_flags')
          remote_flags = flags_response[:flags] || {}
          remote_flags.each do |key, ff|
            key_str = key.to_s
            next if locally_evaluated_keys.include?(key_str)

            metadata = ff.metadata
            reason = ff.reason
            enabled = ff.enabled ? true : false
            # nil marks no evaluated value; retain the record only for failure diagnostics.
            enabled = nil if ff.failed == true
            records[key_str] = FeatureFlagEvaluations::EvaluatedFlagRecord.new(
              key: key_str,
              enabled: enabled,
              variant: ff.failed == true ? nil : ff.variant,
              payload: ff.failed == true ? nil : FeatureFlagResult.parse_payload(ff.payload),
              id: metadata&.id,
              version: metadata&.version,
              reason: reason ? (reason.description || reason.code) : nil,
              locally_evaluated: false,
              has_experiment: metadata&.has_experiment
            )
          end
        rescue StandardError => e
          @on_error&.call(-1, "Error evaluating flags remotely: #{e}")
        end
      end

      FeatureFlagEvaluations.new(
        host: host,
        distinct_id: distinct_id,
        flags: records,
        groups: groups,
        disable_geoip: disable_geoip,
        request_id: request_id,
        evaluated_at: evaluated_at,
        flag_definitions_loaded_at: @feature_flags_poller.flag_definitions_loaded_at,
        errors_while_computing: errors_while_computing,
        quota_limited: quota_limited,
        minimal_flag_called_events: minimal_flag_called_events,
        unresolved_flags: unresolved_flags.reject { |key, _reason| records.key?(key) && !records[key].enabled.nil? }
      )
    end

    # Returns all flags for a given user
    #
    # @param [String] distinct_id The distinct id of the user
    # @param [Hash] groups
    # @param [Hash] person_properties key-value pairs of properties to associate with the user.
    # @param [Hash] group_properties
    # @param only_evaluate_locally [Boolean] Skip the remote /flags call.
    # @param device_id [String, nil] Device id for flags that bucket on device id. Defaults to the `$device_id`
    #   person property. An explicit device id is sent to /flags.
    # @param person_property_keys_known_absent [Array<String, Symbol>, Set<String, Symbol>, nil] Person property
    #   keys known to be absent. See {#evaluate_flags}.
    # @param group_property_keys_known_absent [Hash{String, Symbol => Array<String, Symbol>, Set<String, Symbol>}, nil]
    #   Group property keys known to be absent, by group type. See {#evaluate_flags}.
    #
    # @return [Hash] String (not symbol) key value pairs of flag and their values
    def get_all_flags(
      distinct_id,
      groups: {},
      person_properties: {},
      group_properties: {},
      only_evaluate_locally: false,
      device_id: nil,
      person_property_keys_known_absent: nil,
      group_property_keys_known_absent: nil
    )
      return {} if @disabled

      known_absent = KnownAbsentPropertyKeys.build(person_property_keys_known_absent,
                                                   group_property_keys_known_absent)
      groups, person_properties, group_properties = add_local_person_and_group_properties(
        groups, person_properties, group_properties
      )
      @feature_flags_poller.get_all_flags(distinct_id, groups, person_properties, group_properties,
                                          only_evaluate_locally, known_absent: known_absent, device_id: device_id)
    end

    # Returns payload for a given feature flag
    #
    # @deprecated Use {#get_feature_flag_result} instead, which returns both the flag value and payload
    #   and properly raises the $feature_flag_called event.
    #
    # @param [String, Symbol] key The key of the feature flag
    # @param [String] distinct_id The distinct id of the user
    # @param match_value [String, Boolean, nil] The value of the feature flag to be matched
    # @param groups [Hash]
    # @param person_properties [Hash] key-value pairs of properties to associate with the user.
    # @param group_properties [Hash]
    # @param only_evaluate_locally [Boolean]
    # @param device_id [String, nil] Device id for flags that bucket on device id. Defaults to the `$device_id`
    #   person property. An explicit device id is sent to /flags.
    # @param person_property_keys_known_absent [Array<String, Symbol>, Set<String, Symbol>, nil] Person property
    #   keys known to be absent. See {#evaluate_flags}.
    # @param group_property_keys_known_absent [Hash{String, Symbol => Array<String, Symbol>, Set<String, Symbol>}, nil]
    #   Group property keys known to be absent, by group type. See {#evaluate_flags}.
    # @return [Object, nil] The parsed payload for the matched flag value.
    #
    # @deprecated Use {#evaluate_flags} and {FeatureFlagEvaluations#get_flag_payload} instead.
    def get_feature_flag_payload(
      key,
      distinct_id,
      match_value: nil,
      groups: {},
      person_properties: {},
      group_properties: {},
      only_evaluate_locally: false,
      device_id: nil,
      person_property_keys_known_absent: nil,
      group_property_keys_known_absent: nil
    )
      _emit_deprecation(
        :get_feature_flag_payload,
        '`get_feature_flag_payload` is deprecated and will be removed in a future major version. ' \
        'Use `client.evaluate_flags(distinct_id, ...)` and call `flags.get_flag_payload(key)` ' \
        'instead — this consolidates flag evaluation into a single `/flags` request per ' \
        'incoming request.'
      )
      return nil if @disabled

      key = key.to_s
      known_absent = KnownAbsentPropertyKeys.build(person_property_keys_known_absent,
                                                   group_property_keys_known_absent)
      groups, person_properties, group_properties = add_local_person_and_group_properties(
        groups, person_properties, group_properties
      )
      @feature_flags_poller.get_feature_flag_payload(key, distinct_id, match_value, groups, person_properties,
                                                     group_properties, only_evaluate_locally,
                                                     known_absent: known_absent, device_id: device_id)
    end

    # Returns all flags and payloads for a given user
    #
    # @return [Hash] A hash with the following keys:
    #   featureFlags: A hash of feature flags
    #   featureFlagPayloads: A hash of feature flag payloads
    #
    # @param [String] distinct_id The distinct id of the user
    # @param groups [Hash]
    # @param person_properties [Hash] key-value pairs of properties to associate with the user.
    # @param group_properties [Hash]
    # @param only_evaluate_locally [Boolean] Skip the remote /flags call.
    # @param device_id [String, nil] Device id for flags that bucket on device id. Defaults to the `$device_id`
    #   person property. An explicit device id is sent to /flags.
    # @param person_property_keys_known_absent [Array<String, Symbol>, Set<String, Symbol>, nil] Person property
    #   keys known to be absent. See {#evaluate_flags}.
    # @param group_property_keys_known_absent [Hash{String, Symbol => Array<String, Symbol>, Set<String, Symbol>}, nil]
    #   Group property keys known to be absent, by group type. See {#evaluate_flags}.
    #
    def get_all_flags_and_payloads(
      distinct_id,
      groups: {},
      person_properties: {},
      group_properties: {},
      only_evaluate_locally: false,
      device_id: nil,
      person_property_keys_known_absent: nil,
      group_property_keys_known_absent: nil
    )
      return { featureFlags: {}, featureFlagPayloads: {} } if @disabled

      known_absent = KnownAbsentPropertyKeys.build(person_property_keys_known_absent,
                                                   group_property_keys_known_absent)
      groups, person_properties, group_properties = add_local_person_and_group_properties(
        groups, person_properties, group_properties
      )
      response = @feature_flags_poller.get_all_flags_and_payloads(
        distinct_id, groups, person_properties, group_properties, only_evaluate_locally,
        known_absent: known_absent, device_id: device_id
      )

      # Remove internal information
      response.delete(:requestId)
      response.delete(:evaluatedAt)
      response.delete(:flagDetails)
      response.delete(:minimalFlagCalledEvents)
      response
    end

    # Reload locally cached feature flag definitions synchronously on the
    # calling thread.
    #
    # @return [void]
    def reload_feature_flags
      return if @disabled

      unless @secret_key || @flag_definition_cache_provider
        logger.error(
          'You need to specify a secret_key or flag_definition_cache_provider to locally evaluate feature flags'
        )
        return
      end
      @feature_flags_poller.load_feature_flags(true)
    end

    # Whether feature flag definitions for local evaluation are currently loaded.
    # False until the first successful load, and false again if a quota-limited
    # (402) response discards the definitions.
    #
    # @return [Boolean]
    def feature_flags_loaded?
      return false if @disabled

      @feature_flags_poller.definitions_loaded?
    end

    # Whether the client will actually send events. It is disabled when the
    # api_key is missing or blank, in which case every capture call no-ops.
    #
    # @return [Boolean]
    def enabled?
      !@disabled
    end

    # Flush pending events and stop background resources.
    #
    # When sync_mode is not set, this method calls the flush method; see flush
    # method documentation for timeout semantics. Unlike flush, this method
    # stops the worker. So any events still queued after the timeout will not be
    # sent. It waits for worker and transport cleanup until the timeout, or up
    # to one second without a timeout. Cleanup may continue after it returns.
    #
    # When sync_mode is set and the timeout elapses while a request is in
    # flight, the connection is closed once that request completes.
    #
    # A flag definition cache provider's +shutdown+ runs alongside event and
    # email delivery within the same timeout.
    #
    # Queued events are sent automatically for up to 5 seconds at process exit.
    # Call shutdown yourself to wait longer.
    #
    # @param timeout [Numeric, nil] Maximum seconds to wait for pending events
    #   to be sent, or +nil+ to wait indefinitely.
    # @return [Boolean] +true+ if all pending events were sent, +false+ if the
    #   timeout elapsed first or an upload failed during this flush.
    def shutdown(timeout: nil)
      deadline = timeout && (monotonic_time + timeout)
      shutdown_result = @shutdown_mutex.synchronize do
        if @shutdown
          until @shutdown_complete
            # Avoid deadlocking when an in-flight send's on_error callback
            # re-enters shutdown while the original caller is waiting for it.
            break if Thread.current == @worker_thread || (@sync_mode && @sync_lock.owned?)

            remaining = deadline && (deadline - monotonic_time)
            break if remaining && remaining <= 0

            @shutdown_condition.wait(@shutdown_mutex, remaining)
          end
          @shutdown_complete ? @shutdown_result : false
        else
          @shutdown = true
          nil
        end
      end
      return shutdown_result unless shutdown_result.nil?

      flushed = false
      begin
        PostHog::Client._decrement_instance_count(@api_key) if @instance_registered
        # Runs alongside event and email delivery, so a hung cache backend cannot starve them.
        provider_shutdown = @feature_flags_poller&.start_poller_shutdown
        flushed =
          if @sync_mode
            # Waiting for @sync_lock lets any in-flight sync send finish before
            # the connection is closed.
            closed = synchronized_within?(deadline) { @transport&.shutdown }
            Thread.new { @sync_lock.synchronize { @transport&.shutdown } } unless closed
            closed
          else
            drained = flush(timeout: deadline && [deadline - monotonic_time, 0].max)
            @worker&.shutdown
            @worker_thread&.join(deadline ? (deadline - monotonic_time).clamp(0, 1) : 1)
            drained
          end
        @distinct_id_has_sent_flag_calls_mutex.synchronize do
          @distinct_id_has_sent_flag_calls.clear
        end
        emails_settled = @emails.close(timeout: deadline && [deadline - monotonic_time, 0].max)
        provider_shutdown&.join(deadline && [deadline - monotonic_time, 0].max)
        flushed &&= emails_settled
      ensure
        @shutdown_mutex.synchronize do
          @shutdown_result = flushed
          @shutdown_complete = true
          @shutdown_condition.broadcast
        end
      end
    end

    # After the first, an exit flush starts only when a batch was delivered after the last exit flush started or
    # stopped.
    #
    # @api private
    def _start_exit_flush?
      return false if shutdown? || !worker_running?

      # Read before events_pending?, which a batch leaves only once it is counted as delivered.
      delivered = @worker.delivered_batches
      @queue_mutex.synchronize { drop_events_inherited_from_parent }
      return false if !events_pending? || delivered == @delivered_at_last_exit_flush

      @delivered_at_last_exit_flush = delivered
      @failures_before_exit_flush = @upload_progress.value.last
      @worker.request_flush
      true
    end

    # Like #flush, an exit flush stops after two failed uploads in a row, even when on_error captures more events.
    #
    # @api private
    def _exit_flush_settled?
      return true if shutdown?

      consecutive_failures, failures = @upload_progress.value
      if consecutive_failures >= 2 && failures - @failures_before_exit_flush >= 2
        @delivered_at_last_exit_flush = @worker.delivered_batches
        warn_exit_flush_gave_up
        return true
      end
      return true unless events_pending?

      # The worker drops a flush request when an upload fails or its queue runs empty, so a queued event would
      # otherwise wait for a full batch.
      ensure_worker_running
      @worker.request_flush
      false
    end

    private

    def warn_exit_flush_gave_up
      logger.warn("Exit flush stopped after uploads kept failing; #{@queue.length} events stay queued")
    rescue StandardError
      nil
    end

    def active_trace_properties
      return {} unless defined?(::OpenTelemetry::Trace)

      context = ::OpenTelemetry::Trace.current_span.context
      return {} unless context.valid?

      trace_id = context.hex_trace_id
      span_id = context.hex_span_id
      return {} unless trace_id.match?(/\A[0-9a-f]{32}\z/) && trace_id != '0' * 32
      return {} unless span_id.match?(/\A[0-9a-f]{16}\z/) && span_id != '0' * 16

      context_properties = Internal::Context.current&.properties
      { '$trace_id' => trace_id, '$span_id' => span_id }.reject do |key, _|
        property_key?(context_properties, key)
      end
    rescue StandardError, LoadError
      {}
    end

    def exception_captured?(exception)
      exception.is_a?(Exception) && exception.instance_variable_get(CAPTURED_EXCEPTION_IVAR).equal?(exception)
    rescue StandardError
      false
    end

    # Rails can unwrap template errors, so mark the causes included in the event too.
    def mark_exception_captured(exception)
      ExceptionCapture::MAX_CHAINED_EXCEPTIONS.times do
        break unless exception.is_a?(Exception)
        break if exception_captured?(exception)

        exception.instance_variable_set(CAPTURED_EXCEPTION_IVAR, exception) unless exception.frozen?
        exception = exception.cause
      end
    rescue StandardError
      nil
    end

    def enrich_capture_attrs_with_context(attrs)
      context = Internal::Context.current
      explicit_properties = attrs[:properties]
      properties_are_hash = explicit_properties.nil? || explicit_properties.is_a?(Hash)
      context_properties = context&.properties || {}
      if properties_are_hash
        attrs[:properties] = Internal::Context.merge_properties(context_properties, explicit_properties || {})
      end

      return if present_id?(attrs[:distinct_id])

      if present_id?(context&.distinct_id)
        attrs[:distinct_id] = context.distinct_id
        return
      end

      attrs[:distinct_id] = SecureRandom.uuid
      return unless properties_are_hash
      return if property_key?(explicit_properties, PROCESS_PERSON_PROFILE_PROPERTY)
      # A configured super property stands for the same reason a caller's does: it is a choice the app made.
      return if property_key?(@super_properties, PROCESS_PERSON_PROFILE_PROPERTY)

      attrs[:properties][PROCESS_PERSON_PROFILE_PROPERTY] = false
    end

    def present_id?(value)
      !(value.nil? || (value.is_a?(String) && value.empty?))
    end

    def property_key?(properties, key)
      return false unless properties.is_a?(Hash)

      properties.key?(key) || properties.key?(key.to_sym)
    end

    # Shared by the legacy single-flag path ({#get_feature_flag_result}) and the
    # snapshot's access-recording. Owns dedup-key construction, the
    # per-distinct_id sent-flags cache, and the `$feature_flag_called` capture call.
    # Group context is included in the dedup key so group-scoped flags fire a
    # separate event for each group a user is evaluated under.
    def _capture_feature_flag_called_if_needed(
      distinct_id: nil, key: nil, response: nil, properties: nil,
      groups: nil, disable_geoip: nil, minimal: false
    )
      response_repr = response.nil? ? '::null::' : response
      groups_repr =
        if groups && !groups.empty?
          # Canonicalize so two equal hashes with keys inserted in a different
          # order produce the same dedup key.
          "_#{groups.sort.to_json}"
        else
          ''
        end
      reported_key = "#{key}_#{response_repr}#{groups_repr}"
      should_capture = @distinct_id_has_sent_flag_calls_mutex.synchronize do
        sent_keys = @distinct_id_has_sent_flag_calls[distinct_id]
        if sent_keys.include?(reported_key)
          false
        else
          sent_keys << reported_key
          true
        end
      end
      return unless should_capture

      msg = {
        distinct_id: distinct_id,
        event: '$feature_flag_called',
        properties: properties
      }
      msg[:groups] = groups if groups
      msg[:disable_geoip] = disable_geoip unless disable_geoip.nil?
      msg[:_minimal_flag_called_event] = true if minimal

      capture(msg)
    end

    def _feature_flag_evaluations_host
      @feature_flag_evaluations_host ||= FeatureFlagEvaluations::Host.new(
        capture_flag_called_event_if_needed: method(:_capture_feature_flag_called_if_needed),
        log_warning: ->(message) { logger.warn(message) }
      )
    end

    # Implementation of {#get_feature_flag_result}, called by both the public
    # method and the legacy `is_feature_enabled` / `get_feature_flag` paths so
    # a single user-level call emits exactly one deprecation warning.
    def _get_feature_flag_result(
      key,
      distinct_id,
      groups: {},
      person_properties: {},
      group_properties: {},
      only_evaluate_locally: false,
      send_feature_flag_events: true,
      device_id: nil,
      person_property_keys_known_absent: nil,
      group_property_keys_known_absent: nil
    )
      return nil if @disabled

      key = key.to_s
      known_absent = KnownAbsentPropertyKeys.build(person_property_keys_known_absent,
                                                   group_property_keys_known_absent)
      groups, person_properties, group_properties = add_local_person_and_group_properties(
        groups, person_properties, group_properties
      )
      feature_flag_response, flag_was_locally_evaluated, request_id, evaluated_at, feature_flag_error, payload,
        has_experiment, minimal_flag_called_events =
        @feature_flags_poller.get_feature_flag(
          key, distinct_id, groups, person_properties, group_properties, only_evaluate_locally,
          known_absent: known_absent, device_id: device_id
        )
      if send_feature_flag_events
        properties = {
          '$feature_flag' => key,
          '$feature_flag_response' => feature_flag_response,
          'locally_evaluated' => flag_was_locally_evaluated
        }
        properties['$feature_flag_has_experiment'] = has_experiment unless has_experiment.nil?
        properties['$feature_flag_request_id'] = request_id if request_id
        properties['$feature_flag_evaluated_at'] = evaluated_at if evaluated_at
        properties['$feature_flag_error'] = feature_flag_error if feature_flag_error

        # Emit a minimal event only when the server gate is on and the flag is
        # known to have no linked experiment. Any missing signal fails safe to
        # the full event.
        minimal = minimal_flag_called_events == true && has_experiment == false
        _capture_feature_flag_called_if_needed(
          distinct_id: distinct_id, key: key, response: feature_flag_response,
          properties: properties, groups: groups, minimal: minimal
        )
      end

      FeatureFlagResult.from_value_and_payload(key, feature_flag_response, payload)
    end

    # Emits a deprecation warning at most once per `(method_name, process)` pair.
    # Ruby's `Kernel.warn(..., category: :deprecated)` is suppressed by default
    # since 2.7.2; we emit without the category so messages reach users on a
    # default Ruby setup. Standard logger configuration / `$VERBOSE = nil` / IO
    # redirection still silences as expected.
    def _emit_deprecation(method_name, message)
      return unless @deprecation_emitted_for.add?(method_name)

      Kernel.warn("[posthog-ruby] DEPRECATION: #{message}", uplevel: 2)
    end

    # before_send should run immediately before the event is sent to the queue.
    # @param [Object] action The event to be sent to PostHog
    # @return [null, Object, nil] The processed event or nil if the event should not be sent
    def process_before_send(action)
      return action if action.nil? || action.empty?
      return action unless @before_send

      begin
        processed_action = @before_send.call(action)

        if processed_action.nil?
          logger.warn("Event #{action[:event]} was rejected in beforeSend function")
        elsif processed_action.empty?
          logger.warn("Event #{action[:event]} has no properties after beforeSend function, this is likely an error")
        end

        processed_action
      rescue StandardError => e
        logger.error("Error in beforeSend function - dropping event: #{e.message}")
        nil
      end
    end

    # private: Enqueues the action.
    #
    # returns Boolean of whether the item was added to the queue.
    def enqueue(action)
      return false if @disabled || shutdown?

      # Every event type passes through here, and before_send still sees the release.
      action = add_release(action)
      action = process_before_send(action)
      return false if action.nil? || action.empty?

      return send_sync(action) if @sync_mode

      queued = @queue_mutex.synchronize do
        drop_events_inherited_from_parent
        if @queue.length < @max_queue_size
          @queue << action
          true
        else
          false
        end
      end

      if queued
        ensure_worker_running
        @worker.notify
        Internal::ExitFlush.arm unless @worker.is_a?(NoopWorker)
        true
      else
        logger.warn(
          'Queue is full, dropping events. The :max_queue_size ' \
          'configuration parameter can be increased to prevent this from ' \
          'happening.'
        )
        false
      end
    end

    # A `$release_id` key that the caller or the request context set wins on every event, even with a nil
    # value. An exception also keeps app properties that name a release. Otherwise an exception gets the
    # `error_tracking` release, and any event gets the POSTHOG_RELEASE_ID release. An exception with an
    # `error_tracking` name and version does not also get the env id, because Cymbal reads `$release_id`
    # before the app properties.
    def add_release(action)
      properties = action[:properties]
      return action unless properties.is_a?(Hash)

      exception = action[:event] == '$exception'
      release = (@error_tracking_release_properties if exception) || @env_release_properties
      return action if release.nil?
      return action if property_key?(properties, '$release_id')
      return action if exception && app_release_set?(properties)

      # Replaces a symbol key with the string key, because json 3 refuses to serialize both.
      action.merge(properties: Internal::Context.merge_properties(properties, release))
    end

    # Without `$release_id`, Cymbal finds the release from `$app_namespace` with `$app_version` or `$app_build`.
    def app_release_set?(properties)
      property_set?(properties, '$app_namespace') &&
        (property_set?(properties, '$app_version') || property_set?(properties, '$app_build'))
    end

    def property_set?(properties, key)
      !properties[key].nil? || !properties[key.to_sym].nil?
    end

    # Returns the properties that the `error_tracking` release adds to an exception, or nil.
    def error_tracking_release_properties(error_tracking)
      release = error_tracking.is_a?(Hash) ? symbolize_keys(error_tracking)[:release] : error_tracking
      return nil if release.nil?

      properties = release_properties(release) if release.is_a?(Hash)
      if properties.nil?
        logger.warn(
          'Ignoring the error_tracking option: give it as { release: { id: release_id } } or as ' \
          '{ release: { name: name, version: version } } with an optional build, with non-blank string values.'
        )
      end
      properties
    end

    def release_properties(release)
      id, name, version, build = symbolize_keys(release).values_at(:id, :name, :version, :build)
      if id.nil?
        name = release_value(name)
        version = release_value(version)
        return nil if name.nil? || version.nil? || !(build.nil? || build.is_a?(String))

        properties = { '$app_namespace' => name, '$app_version' => version }
        build = release_value(build)
        properties['$app_build'] = build if build
        properties.freeze
      else
        id = release_value(id)
        return nil if id.nil? || !name.nil? || !version.nil? || !build.nil?

        { '$release_id' => id }.freeze
      end
    end

    def release_value(value)
      normalize_string_option(value, blank_as_nil: true) if value.is_a?(String)
    end

    def normalize_string_option(value, blank_as_nil: false)
      return value unless value.is_a?(String)

      normalized = value.strip
      return nil if blank_as_nil && normalized.empty?

      normalized
    end

    def normalize_super_properties(properties)
      return nil if properties.nil?

      unless properties.is_a?(Hash)
        logger.warn('The :super_properties option must be a Hash; ignoring it.')
        return nil
      end
      return nil if properties.empty?

      isoify_dates(properties).freeze
    end

    # Applies the configured super properties to an assembled message. `identify` keeps person properties in
    # `$set`, so this reaches the event's own properties only, like the SDK metadata it sits beside.
    def with_event_super_properties(message)
      return message if @super_properties.nil?

      merged = with_super_properties(message[:properties], event: message[:event])
      merged.equal?(message[:properties]) ? message : message.merge(properties: merged)
    end

    # Configured super properties sit under everything an event already carries: the caller's properties,
    # the request context's, and the ones the SDK stamps itself.
    def with_super_properties(properties, event: nil)
      return properties if @super_properties.nil?
      return properties unless properties.nil? || properties.is_a?(Hash)

      base = @super_properties
      if IDENTITY_EVENTS.include?(event.to_s)
        base = base.reject { |key, _| key.to_s == PROCESS_PERSON_PROFILE_PROPERTY }
        return properties if base.empty?
      end

      Internal::Context.merge_properties(base, properties || {})
    end

    def normalize_host_option(host)
      normalized = normalize_string_option(host)
      return 'https://us.i.posthog.com' if normalized.nil? || normalized.empty?

      normalized
    end

    def ensure_worker_running
      return if worker_running?

      @worker_mutex.synchronize do
        return if worker_running?

        @worker_thread = Thread.new { @worker.run }
      end
    end

    def send_sync(action)
      batch = MessageBatch.new(1)
      begin
        batch << action
      rescue MessageBatch::JSONGenerationError => e
        @on_error.call(-1, e.to_s)
        return false
      end
      return false if batch.empty?

      @sync_lock.synchronize do
        res = @transport.send(@api_key, batch)
        success = res.status.between?(200, 299)
        @on_error.call(res.status, res.error) unless success
        success
      end
    end

    # Mutex has no timed lock, so a deadline polls try_lock.
    def synchronized_within?(deadline, &)
      unless deadline
        @sync_lock.synchronize(&)
        return true
      end
      return false if @sync_lock.owned?

      locked = false
      begin
        # Deferring interrupts until locked is set keeps the ensure from missing a held lock.
        until Thread.handle_interrupt(Object => :never) { locked = @sync_lock.try_lock }
          remaining = deadline - monotonic_time
          return false if remaining <= 0

          sleep(remaining.clamp(0, 0.01))
        end
        yield
        true
      ensure
        @sync_lock.unlock if locked
      end
    end

    def events_pending?
      !@queue.empty? || @worker.is_requesting?
    end

    # A forked child inherits the parent's queue. Only the parent may send those events. Call with @queue_mutex held.
    def drop_events_inherited_from_parent
      return if @queue_pid == Process.pid

      @queue.clear
      @queue_pid = Process.pid
    end

    def worker_running?
      @worker_thread&.alive?
    end

    def shutdown?
      @shutdown_mutex.synchronize { @shutdown }
    end

    def _capture_feature_variants(distinct_id, groups, options)
      begin
        known_absent = KnownAbsentPropertyKeys.build(options.person_property_keys_known_absent,
                                                     options.group_property_keys_known_absent)
      rescue ArgumentError => e
        # Capture is fire-and-forget, so an invalid listing drops the flags rather than the event.
        logger.warn("[FEATURE FLAGS] Ignoring send_feature_flags on capture(): #{e.message}")
        return nil
      end

      groups, person_properties, group_properties = add_local_person_and_group_properties(
        groups, options.person_properties, options.group_properties
      )
      @feature_flags_poller.get_feature_variants(
        distinct_id, groups, person_properties, group_properties, options.only_evaluate_locally || false,
        known_absent: known_absent
      )
    end

    def add_local_person_and_group_properties(groups, person_properties, group_properties)
      groups, person_properties, group_properties = normalize_flag_evaluation_inputs(
        groups, person_properties, group_properties
      )

      # Group properties without a group key are kept: a filter on that group type still reads them.
      all_group_properties = group_properties.dup
      groups&.each do |group_name, group_key|
        all_group_properties[group_name] = {
          '$group_key': group_key
        }.merge((group_properties && group_properties[group_name]) || {})
      end

      [groups, person_properties, all_group_properties]
    end
  end
end
