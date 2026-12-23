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
      @waited_seconds = 0
      @pid = Process.pid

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

        # Waits for every registered client to send its queue, then yields the deadline to the caller's exit work.
        # All calls share one TIMEOUT_SECONDS budget. Time between calls doesn't count, since the app may still run
        # there (see #arm).
        #
        # @yieldparam deadline [Float] Monotonic time when the budget runs out.
        def flush_all
          started_at = monotonic_time
          deadline = started_at + @mutex.synchronize do
            # A forked child inherits the parent's spent time, but the budget is per process.
            if @pid != Process.pid
              @pid = Process.pid
              @waited_seconds = 0
            end
            [TIMEOUT_SECONDS - @waited_seconds, 0].max
          end
          drain(deadline) if deadline > started_at
          yield deadline if block_given?
        ensure
          waited = monotonic_time - started_at
          @mutex.synchronize { @waited_seconds += waited }
        end

        private

        def run
          @mutex.synchronize { @armed = false }
          flush_all
        end

        def drain(deadline)
          pending = @mutex.synchronize { @clients.keys }.select(&:_start_exit_flush?)
          until pending.empty?
            pending.reject! { |client| settled?(client) }
            remaining = deadline - monotonic_time
            break if pending.empty? || !remaining.positive?

            sleep([remaining, POLL_INTERVAL_SECONDS].min)
          end
          safe_log(:warn, 'Exit flush timed out before all queued events were sent') unless pending.empty?
        rescue StandardError => e
          safe_log(:error, "Failed to send queued events before exit: #{e.message}")
        end

        def settled?(client)
          client._exit_flush_settled?
        rescue StandardError => e
          safe_log(:error, "Failed to send queued events before exit: #{e.message}")
          true
        end

        # A logger that raises (a closed IO, say) must not escape at_exit and change the exit status.
        def safe_log(level, message)
          logger.public_send(level, message)
        rescue StandardError
          nil
        end
      end
    end
  end
end
