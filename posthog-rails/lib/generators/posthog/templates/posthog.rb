# frozen_string_literal: true

# PostHog Rails Initializer
# Place this file in config/initializers/posthog.rb

# ============================================================================
# RAILS-SPECIFIC CONFIGURATION
# ============================================================================
# Configure Rails-specific options via PostHog::Rails.configure
# These settings control how PostHog integrates with Rails features.

PostHog::Rails.configure do |config|
  # Automatically capture exceptions, including terminating rails runner failures (default: false)
  # Successful runner exits are ignored; failures are captured before SDK shutdown
  # Includes Action Cable connect/disconnect, channel subscribe/unsubscribe, and channel actions.
  # config.auto_capture_exceptions = true

  # Report exceptions that Rails rescues (e.g., with rescue_from) (default: false)
  # Set to true to capture rescued exceptions
  # config.report_rescued_exceptions = true

  # Automatically instrument ActiveJob background jobs (default: false)
  # Set to true to enable automatic ActiveJob exception tracking
  # config.auto_instrument_active_job = true

  # Report failures when Active Job schedules a retry (default: false)
  # Requires auto_instrument_active_job; terminal unhandled failures are already reported.
  # config.report_active_job_retries = true

  # Use PostHog tracing headers for request-scoped identity/session context (default: true)
  # Request metadata (current URL, method, path, user agent, and IP) is always captured during Rails requests
  # Set to false to ignore client-supplied X-PostHog-Distinct-Id and X-PostHog-Session-Id headers
  # config.use_tracing_headers = true

  # Capture authenticated user context with exceptions (default: true)
  # Authenticated Rails user context takes precedence over client-supplied tracing headers for exception identity
  # config.capture_user_context = true

  # Controller method name to get current user (default: :current_user)
  # Change this if your app uses a different method name (e.g., :authenticated_user)
  # When configured, exceptions will include user context (distinct_id, email, name),
  # making it easier to identify affected users and debug user-specific issues.
  # config.current_user_method = :current_user

  # Or provide a resolver for apps that store user context outside controllers,
  # such as ActiveSupport::CurrentAttributes. The resolver takes precedence over
  # current_user_method and may accept the controller as an argument.
  # config.current_user_resolver = proc { Current.user }
  # config.current_user_resolver = proc { |controller| controller.current_user }

  # Additional exception classes to exclude from reporting
  # These are added to the default excluded exceptions. Subclasses of a listed
  # class are excluded too, and so is any exception whose cause chain contains one.
  # config.excluded_exceptions = [
  #   # 'MyCustom404Error',
  #   # 'MyCustomValidationError'
  # ]

  # --------------------------------------------------------------------------
  # POSTHOG LOGS (OpenTelemetry) - opt-in
  # --------------------------------------------------------------------------
  # Forward Rails.logger output to PostHog Logs over OTLP, automatically
  # correlated with the request's distinct_id and session_id.
  #
  # Requires the OpenTelemetry gems (Ruby 3.3+) in your Gemfile. Use
  # require: false — posthog-rails loads them only when logs are enabled.
  # logs-sdk must be >= 0.6.0 (older versions lack LogRecordData#event_name,
  # which the OTLP exporter needs, raising NoMethodError on export):
  #   gem 'opentelemetry-sdk', require: false
  #   gem 'opentelemetry-logs-sdk', '>= 0.6.0', require: false
  #   gem 'opentelemetry-exporter-otlp-logs', require: false
  #
  # Enable log forwarding (default: false)
  # config.logs_enabled = true

  # Broadcast Rails.logger into PostHog Logs (default: true when logs enabled)
  # config.logs_forward_rails_logger = true

  # Structured notification logs (default: []; requires logs_enabled).
  # Select only installed components; this does not load optional Rails components.
  # Set logs_forward_rails_logger = false to avoid also forwarding generic log lines.
  # config.logs_notifications = [:action_controller, :active_record, :active_job, :action_mailer]
  # SQL records are debug; other successful lifecycle events are info, failures error.
  # Controller params and keyed job arguments respect Rails filter_parameters and
  # are JSON strings in rails.params / rails.job.arguments (bounded to 10 KB).
  # Custom filters see original key/value types; unsafe or oversized parameter
  # trees are redacted as a whole, not truncated before filtering.
  # Unkeyed job arguments are redacted. SQL text/binds, headers/cookies, mail
  # recipients, subject and content are not collected by notification logging.

  # Minimum severity to forward; nil inherits Rails.logger's level (default: nil)
  # config.logs_level = :info

  # Maximum records forwarded per minute, protecting your ingestion quota from
  # runaway log volume. Numeric strings (e.g. from ENV) are coerced.
  # (default: 6000; set to nil or 0 to disable the cap)
  # config.logs_max_records_per_minute = 6_000

  # Modify or drop log records before they are sent, e.g. to scrub PII.
  # Receives a hash (:timestamp, :severity, :body, :attributes — :severity is
  # a symbol such as :warn); return the (modified) hash to send or nil to
  # drop. Records are dropped if the callback raises. (default: nil)
  # config.logs_before_send = proc { |record|
  #   next nil if record[:severity] == :debug
  #
  #   record[:body] = record[:body].gsub(/\b[\w.+-]+@[\w-]+\.[\w.]+\b/, '[redacted email]')
  #   record
  # }

  # Logs reuse the same project token (api_key) and host configured below, so
  # there is nothing extra to set. Logs are sent to <host>/i/v1/logs.
end

# You can also configure Rails options directly:
# PostHog::Rails.config.auto_capture_exceptions = true

# ============================================================================
# CORE POSTHOG CONFIGURATION
# ============================================================================
# Initialize the PostHog client with core SDK options.
# IMPORTANT: Use PostHog.init once — creating multiple clients can cause dropped events.
# PostHog.init provides a singleton-like pattern; use PostHog.capture, PostHog.identify, etc.

PostHog.init do |config|
  # ============================================================================
  # REQUIRED CONFIGURATION
  # ============================================================================

  # Your PostHog project API key (required)
  # Get this from: PostHog Project Settings > API Keys
  # https://app.posthog.com/settings/project-details#variables
  config.api_key = ENV.fetch('POSTHOG_API_KEY', nil)

  # ============================================================================
  # OPTIONAL CONFIGURATION
  # ============================================================================

  # For PostHog Cloud, use: https://us.i.posthog.com or https://eu.i.posthog.com
  config.host = ENV.fetch('POSTHOG_HOST', 'https://us.i.posthog.com')

  # Secret key (optional, but required for local feature flag evaluation).
  # Accepts a Personal API Key (phx_...) or a Project Secret API Key (phs_...).
  # Get this from: PostHog Settings > Personal API Keys / Project API Keys
  config.secret_key = ENV.fetch('POSTHOG_SECRET_KEY', nil)

  # Maximum number of events to queue before dropping (default: 10000)
  config.max_queue_size = 10_000

  # Feature flags polling interval in seconds (default: 30, minimum: 5).
  # Set to 0 or nil to disable automatic polling; definitions still load once at startup.
  config.feature_flags_polling_interval = 30

  # Feature flag request timeout in seconds (default: 3)
  config.feature_flag_request_timeout_seconds = 3

  # Distributed flag definition cache (optional, for local evaluation)
  # Share flag definitions across processes (Puma workers, Sidekiq, pods) via an
  # external cache so only one process polls PostHog. Pass any object implementing
  # the PostHog::FlagDefinitionCacheProvider interface. A Redis implementation is
  # in the posthog-ruby repo under examples/redis_flag_cache.rb.
  # config.flag_definition_cache_provider = RedisFlagCache.new(
  #   Redis.new(url: ENV.fetch('REDIS_URL')),
  #   service_key: "#{Rails.application.class.module_parent_name.underscore}-#{Rails.env}"
  # )

  # Error callback - called when PostHog encounters an error
  # config.on_error = proc { |status, message|
  #   Rails.logger.error("[PostHog] Error #{status}: #{message}")
  # }

  # Before send callback - modify or filter events before sending
  # Return nil to prevent the event from being sent
  # config.before_send = proc { |event|
  #   # Filter out test users
  #   return nil if event[:properties]&.dig('$user_email')&.end_with?('@test.com')
  #
  #   # Add custom properties to all events
  #   event[:properties] ||= {}
  #   event[:properties]['environment'] = Rails.env
  #
  #   event
  # }

  # Link exceptions to a release created with `posthog-cli release resolve`, by the
  # name and version it was created with, or by its id: { release: { id: release_id } }
  # config.error_tracking = { release: { name: 'my-app', version: ENV['GIT_SHA'] } }

  # ============================================================================
  # ENVIRONMENT-SPECIFIC CONFIGURATION
  # ============================================================================

  # Disable in test environment
  config.test_mode = true if Rails.env.test?

  # Optional: Disable in development
  # config.test_mode = true if Rails.env.test? || Rails.env.development?
end

# ============================================================================
# OPTIONAL SIDEKIQ INTEGRATION (Rails 7.1+, Sidekiq 7.0.3+)
# ============================================================================
# Install explicitly to report only terminal job failures. Other policies: :all, :dead.
# require 'posthog/rails/sidekiq'
# Sidekiq.configure_server do |config|
#   PostHog::Rails::Sidekiq.install(config, error_reporting: :exhausted)
# end

# ============================================================================
# DEFAULT EXCLUDED EXCEPTIONS
# ============================================================================
# The following exceptions are excluded by default:
#
# - AbstractController::ActionNotFound
# - ActionController::BadRequest
# - ActionController::InvalidAuthenticityToken
# - ActionController::InvalidCrossOriginRequest
# - ActionController::MethodNotAllowed
# - ActionController::NotImplemented
# - ActionController::ParameterMissing
# - ActionController::RoutingError
# - ActionController::UnknownFormat
# - ActionController::UnknownHttpMethod
# - ActionDispatch::Http::MimeNegotiation::InvalidType
# - ActionDispatch::Http::Parameters::ParseError
# - ActiveRecord::RecordNotFound
# - ActiveRecord::RecordNotUnique
#
# These can be re-enabled by removing them from the exclusion list if needed.
