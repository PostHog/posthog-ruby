# frozen_string_literal: true

module PostHog
  # Interface for external caching of feature flag definitions.
  #
  # Enables multi-worker environments (Kubernetes, load-balanced servers,
  # serverless functions) to share flag definitions via an external cache,
  # reducing redundant API calls. Cache consumers need only the project API key;
  # +:secret_key+ is required only for workers that fetch definitions from PostHog.
  #
  # Implement the four required methods on any object and pass it as the
  # +:flag_definition_cache_provider+ option when creating a {Client}.
  #
  # == Required Methods
  #
  # @!method flag_definitions
  #   Retrieve cached flag definitions. Return a Hash with +:flags+,
  #   +:group_type_mapping+, +:cohorts+, +:minimal_flag_called_events+, and +:property_matching_version+
  #   keys, or +nil+ if the cache is empty. Returning +nil+ keeps any loaded
  #   definitions; it triggers an API fetch only when no definitions are loaded
  #   yet and +:secret_key+ is configured (emergency fallback). Providers
  #   written before +:minimal_flag_called_events+ existed continue to work;
  #   a missing key is treated as +false+. Preserve +:property_matching_version+
  #   with the definitions: exactly +2+ selects explicit equality; missing/1
  #   (including older cache entries) selects service legacy boolean matching.
  #   A fresh entry without the version resets to legacy, even after version 2.
  #   @return [Hash, nil]
  #
  # @!method should_fetch_flag_definitions?
  #   Return +true+ if this instance should fetch new definitions from the
  #   API, +false+ to read from cache instead. Use for distributed lock
  #   coordination so only one worker fetches at a time. Called only when
  #   +:secret_key+ is configured. Without it, the SDK reads +flag_definitions+
  #   directly without acquiring or renewing fetch leadership.
  #   @return [Boolean]
  #
  # @!method on_flag_definitions_received(data)
  #   Called after successfully fetching new definitions from the API.
  #   +data+ is a Hash with +:flags+, +:group_type_mapping+, +:cohorts+,
  #   +:minimal_flag_called_events+, and +:property_matching_version+ keys
  #   (plain Ruby types, not Concurrent:: wrappers). Store the entire snapshot
  #   together in your external cache, including version-only updates.
  #   @param data [Hash]
  #   @return [void]
  #
  # @!method shutdown
  #   Called when the PostHog client shuts down. Release any distributed
  #   locks and clean up resources. Once shutdown starts, the SDK starts no
  #   other provider calls. If a call the SDK stopped waiting for is still
  #   running 10 seconds after shutdown starts, this is logged and +shutdown+
  #   runs once, as soon as that call returns, unless the process exits first. It runs alongside the client's
  #   event and email delivery, and +Client#shutdown(timeout:)+ stops waiting for all of them
  #   at the same deadline; provider shutdown may then finish after it returns.
  #   @return [void]
  #
  # == Time Limit
  #
  # The SDK calls one method at a time, each on its own thread, and waits up to
  # 10 seconds for it. After that it stops waiting and treats the call as an
  # error, as below; a result returned later is ignored. A call that overlaps
  # one still within its limit, such as a manual reload during a poll, waits
  # for it within its own 10 seconds. While a call the SDK stopped waiting for
  # is still running, later calls are skipped and treated as errors, so they
  # never overlap it. A forked child doesn't inherit a call running in the
  # parent.
  #
  # == Error Handling
  #
  # All methods are wrapped in +begin/rescue+. Errors and timeouts are logged
  # but never break flag evaluation or propagate to the application. This includes
  # every error a provider raises, also those outside +StandardError+ such as
  # +NotImplementedError+, +SystemExit+, +Interrupt+, +NoMemoryError+ or
  # +SystemStackError+. An error raised after the SDK stopped waiting for the call,
  # including when the caller was interrupted, is logged too. Signals sent to
  # the process, such as Ctrl-C, still reach the application, since Ruby
  # delivers them to the main thread, not the provider's:
  # - +should_fetch_flag_definitions?+ errors default to fetching (fail-safe)
  # - +flag_definitions+ errors and malformed data are logged and keep any loaded
  #   definitions; like a cache miss, they trigger an API fetch only when no
  #   definitions are loaded yet and +:secret_key+ is configured
  # - +on_flag_definitions_received+ errors are logged; flags remain in memory
  # - +shutdown+ errors are logged; shutdown continues
  #
  # API fallback requires +:secret_key+. Cache-only readers without it never
  # fetch from PostHog, skip the fetch decision, and never publish; a cache miss
  # or read error keeps any previously loaded definitions. Polling and manual reloads continue reading the
  # cache so consumers can pick up later updates.
  #
  # == Example
  #
  #   cache = RedisFlagCache.new(redis, service_key: 'my-service')
  #   client = PostHog::Client.new(
  #     api_key: '<project_api_key>',
  #     flag_definition_cache_provider: cache
  #   )
  #
  module FlagDefinitionCacheProvider
    REQUIRED_METHODS = %i[
      flag_definitions
      should_fetch_flag_definitions?
      on_flag_definitions_received
      shutdown
    ].freeze

    # Validates that +provider+ implements all required methods.
    # Raises +ArgumentError+ listing any missing methods.
    #
    # @param provider [Object] the cache provider to validate
    # @raise [ArgumentError] if any required methods are missing
    # @return [void]
    def self.validate!(provider)
      missing = REQUIRED_METHODS.reject { |m| provider.respond_to?(m) }
      return if missing.empty?

      raise ArgumentError,
            "Flag definition cache provider is missing required methods: #{missing.join(', ')}. " \
            'See PostHog::FlagDefinitionCacheProvider for the required interface.'
    end
  end
end
