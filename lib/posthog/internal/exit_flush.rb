# frozen_string_literal: true

require 'posthog/logging'
require 'posthog/utils'

module PostHog
  module Internal
    # @api private
    module ExitFlush
      TIMEOUT_SECONDS = 5
      POLL_INTERVAL_SECONDS = 0.1

      @clients = ObjectSpace::WeakMap.new
      @mutex = Mutex.new
      @armed = false

      class << self
        include PostHog::Logging
        include PostHog::Utils

        def register(client)
          @mutex.synchronize { @clients[client] = true }
          arm
        end

        # An at_exit block runs once, but the app can still capture after it: some frameworks run the whole app
        # inside an at_exit block of their own.
        def arm
          return if @armed

          @mutex.synchronize do
            return if @armed

            @armed = true
            at_exit { run }
          end
        end

        private

        def run
          clients = @mutex.synchronize do
            @armed = false
            @clients.keys
          end
          drain(clients.select(&:_start_exit_flush?), monotonic_time + TIMEOUT_SECONDS)
        rescue StandardError => e
          logger.error("Failed to send queued events before exit: #{e.message}")
        end

        def drain(pending, deadline)
          until pending.empty?
            pending.reject! { |client| drained?(client) }
            remaining = deadline - monotonic_time
            break if pending.empty? || !remaining.positive?

            sleep([remaining, POLL_INTERVAL_SECONDS].min)
          end
          logger.warn('Exit flush timed out before all queued events were sent') unless pending.empty?
        end

        def drained?(client)
          client.flush(timeout: 0)
        rescue StandardError => e
          logger.error("Failed to send queued events before exit: #{e.message}")
          true
        end
      end
    end
  end
end
