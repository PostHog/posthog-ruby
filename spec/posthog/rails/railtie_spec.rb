# frozen_string_literal: true

require 'spec_helper'
require 'open3'

# Load the full Rails stack so the boot-order test can simulate real load order.
require 'logger'
require 'rails'
require 'action_dispatch/middleware/stack'
# The posthog-rails lib has its own gemspec and isn't in the default load path,
# so we add it manually for testing.
$LOAD_PATH.unshift File.expand_path('../../../posthog-rails/lib', __dir__)

# Load just enough of posthog-rails to define the Railtie.
# Middleware classes (CaptureExceptions, etc.) are only referenced inside
# initializer blocks, not at file-load time, so we don't need them here.
require 'posthog/rails/configuration'
require 'posthog/rails/railtie'

# The PostHog Logs wiring tests below exercise the full Rails integration
# (config singleton + Logs::Setup), so load it in full.
require 'posthog/rails'

RSpec.describe PostHog::Rails::Railtie do
  describe 'PostHog facade load order' do
    after { PostHog.client = nil }

    it 'allows PostHog.init before Railtie initializers run' do
      script = <<~RUBY
        require 'posthog'
        require 'rails'
        require 'posthog/rails'
        Rails.logger = Logger.new(File::NULL)
        client = PostHog.init(api_key: 'phc_test', test_mode: true)
        abort 'facade did not install its client' unless client.is_a?(PostHog::Client) && PostHog.client.equal?(client)
        client.shutdown
      RUBY
      stdout, stderr, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-Iposthog-rails/lib', '-e', script)

      expect(status).to be_success, "#{stdout}\n#{stderr}"
    end
  end

  describe 'direct require' do
    it 'boots an application that requires posthog/rails without requiring posthog first' do
      script = <<~RUBY
        require 'rails'
        require 'action_controller/railtie'
        require 'posthog/rails'

        class BootApp < Rails::Application
          config.eager_load = false
          config.secret_key_base = 'secret'
          config.logger = Logger.new(File::NULL)
        end

        Rails.application.initialize!
      RUBY
      stdout, stderr, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-Iposthog-rails/lib', '-e', script)

      expect(status).to be_success, "#{stdout}\n#{stderr}"
      expect(stderr).not_to include('NameError')
    end
  end

  describe 'process-exit shutdown' do
    let(:clock) { { now: 100.0 } }
    let(:logs_cap) { PostHog::Rails::Logs::Setup::SHUTDOWN_TIMEOUT_SECONDS }
    let(:client) { instance_double(PostHog::Client, shutdown: nil) }

    before do
      allow(PostHog::Utils).to receive(:monotonic_time) { clock[:now] }
      PostHog.client = client
      allow(PostHog).to receive(:initialized?).and_return(true)
    end

    after { PostHog.client = nil }

    def shutdown_for_exit(budget)
      PostHog::Rails::Railtie.send(:shutdown_for_exit, clock[:now] + budget)
    end

    it 'caps the logs shutdown and leaves the rest of the budget to the client' do
      logs_timeout = nil
      allow(PostHog::Rails::Logs::Setup).to receive(:shutdown) do |timeout:|
        logs_timeout = timeout
        clock[:now] += timeout
      end

      shutdown_for_exit(5)

      expect(logs_timeout).to eq(logs_cap)
      expect(client).to have_received(:shutdown).with(timeout: 5 - logs_cap)
    end

    it 'gives logs only what is left when less than the cap remains' do
      allow(PostHog::Rails::Logs::Setup).to receive(:shutdown) { |timeout:| clock[:now] += timeout }

      shutdown_for_exit(1.5)

      expect(PostHog::Rails::Logs::Setup).to have_received(:shutdown).with(timeout: 1.5)
      expect(client).to have_received(:shutdown).with(timeout: 0)
    end

    it 'does not raise when the client shutdown fails and the logger raises too' do
      allow(PostHog::Rails::Logs::Setup).to receive(:shutdown)
      allow(client).to receive(:shutdown).and_raise('shutdown failed')
      logger = instance_double(Logger)
      allow(logger).to receive(:warn).and_raise('closed stream')
      PostHog::Logging.logger = logger

      expect { shutdown_for_exit(5) }.not_to raise_error
    ensure
      PostHog::Logging.logger = Logger.new(File::NULL)
    end

    it 'still shuts down the client when the logs shutdown and the logger both raise' do
      allow(PostHog::Rails::Logs::Setup).to receive(:shutdown).and_raise('logs shutdown failed')
      logger = instance_double(Logger)
      allow(logger).to receive(:warn).and_raise('closed stream')
      PostHog::Logging.logger = logger

      expect { shutdown_for_exit(5) }.not_to raise_error
      expect(client).to have_received(:shutdown).with(timeout: 5)
    end
  end

  describe 'runner exception capture' do
    around do |example|
      previous_config = PostHog::Rails.config
      PostHog::Rails.config = PostHog::Rails::Configuration.new
      example.run
    ensure
      PostHog::Rails.config = previous_config
      PostHog.client = nil
    end

    it 'does not raise when the capture and the logger both raise' do
      PostHog::Rails.config.auto_capture_exceptions = true
      client = instance_double(PostHog::Client, enabled?: true)
      allow(client).to receive(:capture_exception).and_raise('reporting failed')
      PostHog.client = client
      logger = instance_double(Logger)
      allow(logger).to receive(:warn).and_raise('closed stream')
      PostHog::Logging.logger = logger

      expect { PostHog::Rails::Railtie.send(:capture_runner_exception, SystemExit.new(3)) }.not_to raise_error
      expect(client).to have_received(:capture_exception)
    end
  end

  describe 'posthog.set_configs initializer' do
    before do
      initializer = PostHog::Rails::Railtie.initializers.find { |i| i.name == 'posthog.set_configs' }
      PostHog::Rails::Railtie.instance.instance_exec(double('app'), &initializer.block)
      PostHog::Logging.logger = Logger.new(File::NULL)
      PostHog.client = nil
    end

    after do
      PostHog.client = nil
    end

    it 'no-ops delegated calls before explicit init without logging a missing api_key error' do
      logger = instance_spy(Logger)
      PostHog::Logging.logger = logger

      expect { PostHog.capture(event: 'event', distinct_id: 'user') }.not_to raise_error
      expect(PostHog.capture(event: 'event', distinct_id: 'user')).to eq(false)
      expect(PostHog.identify(distinct_id: 'user')).to eq(false)
      expect(PostHog.alias(alias: 'anon', distinct_id: 'user')).to eq(false)
      expect(PostHog.group_identify(group_type: 'organization', group_key: 'id:5')).to eq(false)
      expect(PostHog.get_feature_flag('flag', 'user')).to be_nil
      expect(PostHog.get_all_flags('user')).to eq({})
      expect(PostHog.evaluate_flags('user').keys).to eq([])
      expect(logger).not_to have_received(:error)
    end

    it 'delegates evaluate_flags explicitly with its arguments' do
      snapshot = instance_double(PostHog::FeatureFlagEvaluations)
      client = instance_double(PostHog::Client)
      allow(client).to receive(:evaluate_flags).and_return(snapshot)
      PostHog.client = client

      expect(PostHog.singleton_class.instance_method(:evaluate_flags).owner).to eq(PostHog.singleton_class)
      expect(PostHog.evaluate_flags('user', groups: { company: 'acme' }, flag_keys: ['beta'])).to be(snapshot)
      expect(client).to have_received(:evaluate_flags).with('user', groups: { company: 'acme' }, flag_keys: ['beta'])
    end

    it 'evaluates flags through the facade without deprecation warnings', :deprecation_warnings do
      client = PostHog.init(api_key: 'phc_test', test_mode: true)

      expect do
        expect(PostHog.evaluate_flags('user', only_evaluate_locally: true)).to be_a(PostHog::FeatureFlagEvaluations)
      end.not_to output.to_stderr
    ensure
      client&.shutdown
    end

    it 'shuts down the previous client when init is called again' do
      previous_client = instance_spy(PostHog::Client)
      PostHog.client = previous_client

      new_client = PostHog.init(api_key: 'testsecret', test_mode: true)

      expect(new_client).to be_a(PostHog::Client)
      expect(PostHog.client).to eq(new_client)
      expect(previous_client).to have_received(:shutdown).once
    end
  end

  describe 'posthog.insert_middlewares initializer' do
    it 'has insert_middleware_after accessible from initializer context' do
      # Rails initializer blocks are executed via instance_exec on the Railtie
      # instance (see railties/lib/rails/initializable.rb). This means `self`
      # inside the block is the Railtie INSTANCE, not the class.
      #
      # Any method called without an explicit receiver in the block must be
      # defined as an instance method (or delegated to one).
      railtie = PostHog::Rails::Railtie.instance
      expect(railtie).to respond_to(:insert_middleware_after)
      expect(railtie).to respond_to(:insert_middleware_before)
    end

    it 'successfully records middleware operations when the initializer runs' do
      # Stub the middleware constants referenced in the initializer block
      stub_const('ActionDispatch::DebugExceptions', Class.new)
      stub_const('ActionDispatch::ShowExceptions', Class.new)
      stub_const('PostHog::Rails::RequestContext', Class.new)
      stub_const('PostHog::Rails::RescuedExceptionInterceptor', Class.new)
      stub_const('PostHog::Rails::CaptureExceptions', Class.new)

      # Find the initializer by name
      initializer = PostHog::Rails::Railtie.initializers.find { |i| i.name == 'posthog.insert_middlewares' }
      expect(initializer).not_to be_nil

      middleware_proxy = Rails::Configuration::MiddlewareStackProxy.new
      app = double('app', config: double('config', middleware: middleware_proxy))

      # Reproduce the exact execution context: the block is run via instance_exec
      # on the Railtie instance, with the app passed as the block argument.
      # This is how Rails runs initializer blocks internally.
      railtie = PostHog::Rails::Railtie.instance
      expect do
        railtie.instance_exec(app, &initializer.block)
      end.not_to raise_error

      stack = ActionDispatch::MiddlewareStack.new
      stack.use(ActionDispatch::ShowExceptions)
      stack.use(ActionDispatch::DebugExceptions)
      middleware_proxy.merge_into(stack)
      expect(stack.middlewares.map(&:klass)).to eq([
                                                     PostHog::Rails::RequestContext,
                                                     ActionDispatch::ShowExceptions,
                                                     PostHog::Rails::CaptureExceptions,
                                                     ActionDispatch::DebugExceptions,
                                                     PostHog::Rails::RescuedExceptionInterceptor
                                                   ])
    end

    it 'inserts middleware before and after the target when it is present' do
      stub_const('TargetMiddleware', Class.new)
      stub_const('BeforeMiddleware', Class.new)
      stub_const('AfterMiddleware', Class.new)

      middleware_proxy = Rails::Configuration::MiddlewareStackProxy.new
      app = double('app', config: double('config', middleware: middleware_proxy))
      railtie = PostHog::Rails::Railtie.instance

      railtie.insert_middleware_before(app, TargetMiddleware, BeforeMiddleware)
      railtie.insert_middleware_after(app, TargetMiddleware, AfterMiddleware)

      stack = ActionDispatch::MiddlewareStack.new
      stack.use(TargetMiddleware)
      middleware_proxy.merge_into(stack)

      expected_middlewares = [
        BeforeMiddleware,
        TargetMiddleware,
        AfterMiddleware
      ]
      expect(stack.middlewares.map(&:klass)).to eq(expected_middlewares)
    end

    [
      {
        location: :after,
        existing_middlewares: [],
        expected_middlewares: %w[FallbackMiddleware]
      },
      {
        location: :before,
        existing_middlewares: %w[ExistingMiddleware],
        expected_middlewares: %w[FallbackMiddleware ExistingMiddleware]
      }
    ].each do |scenario|
      it "falls back when the deferred #{scenario[:location]} target is missing" do
        stub_const('MissingTargetMiddleware', Class.new)
        stub_const('ExistingMiddleware', Class.new)
        stub_const('FallbackMiddleware', Class.new)

        logger = instance_spy(Logger)
        PostHog::Logging.logger = logger
        middleware_proxy = Rails::Configuration::MiddlewareStackProxy.new
        app = double('app', config: double('config', middleware: middleware_proxy))

        PostHog::Rails::Railtie.instance.public_send(
          "insert_middleware_#{scenario[:location]}",
          app,
          MissingTargetMiddleware,
          FallbackMiddleware
        )

        stack = ActionDispatch::MiddlewareStack.new
        scenario[:existing_middlewares].each { |middleware| stack.use(Object.const_get(middleware)) }
        expected_middlewares = scenario[:expected_middlewares].map { |middleware| Object.const_get(middleware) }

        expect { middleware_proxy.merge_into(stack) }.not_to raise_error
        expect(stack.middlewares.map(&:klass)).to eq(expected_middlewares)
        expect(logger).to have_received(:warn).with(/Could not find MissingTargetMiddleware/)
      end
    end

    it 'records legacy middleware proxy operations with Rails 5/6 tuple format' do
      stub_const('MissingTargetMiddleware', Class.new)
      stub_const('FallbackMiddleware', Class.new)

      logger = instance_spy(Logger)
      PostHog::Logging.logger = logger
      middleware_proxy = Rails::Configuration::MiddlewareStackProxy.new
      middleware_proxy.instance_variable_set(:@operations, [[:use, [], nil]])
      app = double('app', config: double('config', middleware: middleware_proxy))

      PostHog::Rails::Railtie.instance.insert_middleware_after(
        app,
        MissingTargetMiddleware,
        FallbackMiddleware
      )

      legacy_operation, legacy_args, legacy_block = middleware_proxy.instance_variable_get(:@operations).last
      expect(legacy_operation).to eq(:posthog_insert_middleware_with_fallback)
      expect(legacy_args).to eq([:after, MissingTargetMiddleware, FallbackMiddleware])
      expect(legacy_block).to be_nil

      stack = ActionDispatch::MiddlewareStack.new
      stack.send(legacy_operation, *legacy_args, &legacy_block)

      expect(stack).not_to respond_to(:posthog_insert_middleware_with_fallback)
      expect(stack.middlewares.map(&:klass)).to eq([FallbackMiddleware])
      expect(logger).to have_received(:warn).with(/Could not find MissingTargetMiddleware/)
    end
  end

  describe 'PostHog Logs wiring' do
    around do |example|
      previous_config = PostHog::Rails.config
      PostHog::Rails.config = PostHog::Rails::Configuration.new
      example.run
    ensure
      PostHog::Rails.config = previous_config
    end

    before do
      initializer = PostHog::Rails::Railtie.initializers.find { |i| i.name == 'posthog.set_configs' }
      PostHog::Rails::Railtie.instance.instance_exec(double('app'), &initializer.block)
      PostHog::Logging.logger = Logger.new(File::NULL)
      PostHog.client = nil
    end

    after { PostHog.client = nil }

    describe 'PostHog.init' do
      it 'remembers the init options for the logs pipeline' do
        allow(PostHog::Rails::Logs::Setup).to receive(:remember_client_options)

        PostHog.init(api_key: 'phc_test', host: 'https://eu.i.posthog.com', test_mode: true)

        expect(PostHog::Rails::Logs::Setup).to have_received(:remember_client_options)
          .with(hash_including(api_key: 'phc_test', host: 'https://eu.i.posthog.com'))
      end

      it 'attributes every event type to the Rails integration' do
        PostHog.init(api_key: 'phc_test', test_mode: true)

        PostHog.capture(event: 'event', distinct_id: 'user')
        PostHog.identify(distinct_id: 'user')
        PostHog.alias(alias: 'anonymous', distinct_id: 'user')
        PostHog.group_identify(group_type: 'organization', group_key: '5')

        properties = 4.times.map { PostHog.client.dequeue_last_message[:properties] }
        expect(properties).to all(
          include(
            '$lib' => 'posthog-rails',
            '$lib_version' => PostHog::Rails::VERSION
          )
        )
      end

      it 'passes a flag definition cache provider from the init block to the client' do
        stub_request(:get, %r{https://us\.i\.posthog\.com/flags/definitions})
          .to_return(status: 200, body: { flags: [], group_type_mapping: {}, cohorts: {} }.to_json)
        provider = double(
          'FlagCache',
          flag_definitions: nil,
          should_fetch_flag_definitions?: true,
          on_flag_definitions_received: nil,
          shutdown: nil
        )

        PostHog.init do |config|
          config.api_key = 'phc_test'
          config.secret_key = 'phs_test'
          config.flag_definition_cache_provider = provider
          config.test_mode = true
        end

        expect(provider).to have_received(:on_flag_definitions_received).with(hash_including(:flags))
      ensure
        PostHog.client&.shutdown
      end

      it 'passes the feature flag polling interval from the init block to the client' do
        stub_request(:get, %r{https://us\.i\.posthog\.com/flags/definitions})
          .to_return(status: 200, body: { flags: [] }.to_json)
        polling_task = lambda do
          PostHog.client.instance_variable_get(:@feature_flags_poller).instance_variable_get(:@task)
        end
        init = lambda do |**settings|
          PostHog.client&.shutdown
          PostHog.init do |config|
            config.api_key = 'phc_test'
            config.secret_key = 'phs_test'
            config.test_mode = true
            settings.each { |name, value| config.public_send("#{name}=", value) }
          end
        end

        init.call
        expect(polling_task.call.execution_interval).to eq(30)

        [nil, 0.seconds].each do |disabled|
          init.call(feature_flags_polling_interval: disabled)
          expect(polling_task.call).to be_nil
        end

        init.call(feature_flags_polling_interval: 30.seconds)
        expect(polling_task.call.execution_interval).to eq(30)

        init.call(feature_flags_polling_interval: 1.second)
        expect(polling_task.call.execution_interval).to eq(5)
      ensure
        PostHog.client&.shutdown
      end

      it 'passes the error tracking release from the init block to the client' do
        PostHog.init do |config|
          config.api_key = 'phc_test'
          config.error_tracking = { release: { name: 'my-app', version: 'abc123' } }
          config.test_mode = true
        end

        PostHog.capture_exception(StandardError.new('boom'), 'user')

        expect(PostHog.client.dequeue_last_message[:properties]).to include(
          '$app_namespace' => 'my-app',
          '$app_version' => 'abc123'
        )
      ensure
        PostHog.client&.shutdown
      end

      it 'validates the flag definition cache provider interface' do
        expect do
          PostHog.init do |config|
            config.api_key = 'phc_test'
            config.flag_definition_cache_provider = Object.new
            config.test_mode = true
          end
        end.to raise_error(ArgumentError, /flag_definitions/)
      end

      it 'uses the Rails user agent for event and feature flag requests' do
        batch_request = stub_request(:post, 'https://us.i.posthog.com/batch/').to_return(status: 200, body: '{}')
        flags_request = stub_request(:post, 'https://us.i.posthog.com/flags/?v=2')
                        .to_return(status: 200, body: { flags: {} }.to_json)

        PostHog.init(api_key: 'phc_test', sync_mode: true)
        PostHog.capture(event: 'event', distinct_id: 'user')
        PostHog.get_all_flags('user')

        expected_user_agent = "posthog-rails/#{PostHog::Rails::VERSION}"
        expect(batch_request.with(headers: { 'User-Agent' => expected_user_agent })).to have_been_requested
        expect(flags_request.with(headers: { 'User-Agent' => expected_user_agent })).to have_been_requested
      end
    end

    describe '.install_posthog_logs' do
      it 'skips with a warning when PostHog is not initialized' do
        allow(PostHog::Rails::Logs::Setup).to receive(:install)
        logger = instance_spy(Logger)
        PostHog::Logging.logger = logger

        PostHog::Rails::Railtie.install_posthog_logs

        expect(PostHog::Rails::Logs::Setup).not_to have_received(:install)
        expect(logger).to have_received(:warn).with(/PostHog Logs is enabled but PostHog\.init has not been called/)
      end

      it 'broadcasts Rails.logger when an appender is built' do
        PostHog.client = PostHog::Client.new(api_key: API_KEY, test_mode: true)
        appender = instance_double(PostHog::Rails::Logs::Appender)
        allow(PostHog::Rails::Logs::Setup).to receive(:install).and_return(appender)
        allow(PostHog::Rails::Railtie).to receive(:broadcast_rails_logger)

        PostHog::Rails::Railtie.install_posthog_logs

        expect(PostHog::Rails::Railtie).to have_received(:broadcast_rails_logger).with(appender)
      end

      it 'does not broadcast when logs_forward_rails_logger is disabled' do
        PostHog.client = PostHog::Client.new(api_key: API_KEY, test_mode: true)
        PostHog::Rails.config.logs_forward_rails_logger = false
        allow(PostHog::Rails::Logs::Setup).to receive(:install)
          .and_return(instance_double(PostHog::Rails::Logs::Appender))
        allow(PostHog::Rails::Railtie).to receive(:broadcast_rails_logger)

        PostHog::Rails::Railtie.install_posthog_logs

        expect(PostHog::Rails::Railtie).not_to have_received(:broadcast_rails_logger)
      end

      it 'does not broadcast when setup returns nil' do
        PostHog.client = PostHog::Client.new(api_key: API_KEY, test_mode: true)
        allow(PostHog::Rails::Logs::Setup).to receive(:install).and_return(nil)
        allow(PostHog::Rails::Railtie).to receive(:broadcast_rails_logger)

        PostHog::Rails::Railtie.install_posthog_logs

        expect(PostHog::Rails::Railtie).not_to have_received(:broadcast_rails_logger)
      end

      it 'skips quietly when the client is disabled (missing/blank api_key)' do
        PostHog.client = PostHog::Client.new(api_key: '', silence_disabled_client_error: true)
        logger = instance_spy(Logger)
        PostHog::Logging.logger = logger
        allow(PostHog::Rails::Logs::Setup).to receive(:install)

        PostHog::Rails::Railtie.install_posthog_logs

        expect(PostHog::Rails::Logs::Setup).not_to have_received(:install)
        expect(logger).not_to have_received(:warn)
      end
    end

    describe '.broadcast_rails_logger' do
      let(:appender) { instance_double(PostHog::Rails::Logs::Appender) }

      it 'uses broadcast_to on Rails 7.1+ broadcast loggers' do
        logger = double('logger')
        allow(logger).to receive(:respond_to?).with(:broadcast_to).and_return(true)
        allow(logger).to receive(:broadcast_to)
        allow(Rails).to receive(:logger).and_return(logger)

        PostHog::Rails::Railtie.broadcast_rails_logger(appender)

        expect(logger).to have_received(:broadcast_to).with(appender)
      end

      it 'falls back to ActiveSupport::Logger.broadcast on older Rails' do
        logger = double('logger')
        allow(logger).to receive(:respond_to?).with(:broadcast_to).and_return(false)
        allow(logger).to receive(:extend)
        allow(Rails).to receive(:logger).and_return(logger)

        broadcast_module = Module.new
        allow(ActiveSupport::Logger).to receive(:respond_to?).with(:broadcast).and_return(true)
        allow(ActiveSupport::Logger).to receive(:broadcast).with(appender).and_return(broadcast_module)

        PostHog::Rails::Railtie.broadcast_rails_logger(appender)

        expect(logger).to have_received(:extend).with(broadcast_module)
      end
    end
  end
end
