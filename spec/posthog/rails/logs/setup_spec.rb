# frozen_string_literal: true

require 'spec_helper'
require 'rails'

$LOAD_PATH.unshift File.expand_path('../../../../posthog-rails/lib', __dir__)

require 'posthog/rails'

RSpec.describe PostHog::Rails::Logs::Setup do
  around do |example|
    previous_config = PostHog::Rails.config
    PostHog::Rails.config = PostHog::Rails::Configuration.new
    described_class.reset
    example.run
  ensure
    described_class.reset
    PostHog::Rails.config = previous_config
  end

  describe '.install' do
    context 'when the OpenTelemetry gems are missing' do
      before do
        allow(described_class).to receive(:require).and_wrap_original do |original, name, *rest|
          raise LoadError, "cannot load such file -- #{name}" if name.to_s.start_with?('opentelemetry')

          original.call(name, *rest)
        end
      end

      it 'no-ops and warns exactly once' do
        logger = instance_spy(Logger)
        PostHog::Logging.logger = logger

        expect(described_class.install).to be_nil
        described_class.install # idempotent; should not warn again

        expect(logger).to have_received(:warn).with(/OpenTelemetry gems are missing/).once
      end
    end

    context 'when no token can be resolved' do
      before do
        allow(described_class).to receive(:require_otel_gems).and_return(true)
        allow(ENV).to receive(:fetch).and_call_original
        allow(ENV).to receive(:fetch).with('POSTHOG_API_KEY', nil).and_return(nil)
      end

      it 'no-ops and warns about the missing token' do
        logger = instance_spy(Logger)
        PostHog::Logging.logger = logger

        expect(described_class.install).to be_nil
        expect(logger).to have_received(:warn).with(/no project token could be resolved/).once
      end
    end

    context 'when the core client is in test_mode' do
      before do
        allow(described_class).to receive(:require_otel_gems).and_return(true)
      end

      it 'skips the pipeline quietly so test suites do not emit real records' do
        logger = instance_spy(Logger)
        PostHog::Logging.logger = logger
        described_class.remember_client_options(api_key: 'phc_token', test_mode: true)

        expect(described_class.install).to be_nil
        expect(logger).not_to have_received(:warn)
      end
    end

    context 'when the OpenTelemetry gems are available' do
      let(:exporter_args) { {} }
      let(:resource_attrs) { {} }
      let(:otel_logger) { double('otel_logger') }
      let(:provider) { double('provider', add_log_record_processor: nil, logger: otel_logger) }

      before do
        allow(described_class).to receive(:require_otel_gems).and_return(true)

        resource_class = Class.new
        resource_class.define_singleton_method(:create) { |attrs| attrs }

        provider_double = provider
        captured_resource = resource_attrs
        provider_class = Class.new
        provider_class.define_singleton_method(:new) do |**kwargs|
          captured_resource.merge!(kwargs[:resource] || {})
          provider_double
        end

        captured = exporter_args
        exporter_class = Class.new
        exporter_class.define_singleton_method(:new) do |**kwargs|
          captured.merge!(kwargs)
          Object.new
        end

        processor_class = Class.new
        processor_class.define_singleton_method(:new) { |_exporter| Object.new }

        stub_const('OpenTelemetry::SDK::Resources::Resource', resource_class)
        stub_const('OpenTelemetry::SDK::Logs::LoggerProvider', provider_class)
        stub_const('OpenTelemetry::SDK::Logs::Export::BatchLogRecordProcessor', processor_class)
        stub_const('OpenTelemetry::Exporter::OTLP::Logs::LogsExporter', exporter_class)
      end

      it 'derives the OTLP endpoint and bearer token from the remembered init options' do
        described_class.remember_client_options(api_key: 'phc_token', host: 'https://us.i.posthog.com')

        appender = described_class.install

        expect(appender).to be_a(PostHog::Rails::Logs::Appender)
        expect(exporter_args[:endpoint]).to eq('https://us.i.posthog.com/i/v1/logs')
        expect(exporter_args[:headers]).to eq('Authorization' => 'Bearer phc_token')
      end

      it 'stamps telemetry.sdk.name so PostHog attributes the records to the Ruby SDK' do
        described_class.remember_client_options(api_key: 'phc_token', host: 'https://us.i.posthog.com')

        described_class.install

        expect(resource_attrs['telemetry.sdk.name']).to eq('posthog-ruby')
      end

      it 'supports string-keyed init options and strips a trailing slash from the host' do
        described_class.remember_client_options('api_key' => 'phc_token', 'host' => 'https://eu.i.posthog.com/')

        described_class.install

        expect(exporter_args[:endpoint]).to eq('https://eu.i.posthog.com/i/v1/logs')
        expect(exporter_args[:headers]).to eq('Authorization' => 'Bearer phc_token')
      end

      it 'falls back to ENV for token and host when no init options were captured' do
        allow(ENV).to receive(:fetch).and_call_original
        allow(ENV).to receive(:fetch).with('POSTHOG_API_KEY', nil).and_return('phc_env')
        allow(ENV).to receive(:fetch).with('POSTHOG_HOST', nil).and_return('https://eu.i.posthog.com')

        described_class.install

        expect(exporter_args[:headers]).to eq('Authorization' => 'Bearer phc_env')
        expect(exporter_args[:endpoint]).to eq('https://eu.i.posthog.com/i/v1/logs')
      end

      it 'is idempotent and returns the same appender' do
        described_class.remember_client_options(api_key: 'phc_token', host: 'https://us.i.posthog.com')

        first = described_class.install
        expect(described_class.install).to be(first)
      end
    end
  end

  describe '.shutdown' do
    it 'passes a two-second shutdown budget to the provider' do
      provider = double('provider')
      described_class.instance_variable_set(:@provider, provider)
      expect(provider).to receive(:shutdown).with(timeout: 2)

      described_class.shutdown
    end

    it 'forwards an explicit timeout to the provider' do
      provider = double('provider')
      described_class.instance_variable_set(:@provider, provider)
      expect(provider).to receive(:shutdown).with(timeout: 1.5)

      described_class.shutdown(timeout: 1.5)
    end

    it 'does not raise when the provider and the logger both raise' do
      provider = double('provider')
      allow(provider).to receive(:shutdown).and_raise('export failed')
      described_class.instance_variable_set(:@provider, provider)
      logger = instance_double(Logger)
      allow(logger).to receive(:warn).and_raise('closed stream')
      PostHog::Logging.logger = logger

      expect { described_class.shutdown }.not_to raise_error
      expect(provider).to have_received(:shutdown)
    end
  end

  describe '.build_rate_limiter' do
    let(:config) { PostHog::Rails.config }

    def build
      described_class.send(:build_rate_limiter, config)
    end

    it 'builds a limiter with the default cap' do
      expect(build.limit).to eq(PostHog::Rails::Configuration::DEFAULT_LOGS_MAX_RECORDS_PER_MINUTE)
    end

    it 'coerces numeric strings (e.g. from ENV)' do
      config.logs_max_records_per_minute = '3000'

      expect(build.limit).to eq(3000)
    end

    it 'returns nil for nil, zero, and negative values without warning' do
      logger = instance_spy(Logger)
      PostHog::Logging.logger = logger

      [nil, 0, -1, '0'].each do |value|
        config.logs_max_records_per_minute = value
        expect(build).to be_nil
      end

      expect(logger).not_to have_received(:warn)
    end

    it 'warns and falls back to the default cap for unparseable values' do
      logger = instance_spy(Logger)
      PostHog::Logging.logger = logger
      config.logs_max_records_per_minute = 'lots'

      expect(build.limit).to eq(PostHog::Rails::Configuration::DEFAULT_LOGS_MAX_RECORDS_PER_MINUTE)
      expect(logger).to have_received(:warn).with(/"lots" is not a number/)
    end
  end

  describe '.resolve_level' do
    def resolve(level)
      described_class.send(:resolve_level, level)
    end

    it 'resolves valid symbols, strings, and integers without warning' do
      logger = instance_spy(Logger)
      PostHog::Logging.logger = logger

      expect(resolve(:warn)).to eq(Logger::WARN)
      expect(resolve('error')).to eq(Logger::ERROR)
      expect(resolve(Logger::INFO)).to eq(Logger::INFO)
      expect(resolve(nil)).to be_nil

      expect(logger).not_to have_received(:warn)
    end

    it 'warns naming the bad value and falls back to nil for unknown levels' do
      logger = instance_spy(Logger)
      PostHog::Logging.logger = logger

      expect(resolve(:warning)).to be_nil
      expect(logger).to have_received(:warn).with(/Invalid logs_level :warning.*:debug, :info, :warn/)
    end

    # const_get would otherwise resolve these to non-severity values (Logger's
    # own VERSION/SEV_LABEL, or inherited top-level constants like ENV/ARGV),
    # which would later break the severity comparison at log time.
    %i[version sev_label env argv stdout].each do |colliding|
      it "rejects #{colliding.inspect}, which collides with a non-severity constant" do
        logger = instance_spy(Logger)
        PostHog::Logging.logger = logger

        expect(resolve(colliding)).to be_nil
        expect(logger).to have_received(:warn).with(/Invalid logs_level/)
      end
    end
  end
end
