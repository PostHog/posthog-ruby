# frozen_string_literal: true

module PostHog
  module Defaults
    MAX_HASH_SIZE = 50_000

    module Request
      HOST = 'us.i.posthog.com'
      PORT = 443
      PATH = '/batch/'
      SSL = true
      HEADERS = {
        'Accept' => 'application/json',
        'Content-Type' => 'application/json',
        'User-Agent' => "posthog-ruby/#{PostHog::VERSION}"
      }.freeze
      RETRIES = 10
    end

    module FeatureFlags
      FLAG_REQUEST_TIMEOUT_SECONDS = 3
      POLLING_INTERVAL_SECONDS = 30
      MIN_POLLING_INTERVAL_SECONDS = 5
      # Number of retries for a flag request after a transient network error.
      # Flag requests are stateless and cause no server-side mutation, so
      # retrying is safe.
      FLAG_REQUEST_MAX_RETRIES = 1
    end

    module Emails
      REQUEST_TIMEOUT_SECONDS = 15
      REQUEST_MAX_RETRIES = 2
    end

    module Queue
      MAX_SIZE = 10_000
    end

    module Message
      MAX_BYTES = 32_768 # 32Kb
    end

    module MessageBatch
      MAX_BYTES = 512_000 # 500Kb
      MAX_SIZE = 100
      FLUSH_INTERVAL_SECONDS = 5.0 # seconds
    end

    module BackoffPolicy
      MIN_TIMEOUT_MS = 100
      MAX_TIMEOUT_MS = 10_000
      MULTIPLIER = 1.5
      RANDOMIZATION_FACTOR = 0.5
    end
  end
end
