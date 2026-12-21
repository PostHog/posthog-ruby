# frozen_string_literal: true

require 'spec_helper'

# MockCacheProvider is scoped outside PostHog module to avoid polluting the production namespace.
class MockCacheProvider
  attr_accessor :stored_data, :should_fetch_return_value,
                :should_fetch_error, :get_error, :on_received_error, :shutdown_error
  attr_reader :get_call_count, :should_fetch_call_count, :on_received_call_count, :shutdown_call_count

  def initialize
    @stored_data = nil
    @should_fetch_return_value = true
    @get_call_count = 0
    @should_fetch_call_count = 0
    @on_received_call_count = 0
    @shutdown_call_count = 0
    @should_fetch_error = nil
    @get_error = nil
    @on_received_error = nil
    @shutdown_error = nil
  end

  def flag_definitions
    @get_call_count += 1
    raise @get_error if @get_error

    @stored_data
  end

  def should_fetch_flag_definitions?
    @should_fetch_call_count += 1
    raise @should_fetch_error if @should_fetch_error

    @should_fetch_return_value
  end

  def on_flag_definitions_received(data)
    @on_received_call_count += 1
    raise @on_received_error if @on_received_error

    @stored_data = data
  end

  def shutdown
    @shutdown_call_count += 1
    raise @shutdown_error if @shutdown_error
  end
end

module PostHog
  describe FlagDefinitionCacheProvider do
    describe '.validate!' do
      it 'passes for a complete provider' do
        provider = MockCacheProvider.new
        expect { FlagDefinitionCacheProvider.validate!(provider) }.not_to raise_error
      end

      it 'raises ArgumentError for an object missing all methods' do
        provider = Object.new
        expect { FlagDefinitionCacheProvider.validate!(provider) }.to raise_error(
          ArgumentError,
          /missing required methods.*(flag_definitions|should_fetch|on_flag|shutdown)/
        )
      end

      it 'raises ArgumentError listing only the missing methods' do
        provider = Object.new
        def provider.flag_definitions; end
        def provider.shutdown; end

        expect { FlagDefinitionCacheProvider.validate!(provider) }.to raise_error(ArgumentError) do |error|
          # Extract and parse the missing methods list
          missing_str = error.message.split('missing required methods: ').last.split('.').first
          missing_methods = missing_str.split(', ').map(&:strip)
          expect(missing_methods).to include('should_fetch_flag_definitions?')
          expect(missing_methods).to include('on_flag_definitions_received')
          # Verify the implemented methods are NOT listed as missing
          expect(missing_methods).not_to include('flag_definitions')
          expect(missing_methods).not_to include('shutdown')
        end
      end
    end
  end

  describe 'flag definition cache integration' do
    let(:provider) { MockCacheProvider.new }
    let(:local_eval_url) { 'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true' }

    # Sample flag data with string keys (simulating JSON deserialization from cache)
    let(:sample_flags_data) do
      {
        'flags' => [
          {
            'id' => 1,
            'key' => 'test-flag',
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [
                    { 'key' => 'region', 'operator' => 'exact', 'value' => ['USA'], 'type' => 'person' }
                  ],
                  'rollout_percentage' => 100
                }
              ]
            }
          },
          { 'id' => 2, 'key' => 'disabled-flag', 'active' => false, 'filters' => {} }
        ],
        'group_type_mapping' => { '0' => 'company', '1' => 'project' },
        'cohorts' => { '1' => { 'type' => 'AND', 'values' => [] } }
      }
    end

    def create_client_with_cache(provider:, stub_api: true)
      if stub_api
        stub_request(:get, local_eval_url)
          .to_return(status: 200, body: sample_flags_data.to_json)
      end
      Client.new(
        api_key: API_KEY,
        personal_api_key: API_KEY,
        test_mode: true,
        flag_definition_cache_provider: provider
      )
    end

    def get_poller(client)
      client.instance_variable_get(:@feature_flags_poller)
    end

    describe 'cache consumers without a secret key' do
      let(:definitions_request) do
        stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)
      end
      let(:flags_request) do
        stub_request(:post, 'https://us.i.posthog.com/flags/?v=2')
          .to_return(status: 200, body: { featureFlags: {} }.to_json)
      end
      let(:disabled_flags_data) do
        sample_flags_data.merge('flags' => sample_flags_data['flags'].map { |flag| flag.merge('active' => false) })
      end

      before do
        definitions_request
        flags_request
        provider.should_fetch_return_value = false
        provider.stored_data = sample_flags_data
      end

      after do
        @client&.shutdown
        expect(definitions_request).not_to have_been_requested
        expect(flags_request).not_to have_been_requested
        expect(provider.should_fetch_call_count).to eq(0)
        expect(provider.on_received_call_count).to eq(0)
      end

      def build_cache_consumer(**opts)
        @client = Client.new(
          api_key: API_KEY,
          test_mode: true,
          flag_definition_cache_provider: provider,
          **opts
        )
      end

      def cached_flag_value(client, only_evaluate_locally: false)
        client.evaluate_flags(
          'some-user',
          flag_keys: ['test-flag'],
          person_properties: { 'region' => 'USA' },
          only_evaluate_locally: only_evaluate_locally
        ).get_flag('test-flag')
      end

      it 'loads cached definitions at construction and evaluates through public entry points' do
        expect(provider).not_to receive(:should_fetch_flag_definitions?)
        expect(provider).to receive(:flag_definitions).and_call_original
        client = build_cache_consumer

        expect(client.feature_flags_loaded?).to be(true)
        expect(cached_flag_value(client)).to be(true)
        expect(client.get_feature_flag('disabled-flag', 'some-user')).to be(false)
        expect(client.get_feature_flag('test-flag', 'some-user', person_properties: { region: 'USA' })).to be(true)
        expect(client.get_all_flags('some-user', person_properties: { region: 'USA' }))
          .to eq('test-flag' => true, 'disabled-flag' => false)
        expect(provider.get_call_count).to eq(1)
        expect(provider.on_received_call_count).to eq(0)
      end

      it 'refreshes definitions synchronously through public reload' do
        client = build_cache_consumer
        expect(cached_flag_value(client)).to be(true)
        provider.stored_data = disabled_flags_data

        client.reload_feature_flags

        expect(provider.get_call_count).to eq(2)
        expect(cached_flag_value(client)).to be(false)
      end

      it 'refreshes cached definitions through the existing polling task and stops on shutdown' do
        stub_const('PostHog::Defaults::FeatureFlags::MIN_POLLING_INTERVAL_SECONDS', 0)
        client = build_cache_consumer(feature_flags_polling_interval: 0.05)
        provider.stored_data = disabled_flags_data

        eventually { expect(cached_flag_value(client)).to be(false) }
        expect(provider.get_call_count).to be >= 2
        client.shutdown
        expect(provider.shutdown_call_count).to eq(1)
        expect(get_poller(client).instance_variable_get(:@task).running?).to be(false)
      end

      it 'loads cached definitions on the background thread when async loading is enabled' do
        release = Queue.new
        started = Queue.new
        fetch_thread = nil
        allow(provider).to receive(:flag_definitions) do
          fetch_thread = Thread.current
          started << true
          release.pop
          sample_flags_data
        end
        client = build_cache_consumer(feature_flags_async_load: true)
        eventually { expect(started).not_to be_empty }

        expect(client.feature_flags_loaded?).to be(false)
        expect(cached_flag_value(client, only_evaluate_locally: true)).to be_nil
        expect(fetch_thread).not_to eq(Thread.current)
        release << true
        eventually { expect(client.feature_flags_loaded?).to be(true) }
        expect(cached_flag_value(client)).to be(true)
      ensure
        release&.close
      end

      it 'retries loading on first evaluation after an initial cache miss' do
        provider.stored_data = nil
        client = build_cache_consumer
        expect(client.feature_flags_loaded?).to be(false)
        provider.stored_data = sample_flags_data

        expect(cached_flag_value(client)).to be(true)
        expect(client.feature_flags_loaded?).to be(true)
        expect(provider.get_call_count).to eq(2)
      end

      {
        'cache miss' => proc { |cache| cache.stored_data = nil },
        'cache read failure' => proc { |cache| cache.get_error = RuntimeError.new('Redis timeout') },
        'malformed cache' => proc { |cache| cache.stored_data = { 'flags' => 'invalid' } },
        'cache without flags' => proc { |cache| cache.stored_data = {} }
      }.each do |scenario, configure_provider|
        it "skips direct fetches without an auth warning on an initial #{scenario}" do
          configure_provider.call(provider)
          expect(Logging.logger).not_to receive(:warn).with(/secret_key/)
          client = build_cache_consumer

          expect(client.feature_flags_loaded?).to be(false)
          expect(provider.get_call_count).to eq(1)
          expect(provider.on_received_call_count).to eq(0)
        end

        it "preserves the last snapshot on reload after a #{scenario}" do
          provider.stored_data = sample_flags_data.merge('property_matching_version' => 2)
          client = build_cache_consumer
          configure_provider.call(provider)
          reads_before_reload = provider.get_call_count

          client.reload_feature_flags

          expect(client.feature_flags_loaded?).to be(true)
          expect(cached_flag_value(client)).to be(true)
          expect(get_poller(client)._evaluation_snapshot[:property_matching_version]).to eq(2)
          expect(provider.get_call_count).to eq(reads_before_reload + 1)
          expect(provider.on_received_call_count).to eq(0)
        end
      end

      it 'logs a cache miss at debug level only' do
        provider.stored_data = nil
        expect(Logging.logger).not_to receive(:warn)
        expect(Logging.logger).not_to receive(:error)
        client = build_cache_consumer

        expect(client.feature_flags_loaded?).to be(false)
      end

      {
        'cache read failure' => proc { |cache| cache.get_error = RuntimeError.new('Redis timeout') },
        'malformed cache' => proc { |cache| cache.stored_data = { 'flags' => 'invalid' } }
      }.each do |scenario, configure_provider|
        it "logs the provider error on a #{scenario}" do
          configure_provider.call(provider)
          expect(Logging.logger).to receive(:error).with(/Cache provider get error/)
          build_cache_consumer
        end
      end

      {
        'positive fetch decision' => proc { |cache| cache.should_fetch_return_value = true },
        'fetch decision failure' => proc { |cache| cache.should_fetch_error = RuntimeError.new('Redis unavailable') }
      }.each do |scenario, configure_provider|
        it "reads cached definitions without consulting a provider with a #{scenario}" do
          configure_provider.call(provider)
          client = build_cache_consumer

          expect(cached_flag_value(client)).to be(true)
          provider.stored_data = disabled_flags_data
          client.reload_feature_flags

          expect(cached_flag_value(client)).to be(false)
          expect(provider.get_call_count).to eq(2)
        end
      end

      [nil, '', '   '].each do |key|
        it "reads the cache when privileged keys normalize to nil from #{key.inspect}" do
          provider.should_fetch_return_value = true
          client = build_cache_consumer(secret_key: key, personal_api_key: key)

          expect(client.feature_flags_loaded?).to be(true)
          expect(cached_flag_value(client)).to be(true)
          expect(provider.get_call_count).to eq(1)
        end
      end

      it 'hydrates matching metadata and resets to legacy when a fresh snapshot omits the version' do
        data = sample_flags_data.merge('property_matching_version' => 2)
        data['flags'] = [{
          'key' => 'versioned-flag', 'active' => true,
          'filters' => { 'groups' => [{ 'properties' => [{ 'key' => 'value', 'value' => false }] }] }
        }]
        provider.stored_data = data
        client = build_cache_consumer
        expect(client.get_feature_flag('versioned-flag', 'user', person_properties: { value: 'banana' })).to be(false)

        provider.stored_data = data.except('property_matching_version')
        client.reload_feature_flags

        expect(client.get_feature_flag('versioned-flag', 'user', person_properties: { value: 'banana' })).to be(true)
      end

      it 'does not consult the provider without a project API key' do
        client = build_cache_consumer(api_key: nil)
        client.reload_feature_flags

        expect(client.feature_flags_loaded?).to be(false)
        expect(provider.should_fetch_call_count).to eq(0)
        expect(provider.get_call_count).to eq(0)
      end

      it 'keeps local evaluation disabled without either a secret key or a provider' do
        client = build_cache_consumer(flag_definition_cache_provider: nil)
        client.reload_feature_flags

        expect(client.feature_flags_loaded?).to be(false)
        expect(cached_flag_value(client, only_evaluate_locally: true)).to be_nil
        expect(get_poller(client).instance_variable_get(:@task).running?).to be(false)
      end
    end

    describe 'shared fetch leadership' do
      it 'lets a keyed publisher refresh while a keyless reader uses the same cache' do
        reader_provider = provider
        publisher_provider = MockCacheProvider.new
        shared_data = sample_flags_data
        leader = nil
        [reader_provider, publisher_provider].each do |cache|
          allow(cache).to receive(:flag_definitions).and_wrap_original do |method|
            method.call
            shared_data
          end
          allow(cache).to receive(:should_fetch_flag_definitions?).and_wrap_original do |method|
            method.call
            leader ||= cache
            leader == cache
          end
        end
        allow(publisher_provider).to receive(:on_flag_definitions_received).and_wrap_original do |method, data|
          method.call(data)
          shared_data = JSON.parse(JSON.dump(data))
        end
        definition_request = stub_request(:get, local_eval_url)
                             .to_return(status: 200, body: sample_flags_data.to_json)
        reader = Client.new(api_key: API_KEY, test_mode: true, flag_definition_cache_provider: reader_provider)
        publisher = Client.new(
          api_key: API_KEY, secret_key: API_KEY, test_mode: true,
          flag_definition_cache_provider: publisher_provider
        )
        expect(leader).to eq(publisher_provider)
        expect(definition_request).to have_been_requested.once

        updated_data = sample_flags_data.merge(
          'flags' => sample_flags_data['flags'].map { |flag| flag.merge('active' => false) },
          'property_matching_version' => 2, 'minimal_flag_called_events' => true
        )
        stub_request(:get, local_eval_url).to_return(status: 200, body: updated_data.to_json)
        reader.reload_feature_flags
        publisher.reload_feature_flags
        reader.reload_feature_flags

        expect(reader.get_feature_flag('test-flag', 'user', only_evaluate_locally: true)).to be(false)
        expect(publisher.get_feature_flag('test-flag', 'user', only_evaluate_locally: true)).to be(false)
        expect(reader_provider.should_fetch_call_count).to eq(0)
        expect(reader_provider.on_received_call_count).to eq(0)
        expect(reader_provider.get_call_count).to eq(3)
        expect(publisher_provider.should_fetch_call_count).to eq(2)
        expect(publisher_provider.on_received_call_count).to eq(2)
        snapshot = get_poller(reader)._evaluation_snapshot
        expect(snapshot[:property_matching_version]).to eq(2)
        expect(snapshot[:minimal_flag_called_events]).to be(true)
        expect(snapshot[:group_type_mapping][:'0']).to eq('company')
        expect(snapshot[:cohorts][:'1'][:type]).to eq('AND')
      ensure
        reader&.shutdown
        publisher&.shutdown
      end
    end

    describe 'cache initialization' do
      it 'uses cached data when should_fetch? returns false and cache has data' do
        provider.should_fetch_return_value = false
        provider.stored_data = sample_flags_data

        # The initial load_feature_flags call should use cache, not API
        stub = stub_request(:get, local_eval_url)
               .to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider, stub_api: false)

        # API should not have been called (initial load uses cache)
        expect(stub).not_to have_been_requested

        poller = get_poller(client)
        expect(poller.instance_variable_get(:@feature_flags).length).to eq(2)
        expect(provider.get_call_count).to be >= 1
      end

      it 'fetches from API when should_fetch? returns true' do
        provider.should_fetch_return_value = true

        stub = stub_request(:get, local_eval_url)
               .to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider, stub_api: false)

        expect(stub).to have_been_requested
        poller = get_poller(client)
        expect(poller.instance_variable_get(:@feature_flags).length).to eq(2)
      end

      it 'uses emergency fallback when cache is empty and no flags loaded' do
        provider.should_fetch_return_value = false
        provider.stored_data = nil # Cache empty

        stub = stub_request(:get, local_eval_url)
               .to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider, stub_api: false)

        # Should have fallen back to API
        expect(stub).to have_been_requested
        poller = get_poller(client)
        expect(poller.instance_variable_get(:@feature_flags).length).to eq(2)
      end

      it 'preserves existing flags when cache returns nil but flags already loaded' do
        provider.should_fetch_return_value = true

        stub = stub_request(:get, local_eval_url)
               .to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider, stub_api: false)

        poller = get_poller(client)
        expect(poller.instance_variable_get(:@feature_flags).length).to eq(2)

        # Now simulate: should_fetch false, cache nil, but flags already loaded
        provider.should_fetch_return_value = false
        provider.stored_data = nil

        poller.send(:_load_feature_flags)
        # Flags should be preserved (no emergency fallback since definitions are loaded)
        expect(poller.instance_variable_get(:@feature_flags).length).to eq(2)
        # API should have been called only once (during init), not during the second load
        expect(stub).to have_been_requested.once
      end
    end

    describe 'fetch coordination' do
      it 'calls should_fetch? before each poll cycle' do
        provider.should_fetch_return_value = true

        stub_request(:get, local_eval_url)
          .to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider)

        initial_count = provider.should_fetch_call_count

        poller = get_poller(client)
        poller.send(:_load_feature_flags)

        expect(provider.should_fetch_call_count).to eq(initial_count + 1)
      end

      it 'stores data in cache after API fetch' do
        provider.should_fetch_return_value = true

        stub_request(:get, local_eval_url)
          .to_return(status: 200, body: sample_flags_data.to_json)
        create_client_with_cache(provider: provider)

        expect(provider.on_received_call_count).to be >= 1
        expect(provider.stored_data).not_to be_nil
        expect(provider.stored_data[:flags].length).to eq(2)
        expect(provider.stored_data[:group_type_mapping]).to be_a(Hash)
        expect(provider.stored_data[:cohorts]).to be_a(Hash)
      end

      it 'does not call on_flag_definitions_received when cache is used' do
        provider.should_fetch_return_value = true

        stub_request(:get, local_eval_url)
          .to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider)

        initial_on_received_count = provider.on_received_call_count

        # Now use cache
        provider.should_fetch_return_value = false

        poller = get_poller(client)
        poller.send(:_load_feature_flags)

        expect(provider.on_received_call_count).to eq(initial_on_received_count)
      end

      it 'does not update cache on 304 Not Modified' do
        provider.should_fetch_return_value = true

        # First call: return flags
        stub_request(:get, local_eval_url)
          .to_return(
            { status: 200, body: sample_flags_data.to_json, headers: { 'ETag' => 'abc123' } },
            { status: 304, body: '', headers: { 'ETag' => 'abc123' } }
          )
        client = create_client_with_cache(provider: provider, stub_api: false)

        on_received_after_init = provider.on_received_call_count

        # Second call: 304
        poller = get_poller(client)
        poller.send(:_load_feature_flags)

        expect(provider.on_received_call_count).to eq(on_received_after_init)
      end
    end

    describe 'error handling' do
      it 'defaults to fetching from API when should_fetch? raises' do
        provider.should_fetch_error = RuntimeError.new('Redis connection error')

        stub = stub_request(:get, local_eval_url)
               .to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider, stub_api: false)

        expect(stub).to have_been_requested
        poller = get_poller(client)
        expect(poller.instance_variable_get(:@feature_flags).length).to eq(2)
      end

      {
        'cache read failure' => proc { |cache| cache.get_error = RuntimeError.new('Redis timeout') },
        'cache read NotImplementedError' => proc { |cache| cache.get_error = NotImplementedError.new('todo') },
        'malformed cache' => proc { |cache| cache.stored_data = { 'flags' => 'invalid' } }
      }.each do |scenario, configure_provider|
        it "keeps loaded definitions without a direct fetch on a #{scenario}" do
          provider.should_fetch_return_value = true
          stub = stub_request(:get, local_eval_url)
                 .to_return(status: 200, body: sample_flags_data.to_json)
          client = create_client_with_cache(provider: provider, stub_api: false)
          expect(stub).to have_been_requested.once

          provider.should_fetch_return_value = false
          configure_provider.call(provider)
          expect(Logging.logger).to receive(:error).with(/Cache provider get error/)
          client.reload_feature_flags

          expect(stub).to have_been_requested.once
          expect(client.feature_flags_loaded?).to be(true)
          expect(get_poller(client).instance_variable_get(:@feature_flags).length).to eq(2)
        end
      end

      it 'does not fetch again on a cache miss once a project with zero flags is loaded' do
        provider.should_fetch_return_value = true
        stub = stub_request(:get, local_eval_url)
               .to_return(status: 200, body: { flags: [], group_type_mapping: {}, cohorts: {} }.to_json)
        client = create_client_with_cache(provider: provider, stub_api: false)
        expect(client.feature_flags_loaded?).to be(true)

        provider.should_fetch_return_value = false
        provider.stored_data = nil
        client.reload_feature_flags

        expect(stub).to have_been_requested.once
      end

      it 'falls back to API fetch when flag_definitions raises before any definitions load' do
        provider.should_fetch_return_value = false
        provider.get_error = RuntimeError.new('Redis timeout')

        stub = stub_request(:get, local_eval_url)
               .to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider, stub_api: false)

        expect(stub).to have_been_requested
        poller = get_poller(client)
        expect(poller.instance_variable_get(:@feature_flags).length).to eq(2)
      end

      it 'keeps flags in memory when on_flag_definitions_received raises' do
        provider.should_fetch_return_value = true
        provider.on_received_error = RuntimeError.new('Redis write error')

        stub_request(:get, local_eval_url)
          .to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider)

        poller = get_poller(client)
        expect(poller.instance_variable_get(:@feature_flags).length).to eq(2)
      end

      it 'continues shutdown when provider shutdown raises' do
        provider.should_fetch_return_value = true
        provider.shutdown_error = RuntimeError.new('Redis error')

        stub_request(:get, local_eval_url)
          .to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider)

        expect { client.shutdown }.not_to raise_error
        expect(provider.shutdown_call_count).to eq(1)
      end

      context 'when a provider method raises an error outside StandardError' do
        before { allow(Logging.logger).to receive(:error) }

        it 'fetches from the API when should_fetch? raises NotImplementedError' do
          provider.should_fetch_error = NotImplementedError.new('not yet')
          stub = stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)

          client = create_client_with_cache(provider: provider, stub_api: false)

          expect(stub).to have_been_requested.once
          expect(client.feature_flags_loaded?).to be(true)
          expect(Logging.logger).to have_received(:error)
            .with('[FEATURE FLAGS] Cache provider should_fetch error: NotImplementedError: not yet')
        end

        it 'treats a flag_definitions NotImplementedError as a cache miss' do
          provider.should_fetch_return_value = false
          provider.get_error = NotImplementedError.new('not yet')
          stub = stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)

          client = create_client_with_cache(provider: provider, stub_api: false)

          expect(stub).to have_been_requested.once
          expect(client.feature_flags_loaded?).to be(true)
          expect(Logging.logger).to have_received(:error)
            .with('[FEATURE FLAGS] Cache provider get error: NotImplementedError: not yet')
        end

        it 'keeps fetched flags in memory when on_flag_definitions_received raises NotImplementedError' do
          provider.on_received_error = NotImplementedError.new('not yet')

          client = create_client_with_cache(provider: provider)

          expect(get_poller(client).instance_variable_get(:@feature_flags).length).to eq(2)
          expect(Logging.logger).to have_received(:error)
            .with('[FEATURE FLAGS] Cache provider store error: NotImplementedError: not yet')
        end

        it 'still flushes queued events when provider shutdown raises NotImplementedError' do
          provider.shutdown_error = NotImplementedError.new('not yet')
          client = create_client_with_cache(provider: provider)
          expect(client).to receive(:flush).and_call_original

          expect { client.shutdown }.not_to raise_error
          expect(provider.shutdown_call_count).to eq(1)
          expect(Logging.logger).to have_received(:error)
            .with('[FEATURE FLAGS] Cache provider shutdown error: NotImplementedError: not yet')
        end

        it 'keeps the original error as the cause' do
          client = create_client_with_cache(provider: provider)
          provider.get_error = LoadError.new('cannot load redis')

          expect { get_poller(client).send(:_call_cache_provider, :flag_definitions) }.to raise_error(
            FeatureFlagsPoller::CacheProviderCallError, 'LoadError: cannot load redis'
          ) { |error| expect(error.cause).to be(provider.get_error) }
        end

        [SystemExit.new(1), Interrupt.new, SignalException.new('TERM'), NoMemoryError.new('oom'),
         SystemStackError.new('deep')].each do |error|
          it "contains #{error.class} as a provider error" do
            client = create_client_with_cache(provider: provider)
            provider.get_error = error

            expect { get_poller(client).send(:_call_cache_provider, :flag_definitions) }.to raise_error(
              FeatureFlagsPoller::CacheProviderCallError, /\A#{error.class}/
            ) { |raised| expect(raised.cause).to be(error) }
          end
        end

        it 'keeps loaded definitions and stays usable when a provider read raises SystemExit' do
          client = create_client_with_cache(provider: provider)
          provider.should_fetch_return_value = false
          provider.get_error = SystemExit.new(1)

          expect { client.reload_feature_flags }.not_to raise_error
          expect(get_poller(client).instance_variable_get(:@feature_flags).length).to eq(2)
          expect(Logging.logger).to have_received(:error).with(/Cache provider get error: SystemExit/)
        end

        it 'logs an error the provider raises after the SDK stopped waiting, without raising it anywhere' do
          stub_const('PostHog::FeatureFlagsPoller::CACHE_PROVIDER_CALL_TIMEOUT_SECONDS', 0.05)
          client = create_client_with_cache(provider: provider)
          release = Queue.new
          allow(provider).to receive(:flag_definitions) do
            release.pop
            raise SystemExit, 1
          end

          expect { get_poller(client).send(:_call_cache_provider, :flag_definitions) }
            .to raise_error(FeatureFlagsPoller::CacheProviderCallError, /did not return/)
          expect do
            release << true
            sleep 0.3
          end.not_to raise_error
          expect(Logging.logger).to have_received(:error)
            .with(/Cache provider flag_definitions failed after the SDK stopped waiting: SystemExit/)
        end

        it 'logs a fatal error raised by provider shutdown after the client stopped waiting' do
          client = create_client_with_cache(provider: provider)
          release = Queue.new
          allow(provider).to receive(:shutdown) do
            release.pop
            raise NoMemoryError, 'late'
          end

          get_poller(client).shutdown_poller(timeout: 0.05)
          expect do
            release << true
            sleep 0.3
          end.not_to raise_error
          expect(Logging.logger).to have_received(:error).with(/Cache provider shutdown error: NoMemoryError: late/)
        end
      end
    end

    describe 'cache provider call time limit' do
      # Blocks the named provider methods until released.
      let(:hanging_provider_class) do
        Class.new(MockCacheProvider) do
          attr_reader :release, :started

          def initialize(*hanging_methods)
            super()
            @hanging_methods = hanging_methods
            @release = Queue.new
            @started = Queue.new
            @running = 0
            @max_running = 0
            @lock = Mutex.new
          end

          attr_accessor :hanging_methods
          attr_reader :max_running

          %i[flag_definitions should_fetch_flag_definitions? on_flag_definitions_received shutdown].each do |name|
            define_method(name) do |*args|
              @lock.synchronize { @max_running = [@max_running, @running += 1].max }
              begin
                if @hanging_methods.include?(name)
                  @started << name
                  @release.pop
                end
                super(*args)
              ensure
                @lock.synchronize { @running -= 1 }
              end
            end
          end
        end
      end

      before do
        stub_const('PostHog::FeatureFlagsPoller::CACHE_PROVIDER_CALL_TIMEOUT_SECONDS', 0.2)
        allow(Logging.logger).to receive(:error)
      end

      after { hanging&.release&.close }

      let(:hanging) { nil }

      def timed
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        yield
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      end

      it 'does not inherit a running provider call across a fork' do
        provider = MockCacheProvider.new
        provider.should_fetch_return_value = false
        provider.stored_data = sample_flags_data
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)
        # As the parent looks while a provider call is running when it forks.
        poller.instance_variable_set(:@cache_provider_call_running, Object.new)
        allow(Process).to receive(:pid).and_return(Process.pid + 1)
        calls = provider.get_call_count

        client.reload_feature_flags

        expect(provider.get_call_count).to eq(calls + 1)
        expect(Logging.logger).not_to have_received(:error).with(/earlier cache provider call/)
      end

      it 'waits for a provider call that is still within its time limit' do
        provider = MockCacheProvider.new
        provider.should_fetch_return_value = false
        provider.stored_data = sample_flags_data
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)
        stub = stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)
        started = Queue.new
        release = Queue.new
        decisions = 0
        decisions_lock = Mutex.new
        allow(provider).to receive(:should_fetch_flag_definitions?).and_wrap_original do |original|
          first = decisions_lock.synchronize { (decisions += 1) == 1 }
          if first
            started << true
            release.pop(timeout: 2)
          end
          original.call
        end

        slow = Thread.new { poller.send(:_load_feature_flags) }
        started.pop(timeout: 2)
        overlapping = Thread.new { poller.send(:_load_feature_flags) }
        sleep 0.05
        release << true
        [slow, overlapping].each { |thread| thread.join(2) }

        expect(decisions).to eq(2)
        expect(stub).not_to have_been_requested
        expect(Logging.logger).not_to have_received(:error).with(/should_fetch error/)
      end

      it 'does not mark a newer provider call as stuck when an older caller times out' do
        provider = MockCacheProvider.new
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)
        newer = Object.new
        poller.instance_variable_set(:@cache_provider_call_running, newer)
        stale = Object.new

        poller.send(:_abandon_cache_provider_call, stale, Thread::Queue.new)
        poller.send(:_release_cache_provider_call, stale)

        expect(poller.instance_variable_get(:@cache_provider_call_running)).to be(newer)
        expect(poller.instance_variable_get(:@cache_provider_call_abandoned)).to be(false)

        poller.send(:_abandon_cache_provider_call, newer, Thread::Queue.new)
        expect(poller.instance_variable_get(:@cache_provider_call_abandoned)).to be(true)
      end

      it 'resets the inherited provider call state once when threads race after a fork' do
        provider = MockCacheProvider.new
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)
        poller.instance_variable_set(:@cache_provider_call_running, Object.new)
        allow(Process).to receive(:pid).and_return(Process.pid + 1)
        mutexes = Queue.new

        threads = Array.new(8) do
          Thread.new do
            poller.send(:_forget_parent_cache_provider_call)
            mutexes << poller.instance_variable_get(:@cache_provider_call_mutex)
          end
        end
        threads.each(&:join)

        expect(Array.new(8) { mutexes.pop }.uniq.size).to eq(1)
        expect(poller.instance_variable_get(:@cache_provider_call_running)).to be_nil
      end

      it 'treats a call as stuck when its caller is interrupted while waiting' do
        # Long enough that a later call waiting out the stuck one would be noticed.
        stub_const('PostHog::FeatureFlagsPoller::CACHE_PROVIDER_CALL_TIMEOUT_SECONDS', 5)
        provider = MockCacheProvider.new
        provider.should_fetch_return_value = false
        provider.stored_data = sample_flags_data
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)
        release = Queue.new
        allow(provider).to receive(:flag_definitions) { release.pop(timeout: 5) }

        expect { Timeout.timeout(0.05) { poller.send(:_call_cache_provider, :flag_definitions) } }
          .to raise_error(Timeout::Error)

        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        expect { poller.send(:_call_cache_provider, :flag_definitions) }
          .to raise_error(FeatureFlagsPoller::CacheProviderCallError, /earlier cache provider call/)
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1
        release << true
      end

      it 'does not leave the slot claimed when interrupted before the worker starts' do
        stub_const('PostHog::FeatureFlagsPoller::CACHE_PROVIDER_CALL_TIMEOUT_SECONDS', 5)
        provider = MockCacheProvider.new
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)
        claimed = Queue.new
        resume = Queue.new
        allow(poller).to receive(:_start_cache_provider_call).and_wrap_original do |original, *args|
          claimed << true
          # Busy-wait, so an interrupt that is let through lands here, after the claim and before the worker exists.
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
          sleep 0.001 while resume.empty? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          original.call(*args)
        end

        # Not a StandardError, like the exception Timeout.timeout raises from a block without a custom class.
        interrupt = Class.new(Exception) # rubocop:disable Lint/InheritException
        caller_thread = Thread.new do
          poller.send(:_call_cache_provider, :flag_definitions)
        rescue interrupt, StandardError
          nil
        end
        caller_thread.report_on_exception = false
        claimed.pop(timeout: 2)
        caller_thread.raise(interrupt)
        resume << true
        caller_thread.join(2)
        allow(poller).to receive(:_start_cache_provider_call).and_call_original
        # The interrupted call still started its worker, which frees the slot once the read returns.
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
        sleep 0.01 while poller.instance_variable_get(:@cache_provider_call_running) &&
                         Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        expect(poller.instance_variable_get(:@cache_provider_call_running)).to be_nil

        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        expect { poller.send(:_call_cache_provider, :flag_definitions) }.not_to raise_error
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1
      end

      it 'lets a provider bound its own work with Timeout.timeout' do
        stub_const('PostHog::FeatureFlagsPoller::CACHE_PROVIDER_CALL_TIMEOUT_SECONDS', 5)
        provider = MockCacheProvider.new
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)
        allow(provider).to receive(:flag_definitions) do
          Timeout.timeout(0.05) { sleep 2 }
        rescue Timeout::Error
          :gave_up
        end

        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        expect(poller.send(:_call_cache_provider, :flag_definitions)).to eq(:gave_up)
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1
      end

      it 'treats a call as stuck when an interrupt held off until its worker started cuts the caller short' do
        stub_const('PostHog::FeatureFlagsPoller::CACHE_PROVIDER_CALL_TIMEOUT_SECONDS', 5)
        provider = MockCacheProvider.new
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)
        release = Queue.new
        allow(provider).to receive(:flag_definitions) { release.pop(timeout: 5) }
        claimed = Queue.new
        resume = Queue.new
        allow(poller).to receive(:_start_cache_provider_call).and_wrap_original do |original, *args|
          claimed << true
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
          sleep 0.001 while resume.empty? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          original.call(*args)
        end

        interrupt = Class.new(Exception) # rubocop:disable Lint/InheritException
        caller_thread = Thread.new do
          poller.send(:_call_cache_provider, :flag_definitions)
        rescue interrupt, StandardError
          nil
        end
        caller_thread.report_on_exception = false
        claimed.pop(timeout: 2)
        caller_thread.raise(interrupt)
        resume << true
        caller_thread.join(2)
        allow(poller).to receive(:_start_cache_provider_call).and_call_original

        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        expect { poller.send(:_call_cache_provider, :flag_definitions) }
          .to raise_error(FeatureFlagsPoller::CacheProviderCallError, /earlier cache provider call/)
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1
        release << true
      end

      it 'frees the call slot before the caller sees the result' do
        provider = MockCacheProvider.new
        provider.should_fetch_return_value = false
        provider.stored_data = sample_flags_data
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)
        # Delays the worker's exit, so a slot freed only after the result is
        # published is still busy when the caller makes its next call.
        mutex = poller.instance_variable_get(:@cache_provider_call_mutex)
        allow(mutex).to receive(:synchronize).and_wrap_original do |original, &block|
          sleep 0.05 unless Thread.current == Thread.main
          original.call(&block)
        end
        calls = provider.get_call_count

        client.reload_feature_flags

        expect(provider.get_call_count).to eq(calls + 1)
        expect(Logging.logger).not_to have_received(:error).with(/earlier cache provider call/)
      end

      it 'discards a result the provider returns after the deadline' do
        provider = MockCacheProvider.new
        provider.should_fetch_return_value = false
        provider.stored_data = sample_flags_data
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)
        provider.stored_data = { 'flags' => [], 'group_type_mapping' => {}, 'cohorts' => {} }
        read_returned = false
        allow(provider).to receive(:flag_definitions).and_wrap_original do |original|
          original.call.tap { read_returned = true }
        end
        # Only the worker's clock jumps, and only once the read has returned, so the
        # read finishes past its deadline while the caller is still waiting.
        allow(poller).to receive(:monotonic_time).and_wrap_original do |original|
          now = original.call
          read_returned && Thread.current != Thread.main ? now + 60 : now
        end

        client.reload_feature_flags

        expect(read_returned).to be(true)
        expect(poller.instance_variable_get(:@feature_flags).length).to eq(2)
        expect(Logging.logger).to have_received(:error).with(/Cache provider get error: .*did not return/)
      end

      it 'logs an error raised before the deadline when the caller was interrupted' do
        stub_const('PostHog::FeatureFlagsPoller::CACHE_PROVIDER_CALL_TIMEOUT_SECONDS', 5)
        provider = MockCacheProvider.new
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)
        release = Queue.new
        allow(provider).to receive(:flag_definitions) do
          release.pop(timeout: 5)
          raise 'late redis error'
        end

        expect { Timeout.timeout(0.05) { poller.send(:_call_cache_provider, :flag_definitions) } }
          .to raise_error(Timeout::Error)
        release << true
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
        sleep 0.01 while poller.instance_variable_get(:@cache_provider_call_running) &&
                         Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline

        expect(Logging.logger).to have_received(:error)
          .with(/Cache provider flag_definitions failed after the SDK stopped waiting: RuntimeError: late redis error/)
      end

      it 'logs an error the worker published just as the caller stopped waiting' do
        stub_const('PostHog::FeatureFlagsPoller::CACHE_PROVIDER_CALL_TIMEOUT_SECONDS', 5)
        provider = MockCacheProvider.new
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)
        allow(provider).to receive(:flag_definitions) do
          sleep 0.1
          raise 'boundary error'
        end
        caller_thread = Thread.current
        claimed = false
        allow(poller).to receive(:_start_cache_provider_call).and_wrap_original do |original, *args|
          original.call(*args).tap { claimed = true }
        end
        # Only the caller's clock jumps once the call has started, so it stops waiting at once while the worker,
        # still within its deadline, publishes its error.
        allow(poller).to receive(:monotonic_time).and_wrap_original do |original|
          now = original.call
          claimed && Thread.current == caller_thread ? now + 60 : now
        end
        allow(poller).to receive(:_abandon_cache_provider_call).and_wrap_original do |original, *args|
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
          sleep 0.01 while poller.instance_variable_get(:@cache_provider_call_running) &&
                           Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          original.call(*args)
        end

        expect { poller.send(:_call_cache_provider, :flag_definitions) }
          .to raise_error(FeatureFlagsPoller::CacheProviderCallError, /did not return/)
        expect(Logging.logger).to have_received(:error)
          .with(/Cache provider flag_definitions failed after the SDK stopped waiting: RuntimeError: boundary error/)
      end

      it 'keeps the caller\'s own error when logging an error published as it stopped waiting fails' do
        stub_const('PostHog::FeatureFlagsPoller::CACHE_PROVIDER_CALL_TIMEOUT_SECONDS', 5)
        provider = MockCacheProvider.new
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)
        allow(provider).to receive(:flag_definitions) do
          sleep 0.1
          raise 'boundary error'
        end
        caller_thread = Thread.current
        claimed = false
        allow(poller).to receive(:_start_cache_provider_call).and_wrap_original do |original, *args|
          original.call(*args).tap { claimed = true }
        end
        allow(poller).to receive(:monotonic_time).and_wrap_original do |original|
          now = original.call
          claimed && Thread.current == caller_thread ? now + 60 : now
        end
        allow(poller).to receive(:_abandon_cache_provider_call).and_wrap_original do |original, *args|
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
          sleep 0.01 while poller.instance_variable_get(:@cache_provider_call_running) &&
                           Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          original.call(*args)
        end
        allow(Logging.logger).to receive(:error).with(/stopped waiting/).and_raise(NoMemoryError, 'logger failed')

        expect { poller.send(:_call_cache_provider, :flag_definitions) }
          .to raise_error(FeatureFlagsPoller::CacheProviderCallError, /did not return/)
      end

      it 'lets an interrupt that arrives while logging an error published as it stopped waiting reach the caller' do
        stub_const('PostHog::FeatureFlagsPoller::CACHE_PROVIDER_CALL_TIMEOUT_SECONDS', 5)
        provider = MockCacheProvider.new
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)
        allow(provider).to receive(:flag_definitions) do
          sleep 0.1
          raise 'boundary error'
        end
        caller_thread = Thread.current
        claimed = false
        allow(poller).to receive(:_start_cache_provider_call).and_wrap_original do |original, *args|
          original.call(*args).tap { claimed = true }
        end
        allow(poller).to receive(:monotonic_time).and_wrap_original do |original|
          now = original.call
          claimed && Thread.current == caller_thread ? now + 60 : now
        end
        allow(poller).to receive(:_abandon_cache_provider_call).and_wrap_original do |original, *args|
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
          sleep 0.01 while poller.instance_variable_get(:@cache_provider_call_running) &&
                           Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          original.call(*args)
        end
        allow(Logging.logger).to receive(:error).with(/stopped waiting/) do
          Thread.new { caller_thread.raise(Interrupt, 'ctrl-c') }.join
          sleep 0.05
        end

        expect { poller.send(:_call_cache_provider, :flag_definitions) }.to raise_error(Interrupt, 'ctrl-c')
      end

      it 'marks the call abandoned when an interrupt arrives as the caller stops waiting' do
        stub_const('PostHog::FeatureFlagsPoller::CACHE_PROVIDER_CALL_TIMEOUT_SECONDS', 0.05)
        provider = MockCacheProvider.new
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)
        release = Queue.new
        allow(provider).to receive(:flag_definitions) { release.pop(timeout: 5) }
        allow(poller).to receive(:_abandon_cache_provider_call).and_wrap_original do |original, *args|
          Thread.current.raise(Interrupt, 'ctrl-c')
          original.call(*args)
        end

        begin
          expect { poller.send(:_call_cache_provider, :flag_definitions) }.to raise_error(Interrupt, 'ctrl-c')
          expect(poller.instance_variable_get(:@cache_provider_call_abandoned)).to be(true)
        ensure
          release << true
        end
      end

      it 'frees the call slot when logging a late error fails' do
        stub_const('PostHog::FeatureFlagsPoller::CACHE_PROVIDER_CALL_TIMEOUT_SECONDS', 0.05)
        provider = MockCacheProvider.new
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)
        release = Queue.new
        allow(provider).to receive(:flag_definitions) do
          release.pop(timeout: 5)
          raise 'late'
        end
        logged = Queue.new
        allow(Logging.logger).to receive(:error).with(/stopped waiting/) do
          logged << true
          raise NoMemoryError, 'logger failed'
        end

        report_on_exception = Thread.report_on_exception
        # The worker dies of the logger's NoMemoryError; keep its report out of the test output.
        Thread.report_on_exception = false
        begin
          expect { poller.send(:_call_cache_provider, :flag_definitions) }
            .to raise_error(FeatureFlagsPoller::CacheProviderCallError, /did not return/)
          release << true
          logged.pop(timeout: 2)
          sleep 0.05
        ensure
          Thread.report_on_exception = report_on_exception
        end

        expect(poller.instance_variable_get(:@cache_provider_call_running)).to be_nil
      end

      it 'frees the call slot when the worker thread fails with NoMemoryError' do
        provider = MockCacheProvider.new
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)

        allow(Thread).to receive(:new).and_raise(NoMemoryError, 'no thread')
        expect { poller.send(:_call_cache_provider, :flag_definitions) }.to raise_error(NoMemoryError)
        allow(Thread).to receive(:new).and_call_original

        expect(poller.instance_variable_get(:@cache_provider_call_running)).to be_nil
      end

      it 'does not raise from Client#shutdown when logging a provider shutdown error fails' do
        provider = MockCacheProvider.new
        provider.shutdown_error = RuntimeError.new('redis gone')
        client = create_client_with_cache(provider: provider)
        allow(Logging.logger).to receive(:error).with(/Cache provider shutdown error/)
                                                .and_raise(IOError, 'closed stream')

        expect { client.shutdown }.not_to raise_error
        expect(provider.shutdown_call_count).to eq(1)
      end

      it 'does not call the provider or fetch definitions for a reload racing Client#shutdown' do
        stub_const('PostHog::FeatureFlagsPoller::CACHE_PROVIDER_CALL_TIMEOUT_SECONDS', 5)
        provider = MockCacheProvider.new
        stub = stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider, stub_api: false)
        poller = get_poller(client)
        expect(stub).to have_been_requested.once
        received = provider.on_received_call_count
        started = Queue.new
        release = Queue.new
        allow(provider).to receive(:should_fetch_flag_definitions?) do
          started << true
          release.pop(timeout: 5)
          true
        end
        reload = Thread.new { client.reload_feature_flags }
        started.pop(timeout: 2)

        shutdown = Thread.new { client.shutdown }
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
        sleep 0.01 until poller.instance_variable_get(:@shut_down).true? ||
                         Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        release << true
        [reload, shutdown].each { |thread| thread.join(5) }

        expect(provider.shutdown_call_count).to eq(1)
        expect(stub).to have_been_requested.once
        expect(provider.on_received_call_count).to eq(received)
      end

      it 'does not fetch definitions after a cache read misses because shutdown started during it' do
        provider = MockCacheProvider.new
        provider.should_fetch_return_value = false
        stub = stub_request(:get, local_eval_url).to_return(status: 500, body: '{}')
        client = create_client_with_cache(provider: provider, stub_api: false)
        poller = get_poller(client)
        expect(client.feature_flags_loaded?).to be(false)
        allow(provider).to receive(:flag_definitions) do
          poller.start_poller_shutdown
          nil
        end

        poller.send(:_load_feature_flags)

        expect(stub).to have_been_requested.once
      end

      it 'does not store fetched definitions when shutdown starts during the definitions request' do
        provider = MockCacheProvider.new
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)
        received = provider.on_received_call_count
        allow(Logging.logger).to receive(:error)
        stub_request(:get, local_eval_url).to_return do
          poller.start_poller_shutdown
          { status: 200, body: sample_flags_data.to_json }
        end

        poller.send(:_load_feature_flags)

        expect(provider.on_received_call_count).to eq(received)
        expect(Logging.logger).not_to have_received(:error).with(/Cache provider store error/)
      end

      it 'makes no provider calls or definitions requests once shutting down' do
        provider = MockCacheProvider.new
        stub = stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider, stub_api: false)
        poller = get_poller(client)
        poller.shutdown_poller
        calls = [provider.get_call_count, provider.should_fetch_call_count, provider.on_received_call_count]

        poller.send(:_load_feature_flags)
        provider.should_fetch_return_value = false
        poller.send(:_load_feature_flags)

        expect(stub).to have_been_requested.once
        expect([provider.get_call_count, provider.should_fetch_call_count, provider.on_received_call_count])
          .to eq(calls)
        expect { poller.send(:_call_cache_provider, :flag_definitions) }
          .to raise_error(FeatureFlagsPoller::CacheProviderCallError, /shutting down/)
      end

      it 'frees the call slot when the worker thread cannot be created' do
        provider = MockCacheProvider.new
        provider.should_fetch_return_value = false
        provider.stored_data = sample_flags_data
        client = create_client_with_cache(provider: provider)
        poller = get_poller(client)

        allow(Thread).to receive(:new).and_raise(ThreadError, "can't create Thread")
        client.reload_feature_flags
        allow(Thread).to receive(:new).and_call_original

        expect(poller.instance_variable_get(:@cache_provider_call_running)).to be_nil
        calls = provider.get_call_count
        client.reload_feature_flags
        expect(provider.get_call_count).to eq(calls + 1)
      end

      it 'still flushes queued events when the shutdown thread cannot be created' do
        client = create_client_with_cache(provider: MockCacheProvider.new)
        allow(Thread).to receive(:new).and_raise(ThreadError, "can't create Thread")
        expect(client).to receive(:flush).and_call_original

        expect { client.shutdown }.not_to raise_error
        expect(Logging.logger).to have_received(:error).with(/Cache provider shutdown error: can't create Thread/)
      end

      context 'when should_fetch_flag_definitions? hangs' do
        let(:hanging) { hanging_provider_class.new(:should_fetch_flag_definitions?) }

        it 'fetches from the API after the time limit' do
          stub = stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)

          client = nil
          elapsed = timed { client = create_client_with_cache(provider: hanging, stub_api: false) }

          expect(elapsed).to be < 2
          expect(stub).to have_been_requested.once
          expect(client.feature_flags_loaded?).to be(true)
          expect(Logging.logger).to have_received(:error).with(/Cache provider should_fetch error: .*did not return/)
        end
      end

      context 'when flag_definitions hangs' do
        let(:hanging) { hanging_provider_class.new(:flag_definitions) }

        it 'does not block client construction beyond the time limit' do
          hanging.should_fetch_return_value = false
          hanging.stored_data = sample_flags_data
          stub = stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)

          client = nil
          elapsed = timed { client = create_client_with_cache(provider: hanging, stub_api: false) }

          expect(elapsed).to be < 2
          # A timed-out read is a miss: with nothing loaded, the keyed client falls back to the API.
          expect(stub).to have_been_requested.once
          expect(client.feature_flags_loaded?).to be(true)
        end

        it 'keeps loaded definitions and ignores the late result' do
          hanging.hanging_methods = []
          hanging.should_fetch_return_value = true
          stub = stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)
          client = create_client_with_cache(provider: hanging, stub_api: false)
          poller = get_poller(client)

          hanging.hanging_methods = [:flag_definitions]
          hanging.should_fetch_return_value = false
          hanging.stored_data = { 'flags' => [], 'group_type_mapping' => {}, 'cohorts' => {} }
          elapsed = timed { client.reload_feature_flags }

          expect(elapsed).to be < 2
          hanging.release << true
          sleep 0.1 until hanging.get_call_count == 1 && !poller.instance_variable_get(:@cache_provider_call_running)
          expect(stub).to have_been_requested.once
          expect(poller.instance_variable_get(:@feature_flags).length).to eq(2)
          expect(Logging.logger).to have_received(:error).with(/Cache provider get error: .*did not return/)
        end
      end

      context 'when on_flag_definitions_received hangs' do
        let(:hanging) { hanging_provider_class.new(:on_flag_definitions_received) }

        it 'keeps the fetched definitions in memory' do
          stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)

          client = nil
          elapsed = timed { client = create_client_with_cache(provider: hanging, stub_api: false) }

          expect(elapsed).to be < 2
          expect(get_poller(client).instance_variable_get(:@feature_flags).length).to eq(2)
          expect(Logging.logger).to have_received(:error).with(/Cache provider store error: .*did not return/)
        end

        it 'fails later calls instead of overlapping the abandoned call' do
          stub = stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)
          client = create_client_with_cache(provider: hanging, stub_api: false)
          expect(hanging.started.pop).to eq(:on_flag_definitions_received)

          expect { client.reload_feature_flags }.not_to(change { hanging.should_fetch_call_count })
          expect(hanging.max_running).to eq(1)
          expect(stub).to have_been_requested.twice
          expect(Logging.logger).to have_received(:error).with(/Cache provider should_fetch error: .*has not returned/)
        end
      end

      context 'when shutdown hangs' do
        let(:hanging) { hanging_provider_class.new(:shutdown) }

        it 'logs and finishes client shutdown after the time limit' do
          stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)
          client = create_client_with_cache(provider: hanging, stub_api: false)

          elapsed = timed { client.shutdown }

          expect(elapsed).to be < 2
          expect(hanging.shutdown_call_count).to eq(0)
          expect(Logging.logger).to have_received(:error).with(/Cache provider shutdown error: .*did not return/)
        end

        it 'stops waiting at the client shutdown timeout' do
          stub_const('PostHog::FeatureFlagsPoller::CACHE_PROVIDER_CALL_TIMEOUT_SECONDS', 30)
          stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)
          client = create_client_with_cache(provider: hanging, stub_api: false)

          elapsed = timed { client.shutdown(timeout: 0.2) }

          expect(elapsed).to be < 2
        end

        it 'bounds provider shutdown and event flushing by one shared shutdown timeout' do
          stub_const('PostHog::FeatureFlagsPoller::CACHE_PROVIDER_CALL_TIMEOUT_SECONDS', 30)
          stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)
          stub_request(:post, 'https://us.i.posthog.com/batch/').to_return do
            sleep 0.05
            { status: 200, body: '{"status":1}' }
          end
          client = Client.new(
            api_key: API_KEY, secret_key: API_KEY, batch_size: 1, flag_definition_cache_provider: hanging
          )
          30.times { |i| client.capture(distinct_id: 'u', event: "ev_#{i}") }

          elapsed = timed { expect(client.shutdown(timeout: 0.3)).to be(false) }

          expect(elapsed).to be < 0.5
        end
      end

      context 'when an earlier call is still running at shutdown' do
        let(:hanging) { hanging_provider_class.new(:on_flag_definitions_received) }

        it 'defers provider shutdown until that call returns, running it once and nothing after it' do
          stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)
          client = create_client_with_cache(provider: hanging, stub_api: false)
          poller = get_poller(client)

          client.shutdown

          expect(hanging.shutdown_call_count).to eq(0)
          expect(Logging.logger).to have_received(:error)
            .with(/Cache provider shutdown error: .*has not returned; shutdown runs once it returns/)

          hanging.release << true
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
          sleep 0.01 while poller.instance_variable_get(:@cache_provider_call_running) &&
                           Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          calls = [hanging.get_call_count, hanging.should_fetch_call_count, hanging.on_received_call_count]
          client.reload_feature_flags
          sleep 0.1

          expect(hanging.shutdown_call_count).to eq(1)
          expect(hanging.max_running).to eq(1)
          expect([hanging.get_call_count, hanging.should_fetch_call_count, hanging.on_received_call_count])
            .to eq(calls)
        end

        [NotImplementedError.new('no shutdown'), RuntimeError.new('redis gone')].each do |error|
          it "logs and contains a deferred provider shutdown that raises #{error.class}" do
            stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)
            hanging.shutdown_error = error
            client = create_client_with_cache(provider: hanging, stub_api: false)
            poller = get_poller(client)
            client.shutdown

            report_on_exception = Thread.report_on_exception
            Thread.report_on_exception = false
            begin
              hanging.release << true
              deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
              sleep 0.01 while poller.instance_variable_get(:@cache_provider_call_running) &&
                               Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
            ensure
              Thread.report_on_exception = report_on_exception
            end

            expect(hanging.shutdown_call_count).to eq(1)
            expect(Logging.logger).to have_received(:error)
              .with("[FEATURE FLAGS] Cache provider shutdown error: #{error.class}: #{error.message}")
          end
        end

        it 'skips the deferred provider shutdown when the stuck worker is killed at process exit' do
          stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)
          worker = nil
          allow(hanging).to receive(:on_flag_definitions_received).and_wrap_original do |original, *args|
            worker = Thread.current
            original.call(*args)
          end
          client = create_client_with_cache(provider: hanging, stub_api: false)
          poller = get_poller(client)
          client.shutdown
          # A deferred shutdown run in the aborting worker would hang it.
          hanging.hanging_methods << :shutdown

          worker.kill

          expect(worker.join(1)).to eq(worker)
          expect(hanging.shutdown_call_count).to eq(0)
          expect(poller.instance_variable_get(:@cache_provider_call_running)).to be_nil
        end

        it 'runs provider shutdown once the earlier call returns within the limit' do
          stub_const('PostHog::FeatureFlagsPoller::CACHE_PROVIDER_CALL_TIMEOUT_SECONDS', 0.5)
          stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)
          client = create_client_with_cache(provider: hanging, stub_api: false)
          Thread.new do
            sleep 0.1
            hanging.release << true
          end

          client.shutdown

          expect(hanging.shutdown_call_count).to eq(1)
          expect(hanging.max_running).to eq(1)
        end
      end

      context 'when an earlier call that fails late is still running at shutdown' do
        let(:hanging) { hanging_provider_class.new(:on_flag_definitions_received) }

        it 'still runs the deferred provider shutdown when logging the late error fails' do
          stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)
          hanging.on_received_error = RuntimeError.new('late store error')
          report_on_exception = Thread.report_on_exception
          # The worker dies of the logger's NoMemoryError; keep its report out of the test output. Ruby reads this
          # flag when the worker starts.
          Thread.report_on_exception = false
          begin
            client = create_client_with_cache(provider: hanging, stub_api: false)
            client.shutdown
            allow(Logging.logger).to receive(:error).with(/stopped waiting/).and_raise(NoMemoryError, 'logger failed')
            hanging.release << true
            deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
            sleep 0.01 while hanging.shutdown_call_count.zero? &&
                             Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          ensure
            Thread.report_on_exception = report_on_exception
          end

          expect(hanging.shutdown_call_count).to eq(1)
        end
      end

      it 'still reports provider errors raised in the provider thread' do
        provider.should_fetch_return_value = false
        provider.get_error = RuntimeError.new('Redis timeout')
        stub_request(:get, local_eval_url).to_return(status: 200, body: sample_flags_data.to_json)

        create_client_with_cache(provider: provider, stub_api: false)
        expect(Logging.logger).to have_received(:error).with('[FEATURE FLAGS] Cache provider get error: Redis timeout')
      end
    end

    describe 'shutdown lifecycle' do
      it 'calls provider shutdown via client shutdown' do
        provider.should_fetch_return_value = true

        stub_request(:get, local_eval_url)
          .to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider)

        client.shutdown
        expect(provider.shutdown_call_count).to eq(1)
      end
    end

    describe 'backward compatibility' do
      it 'works without a cache provider' do
        stub_request(:get, local_eval_url)
          .to_return(status: 200, body: sample_flags_data.to_json)

        client = Client.new(
          api_key: API_KEY,
          personal_api_key: API_KEY,
          test_mode: true
        )

        poller = client.instance_variable_get(:@feature_flags_poller)
        expect(poller.instance_variable_get(:@feature_flags).length).to eq(2)
      end
    end

    describe 'data integrity' do
      it 'evaluates flags loaded from cache' do
        provider.should_fetch_return_value = false
        provider.stored_data = sample_flags_data

        stub = stub_request(:get, local_eval_url)
               .to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider, stub_api: false)

        expect(stub).not_to have_been_requested

        result = client.get_feature_flag(
          'test-flag', 'some-user',
          person_properties: { 'region' => 'USA' },
          only_evaluate_locally: true
        )
        expect(result).to eq(true)

        result = client.get_feature_flag(
          'disabled-flag', 'some-user',
          only_evaluate_locally: true
        )
        expect(result).to eq(false)
      end

      it 'handles string-keyed cache data correctly' do
        provider.should_fetch_return_value = false
        provider.stored_data = sample_flags_data

        stub_request(:get, local_eval_url)
          .to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider, stub_api: false)

        poller = get_poller(client)
        flags_by_key = poller.instance_variable_get(:@feature_flags_by_key)
        expect(flags_by_key).to have_key('test-flag')
        expect(flags_by_key['test-flag'][:active]).to eq(true)
      end

      it 'loads group_type_mapping from cache' do
        provider.should_fetch_return_value = false
        provider.stored_data = sample_flags_data

        stub_request(:get, local_eval_url)
          .to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider, stub_api: false)

        poller = get_poller(client)
        mapping = poller.instance_variable_get(:@group_type_mapping)
        expect(mapping[:'0']).to eq('company')
        expect(mapping[:'1']).to eq('project')
      end

      it 'loads cohorts from cache' do
        provider.should_fetch_return_value = false
        provider.stored_data = sample_flags_data

        stub_request(:get, local_eval_url)
          .to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider, stub_api: false)

        poller = get_poller(client)
        cohorts = poller.instance_variable_get(:@cohorts)
        expect(cohorts[:'1']).to be_a(Hash)
        expect(cohorts[:'1'][:type]).to eq('AND')
      end

      it 'persists the minimal_flag_called_events gate to the cache provider' do
        provider.should_fetch_return_value = true

        stub_request(:get, local_eval_url)
          .to_return(status: 200, body: sample_flags_data.merge('minimal_flag_called_events' => true).to_json)
        create_client_with_cache(provider: provider, stub_api: false)

        expect(provider.stored_data[:minimal_flag_called_events]).to eq(true)
      end

      it 'applies the minimal_flag_called_events gate from cached data' do
        provider.should_fetch_return_value = false
        provider.stored_data = sample_flags_data.merge('minimal_flag_called_events' => true)

        client = create_client_with_cache(provider: provider, stub_api: false)

        expect(get_poller(client).minimal_flag_called_events).to eq(true)
      end

      it 'updates cache when API returns new data' do
        provider.should_fetch_return_value = true

        stub_request(:get, local_eval_url)
          .to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider, stub_api: false)
        expect(provider.stored_data[:flags].first[:active]).to be(true)

        updated = Marshal.load(Marshal.dump(sample_flags_data))
        updated['flags'].first['active'] = false
        stub_request(:get, local_eval_url).to_return(status: 200, body: updated.to_json)
        client.reload_feature_flags

        expect(provider.on_received_call_count).to eq(2)
        expect(provider.stored_data[:flags].length).to eq(2)
        expect(provider.stored_data[:flags].first).to include(key: 'test-flag', active: false)
        expect(client.get_feature_flag('test-flag', 'user', only_evaluate_locally: true)).to be(false)
      end

      it 'roundtrip: data stored after API fetch can be loaded via JSON serialization' do
        provider.should_fetch_return_value = true

        stub_request(:get, local_eval_url)
          .to_return(status: 200, body: sample_flags_data.to_json)
        client1 = create_client_with_cache(provider: provider, stub_api: false)
        client1.shutdown

        # Simulate what a real cache (e.g., Redis with JSON serialization) would do:
        # JSON.parse(JSON.dump(data)) converts symbol keys back to strings
        serialized_data = JSON.parse(JSON.dump(provider.stored_data))

        # Create a second "instance" that reads from cache.
        # Stub the API with EMPTY flags so we can distinguish cache vs API results:
        # if cache works, 'test-flag' evaluates to true; if API is used, it returns nil.
        provider2 = MockCacheProvider.new
        provider2.should_fetch_return_value = false
        provider2.stored_data = serialized_data

        stub_request(:get, local_eval_url)
          .to_return(status: 200, body: { 'flags' => [], 'group_type_mapping' => {}, 'cohorts' => {} }.to_json)
        client2 = create_client_with_cache(provider: provider2, stub_api: false)

        expect(provider2.get_call_count).to be >= 1

        result = client2.get_feature_flag(
          'test-flag', 'some-user',
          person_properties: { 'region' => 'USA' },
          only_evaluate_locally: true
        )
        expect(result).to eq(true)
      end

      it 'picks up updated cache data on subsequent poll cycles' do
        provider.should_fetch_return_value = false
        provider.stored_data = sample_flags_data

        stub = stub_request(:get, local_eval_url)
               .to_return(status: 200, body: sample_flags_data.to_json)
        client = create_client_with_cache(provider: provider, stub_api: false)

        poller = get_poller(client)
        expect(poller.instance_variable_get(:@feature_flags).length).to eq(2)

        # Simulate leader updating cache with a new flag
        updated_flags = sample_flags_data['flags'] + [
          { 'id' => 3, 'key' => 'new-flag', 'active' => true, 'filters' => {} }
        ]
        provider.stored_data = sample_flags_data.merge('flags' => updated_flags)

        poller.send(:_load_feature_flags)
        expect(poller.instance_variable_get(:@feature_flags).length).to eq(3)
        expect(stub).not_to have_been_requested
      end
    end
  end
end
