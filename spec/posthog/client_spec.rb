# frozen_string_literal: true

require 'spec_helper'

module PostHog
  flags_endpoint = 'https://us.i.posthog.com/flags/?v=2'

  RSpec::Support::ObjectFormatter.default_instance.max_formatted_output_length = nil

  describe Client do
    let(:client) { Client.new(api_key: API_KEY, test_mode: true) }
    let(:context_class) { PostHog.const_get(:Internal).const_get(:Context) }
    let(:logger) { instance_double(Logger) }
    let(:stuck_worker) do
      Class.new do
        def initialize
          @stop = Queue.new
        end

        def run
          @stop.pop
          sleep(0.01)
        end

        def is_requesting?
          false
        end

        def request_flush; end

        def notify; end

        def shutdown
          @stop << true
        end
      end.new
    end

    before do
      allow(PostHog::Logging).to receive(:logger).and_return(logger)
      allow(logger).to receive(:warn)
      allow(logger).to receive(:info)
      allow(logger).to receive(:debug)
      allow(logger).to receive(:error)
    end

    describe '#initialize' do
      it 'creates a disabled client if no api_key is supplied' do
        client = nil

        expect { client = Client.new }.to_not raise_error

        expect(client.instance_variable_get(:@disabled)).to eq(true)
        expect(client.instance_variable_get(:@worker)).to be_a(PostHog::NoopWorker)
      end

      shared_examples 'a disabled client for an invalid api_key' do |api_key|
        it 'creates a disabled client' do
          client = Client.new(api_key: api_key)

          expect(client.instance_variable_get(:@disabled)).to eq(true)
          expect(client.enabled?).to be(false)
          expect(client.instance_variable_get(:@worker)).to be_a(PostHog::NoopWorker)
          expect(FieldParser).not_to receive(:parse_for_capture)
          expect(client.capture(Queued::CAPTURE)).to eq(false)
          expect(client.queued_messages).to eq(0)
        end

        it 'does not start a sender or sync transport' do
          expect(PostHog::SendWorker).not_to receive(:new)
          expect(PostHog::Transport).not_to receive(:new)

          Client.new(api_key: api_key, sync_mode: true)
        end

        it 'logs that the api_key is missing or empty after trimming whitespace' do
          Client.new(api_key: api_key, test_mode: true)

          expect(logger).to have_received(:error)
            .with(include('api_key is missing or empty after trimming whitespace'))
            .once
        end

        it 'no-ops event methods before validating payloads' do
          client = Client.new(api_key: api_key)
          event_methods = [
            [:identify, [{}]],
            [:group_identify, [{}]],
            [:alias, [{}]],
            [:capture_exception, [StandardError.new('boom'), nil, 'not a hash']]
          ]

          event_methods.each do |method_name, args|
            aggregate_failures(method_name) do
              expect { client.public_send(method_name, *args) }.not_to raise_error
              expect(client.public_send(method_name, *args)).to eq(false)
            end
          end
        end
      end

      it 'is enabled when a valid api_key is supplied' do
        client = Client.new(api_key: API_KEY, test_mode: true)

        expect(client.enabled?).to be(true)
      end

      context 'when api_key is nil' do
        include_examples 'a disabled client for an invalid api_key', nil
      end

      context 'when api_key is empty' do
        include_examples 'a disabled client for an invalid api_key', ''
      end

      context 'when api_key is blank after trimming' do
        include_examples 'a disabled client for an invalid api_key', " \n\t "
      end

      it 'does not error if a api_key is supplied' do
        expect { Client.new api_key: API_KEY }.to_not raise_error
      end

      it 'does not error if a api_key is supplied as a string' do
        expect { Client.new 'api_key' => API_KEY }.to_not raise_error
      end

      it 'handles skip_ssl_verification' do
        expect(PostHog::Transport).to receive(:new).with({
                                                           api_host: 'https://us.i.posthog.com',
                                                           headers: PostHog::Defaults::Request::HEADERS,
                                                           skip_ssl_verification: true,
                                                           compress_request: nil
                                                         })
        expect { Client.new api_key: API_KEY, skip_ssl_verification: true }.to_not raise_error
      end

      it 'passes compress_request false to the transport' do
        expect(PostHog::Transport).to receive(:new).with({
                                                           api_host: 'https://us.i.posthog.com',
                                                           headers: PostHog::Defaults::Request::HEADERS,
                                                           skip_ssl_verification: nil,
                                                           compress_request: false
                                                         })
        expect { Client.new api_key: API_KEY, compress_request: false }.to_not raise_error
      end

      it 'trims whitespace-sensitive options' do
        client = Client.new(
          api_key: " \n#{API_KEY}\t ",
          personal_api_key: " \n\t ",
          host: " \nhttps://eu.i.posthog.com/\t ",
          test_mode: true
        )

        expect(client.instance_variable_get(:@api_key)).to eq(API_KEY)
        expect(client.instance_variable_get(:@personal_api_key)).to be_nil
        expect(client.instance_variable_get(:@feature_flags_poller).instance_variable_get(:@host)).to eq('https://eu.i.posthog.com/')
      end

      it 'defaults a blank host after trimming whitespace' do
        client = Client.new(api_key: API_KEY, host: " \n\t ", test_mode: true)

        expect(client.instance_variable_get(:@feature_flags_poller).instance_variable_get(:@host)).to eq('https://us.i.posthog.com')
      end

      context 'secret_key' do
        before do
          stub_request(:get, %r{https://us\.i\.posthog\.com/flags/definitions})
            .to_return(status: 200, body: '{"flags":[]}')
        end

        [
          ['resolves the credential from :secret_key', { secret_key: 'phs_secret' }, 'phs_secret', false],
          ['accepts the deprecated :personal_api_key alias and warns',
           { personal_api_key: 'phx_personal' }, 'phx_personal', true],
          ['prefers :secret_key when both are supplied',
           { secret_key: 'phs_secret', personal_api_key: 'phx_personal' }, 'phs_secret', false]
        ].each do |description, opts, expected, warns|
          it description do
            client = Client.new(api_key: API_KEY, test_mode: true, **opts)

            expect(client.instance_variable_get(:@secret_key)).to eq(expected)
            expect(client.instance_variable_get(:@personal_api_key)).to eq(expected)
            if warns
              expect(logger).to have_received(:warn).with(include(':personal_api_key option is deprecated')).once
            else
              expect(logger).not_to have_received(:warn)
            end
          end
        end
      end

      context 'singleton warning' do
        before do
          # Stub HTTP to allow creating clients without test_mode (which triggers the warning)
          stub_request(:post, 'https://us.i.posthog.com/batch/').to_return(status: 200, body: '{}')
          stub_request(:get, %r{https://us\.i\.posthog\.com/api/feature_flag/}).to_return(status: 200, body: '{}')
        end

        it 'warns when multiple clients are created with the same API key' do
          Client.new(api_key: API_KEY, test_mode: false)
          Client.new(api_key: API_KEY, test_mode: false)

          expect(logger).to have_received(:warn).with(
            include('Multiple PostHog client instances detected')
          )
          expect(logger).to have_received(:warn).with(
            include('singleton pattern')
          )
        end

        it 'does not warn when only one client exists' do
          Client.new(api_key: API_KEY, test_mode: false)

          expect(logger).not_to have_received(:warn).with(
            include('Multiple PostHog client instances detected')
          )
        end

        it 'does not warn when disable_singleton_warning is true' do
          Client.new(api_key: API_KEY, test_mode: false)
          Client.new(api_key: API_KEY, test_mode: false, disable_singleton_warning: true)

          expect(logger).not_to have_received(:warn).with(
            include('Multiple PostHog client instances detected')
          )
        end

        it 'does not warn when clients use different API keys' do
          Client.new(api_key: API_KEY, test_mode: false)
          Client.new(api_key: 'different_key', test_mode: false)

          expect(logger).not_to have_received(:warn).with(
            include('Multiple PostHog client instances detected')
          )
        end

        it 'does not warn when test_mode is true' do
          Client.new(api_key: API_KEY, test_mode: true)
          Client.new(api_key: API_KEY, test_mode: true)

          expect(logger).not_to have_received(:warn).with(
            include('Multiple PostHog client instances detected')
          )
        end
      end
    end

    describe 'sync_mode' do
      around do |example|
        PostHog::Transport.stub = true
        example.call
        PostHog::Transport.stub = false
      end

      it 'sends events inline without using a queue or worker' do
        sync_client = Client.new(api_key: API_KEY, sync_mode: true)
        sync_client.capture(Queued::CAPTURE)

        worker = sync_client.instance_variable_get(:@worker)
        worker_thread = sync_client.instance_variable_get(:@worker_thread)
        expect(worker).to be_nil
        expect(worker_thread).to be_nil
        expect(sync_client.queued_messages).to eq(0)
      end

      it 'calls on_error when the request fails' do
        error_status = nil
        on_error = proc { |status, _error| error_status = status }

        allow_any_instance_of(PostHog::Transport).to(
          receive(:send).and_return(PostHog::Response.new(400, 'Bad request'))
        )

        sync_client = Client.new(api_key: API_KEY, sync_mode: true, on_error: on_error)
        expect(sync_client.capture(Queued::CAPTURE)).to be(false)

        expect(error_status).to eq(400)
      end

      it 'allows an exception to be retried after a failed synchronous request' do
        PostHog::Transport.stub = false
        request = stub_request(:post, 'https://us.i.posthog.com/batch/').to_return(status: 400).then
                                                                        .to_return(status: 200)
        on_error = proc {}
        expect(on_error).to receive(:call).with(400, anything).once
        sync_client = Client.new(api_key: API_KEY, sync_mode: true, on_error: on_error)
        error = StandardError.new('boom')

        expect(sync_client.capture_exception(error)).to be(false)
        expect(sync_client.capture_exception(error)).to be(true)
        expect(sync_client.capture_exception(error)).to be(false)
        expect(request).to have_been_requested.twice
      end

      it 'allows an exception to be retried after an oversized event was dropped' do
        sync_client = Client.new(api_key: API_KEY, sync_mode: true)
        error = StandardError.new('boom')
        properties = { details: 'x' * PostHog::Defaults::Message::MAX_BYTES }

        expect(sync_client.capture_exception(error, nil, properties)).to be(false)
        expect(sync_client.capture_exception(error)).to be(true)
        expect(sync_client.capture_exception(error)).to be(false)
      end

      [201, 202, 204].each do |status|
        it "does not call on_error for a #{status} response" do
          on_error = proc {}
          expect(on_error).to_not receive(:call)

          allow_any_instance_of(PostHog::Transport).to(
            receive(:send).and_return(PostHog::Response.new(status))
          )

          sync_client = Client.new(api_key: API_KEY, sync_mode: true, on_error: on_error)
          expect(sync_client.capture(Queued::CAPTURE)).to be(true)
        end
      end

      it 'flush does not attempt to run a worker' do
        sync_client = Client.new(api_key: API_KEY, sync_mode: true)
        expect(sync_client).not_to receive(:ensure_worker_running)
        sync_client.flush
      end

      it 'flush with a timeout returns true when no send is in flight' do
        sync_client = Client.new(api_key: API_KEY, sync_mode: true)

        expect(sync_client.flush(timeout: 1)).to eq(true)
      end

      it 'shutdown accepts a timeout, returns true and closes the connection' do
        sync_client = Client.new(api_key: API_KEY, sync_mode: true)
        transport = sync_client.instance_variable_get(:@transport)
        allow(transport).to receive(:shutdown)

        expect(sync_client.shutdown(timeout: 1)).to eq(true)
        expect(transport).to have_received(:shutdown)
      end

      %i[flush shutdown].each do |method|
        it "#{method} with a timeout from on_error returns false without waiting for the timeout" do
          result = nil
          sync_client = Client.new(
            api_key: API_KEY, sync_mode: true,
            on_error: proc { result = sync_client.public_send(method, timeout: 5) }
          )
          allow_any_instance_of(PostHog::Transport).to(
            receive(:send).and_return(PostHog::Response.new(400, 'bad'))
          )

          caller = Thread.new { sync_client.capture(Queued::CAPTURE) }

          expect(caller.join(1)).not_to be_nil
          expect(result).to eq(false)
        end
      end

      context 'while a send is in flight' do
        let(:sync_client) { Client.new(api_key: API_KEY, sync_mode: true) }
        let(:transport) { sync_client.instance_variable_get(:@transport) }
        let(:send_started) { Queue.new }
        let(:release_send) { Queue.new }
        let!(:sender) do
          allow(transport).to receive(:send) do
            send_started << true
            release_send.pop
            PostHog::Response.new(200)
          end
          allow(transport).to receive(:shutdown)
          thread = Thread.new { sync_client.capture(Queued::CAPTURE) }
          send_started.pop
          thread
        end

        after do
          release_send << true
          sender.join
        end

        %i[flush shutdown].each do |method|
          it "#{method} returns false once its timeout elapses" do
            caller = Thread.new { sync_client.public_send(method, timeout: 0.1) }

            expect(caller.join(1)&.value).to eq(false)
          end
        end

        it 'flush without a timeout waits for the send to finish' do
          flusher = Thread.new { sync_client.flush }

          expect(flusher.join(0.1)).to be_nil
          release_send << true
          expect(flusher.value).to eq(true)
        end

        it 'shutdown closes the connection after the send finishes when its timeout elapses' do
          closed = Queue.new
          allow(transport).to receive(:shutdown) { closed << true }

          sync_client.shutdown(timeout: 0.1)
          expect(closed).to be_empty

          release_send << true
          expect(closed.pop(timeout: 1)).to eq(true)
        end
      end

      it 'calls on_error with status -1 when message serialization fails' do
        error_status = nil
        error_message = nil
        on_error = proc { |status, error|
          error_status = status
          error_message = error
        }

        allow_any_instance_of(PostHog::MessageBatch).to(
          receive(:<<).and_raise(PostHog::MessageBatch::JSONGenerationError, 'Serialization error')
        )

        sync_client = Client.new(api_key: API_KEY, sync_mode: true, on_error: on_error)
        expect(sync_client.capture(Queued::CAPTURE)).to be(false)

        expect(error_status).to eq(-1)
        expect(error_message).to include('Serialization error')
      end

      it 'prefers test_mode over sync_mode' do
        both_client = Client.new(api_key: API_KEY, test_mode: true, sync_mode: true)
        worker = both_client.instance_variable_get(:@worker)
        sync_mode = both_client.instance_variable_get(:@sync_mode)
        expect(worker).to be_a(PostHog::NoopWorker)
        expect(sync_mode).to eq(false)
      end
    end

    describe '#capture' do
      it 'honours the private per-event _lib/_lib_version override without relabeling the client' do
        client.capture(distinct_id: 'u', event: 'mcp', _lib: 'posthog-ruby-mcp', _lib_version: '1.2.3')
        properties = client.dequeue_last_message[:properties]
        expect(properties).to include('$lib' => 'posthog-ruby-mcp', '$lib_version' => '1.2.3')
        expect(properties).not_to have_key(:_lib)

        client.capture(distinct_id: 'u', event: 'plain')
        expect(client.dequeue_last_message[:properties]).to include('$lib' => 'posthog-ruby', '$lib_version' => PostHog::VERSION)
      end

      it 'errors without an event' do
        expect { client.capture(distinct_id: 'user') }.to raise_error(
          ArgumentError
        )
      end

      it 'does not minimize when a caller supplies the minimal marker inside properties' do
        client.capture(
          distinct_id: 'user',
          event: '$feature_flag_called',
          properties: {
            '_minimal_flag_called_event' => true,
            '$feature_flag' => 'test-flag',
            'custom_prop' => 'value'
          }
        )

        message = client.dequeue_last_message
        # Both properties would be stripped by the allowlist if the smuggled
        # marker had triggered minimization.
        expect(message[:properties]['custom_prop']).to eq('value')
        expect(message[:properties]['_minimal_flag_called_event']).to be true
      end

      it 'generates a personless distinct_id without an explicit or context distinct_id' do
        client.capture(event: 'Event')

        message = client.dequeue_last_message
        expect(message[:distinct_id]).to be_a(String)
        expect(message[:distinct_id].length).to eq(36)
        expect(message[:properties]['$process_person_profile']).to be false
      end

      it 'does not override an explicit $process_person_profile value for personless capture' do
        client.capture(event: 'Event', properties: { '$process_person_profile' => true })

        message = client.dequeue_last_message
        expect(message[:properties]['$process_person_profile']).to be true
      end

      it 'sets $is_server to true on captured events' do
        client.capture(distinct_id: 'user', event: 'Event')

        message = client.dequeue_last_message
        expect(message[:properties]['$is_server']).to be true
      end

      it 'omits $is_server when initialized with is_server: false' do
        client = Client.new(api_key: API_KEY, test_mode: true, is_server: false)
        client.capture(distinct_id: 'user', event: 'Event')

        message = client.dequeue_last_message
        expect(message[:properties]).not_to have_key('$is_server')
      end

      it 'errors if properties is not a hash' do
        expect do
          client.capture(
            { distinct_id: 'user', event: 'Event', properties: [1, 2, 3] }
          )
        end.to raise_error(ArgumentError)
      end

      it 'uses the timestamp given' do
        time = Time.parse('1990-07-16 13:30:00.123 UTC')

        client.capture(
          {
            event: 'testing the timestamp',
            distinct_id: 'joe',
            timestamp: time
          }
        )

        expect(Time.parse(client.dequeue_last_message[:timestamp])).to eq(time)
      end

      it 'converts a non-UTC timestamp override to the equivalent UTC wire value' do
        wire_payload = nil
        stub_request(:post, 'https://us.i.posthog.com/batch/')
          .with do |request|
            wire_payload = JSON.parse(Zlib.gunzip(request.body))
            true
          end
          .to_return(status: 200, body: '{}')
        sync_client = Client.new(api_key: API_KEY, sync_mode: true)

        sync_client.capture(
          event: 'testing UTC timestamp normalization',
          distinct_id: 'joe',
          timestamp: Time.new(2024, 7, 16, 13, 30, Rational(123, 1000), '+09:30')
        )

        expect(wire_payload['batch'].first['timestamp']).to eq('2024-07-16T04:00:00.123Z')
      ensure
        sync_client&.shutdown
      end

      it 'emits an exact UTC default timestamp when the process timezone is non-UTC' do
        previous_tz = ENV.fetch('TZ', nil)
        ENV['TZ'] = 'America/Los_Angeles'
        allow(Time).to receive(:new).and_return(Time.local(2024, 1, 2, 3, 4, 5, 123_000))

        client.capture(event: 'testing the default timestamp', distinct_id: 'joe')

        expect(client.dequeue_last_message[:timestamp]).to eq('2024-01-02T11:04:05.123Z')
      ensure
        ENV['TZ'] = previous_tz
      end

      it 'normalizes Time properties to UTC' do
        property_time = Time.new(2024, 7, 16, 13, 30, Rational(123, 1000), '+09:30')

        client.capture(
          event: 'testing a Time property',
          distinct_id: 'joe',
          properties: { caller_time: property_time }
        )

        expect(client.dequeue_last_message[:properties][:caller_time]).to eq('2024-07-16T04:00:00.123Z')
      end

      [
        { distinct_id: 'user', event: 'checkout', properties: { plan: 'pro' } },
        { 'distinct_id' => 'user', 'event' => 'checkout', 'properties' => { 'plan' => 'pro' } }
      ].each do |attributes|
        it "enqueues capture with #{attributes.keys.first.class} keys" do
          expect(client.capture(attributes)).to be(true)
          expect(client.queued_messages).to eq(1)
          message = client.dequeue_last_message

          expect(message).to include(distinct_id: 'user', event: 'checkout')
          expect(message[:properties].transform_keys(&:to_s)).to include('plan' => 'pro')
          expect(client.queued_messages).to eq(0)
        end
      end

      it 'converts time and date properties into iso8601 format' do
        client.capture(
          {
            distinct_id: 'user',
            event: 'Event',
            properties: {
              time: Time.utc(2013),
              time_with_zone: Time.zone.parse('2013-01-01'),
              date_time: DateTime.new(2013, 1, 1),
              date: Date.new(2013, 1, 1),
              nottime: 'x'
            }
          }
        )

        properties = client.dequeue_last_message[:properties]

        date_time = DateTime.new(2013, 1, 1)
        expect(Time.iso8601(properties[:time])).to eq(date_time)
        expect(Time.iso8601(properties[:time_with_zone])).to eq(date_time)
        expect(Time.iso8601(properties[:date_time])).to eq(date_time)

        date = Date.new(2013, 1, 1)
        expect(Date.iso8601(properties[:date])).to eq(date)

        expect(properties[:nottime]).to eq('x')
      end

      it 'captures feature flags' do
        flags_response = { featureFlags: { 'beta-feature': 'random-variant' } }
        # Mock response for flags
        api_feature_flag_res = {
          flags: [
            {
              id: 1,
              name: '',
              key: 'beta-feature',
              active: true,
              is_simple_flag: false,
              rollout_percentage: 100
            }
          ]
        }

        stub_request(
          :get,
          'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
        ).to_return(status: 200, body: api_feature_flag_res.to_json)
        stub_request(:post, flags_endpoint)
          .to_return(status: 200, body: flags_response.to_json)
        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

        c.capture(
          {
            distinct_id: 'distinct_id',
            event: 'ruby test event',
            send_feature_flags: true
          }
        )
        properties = c.dequeue_last_message[:properties]
        expect(properties['$feature/beta-feature']).to eq(false)
        expect(properties['$active_feature_flags']).to eq([])
      end

      it 'captures feature flags with fallback to server when needed' do
        flags_response = { 'featureFlags' => { 'beta-feature' => 'random-variant', 'alpha-feature' => true,
                                               'off-feature' => false } }
        # Mock response for /flags
        api_feature_flag_res = {
          'flags' => [
            {
              'id' => 1,
              'name' => '',
              'key' => 'beta-feature',
              'active' => true,
              'is_simple_flag' => false,
              'rollout_percentage' => 100,
              'filters' => {
                'groups' => [
                  {
                    'properties' => [{ 'key' => 'regionXXX', 'value' => 'USA', 'type' => 'person' }],
                    'rollout_percentage' => 100
                  }
                ]
              }
            }
          ]
        }

        stub_request(
          :get,
          'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
        ).to_return(status: 200, body: api_feature_flag_res.to_json)
        stub_request(:post, flags_endpoint)
          .to_return(status: 200, body: flags_response.to_json)
        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

        c.capture(
          {
            distinct_id: 'distinct_id',
            event: 'ruby test event',
            send_feature_flags: true
          }
        )
        properties = c.dequeue_last_message[:properties]
        expect(properties['$feature/beta-feature']).to eq('random-variant')
        expect(properties['$feature/alpha-feature']).to eq(true)
        expect(properties['$feature/off-feature']).to eq(false)
        expect(properties['$active_feature_flags']).to eq(%w[beta-feature alpha-feature])
      end

      it 'captures active feature flags only' do
        flags_response = { 'featureFlags' => { 'beta-feature' => 'random-variant', 'alpha-feature' => true,
                                               'off-feature' => false } }
        stub_request(
          :get,
          'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
        ).to_return(status: 200, body: {}.to_json)
        stub_request(:post, flags_endpoint)
          .to_return(status: 200, body: flags_response.to_json)
        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

        c.capture(
          {
            distinct_id: 'distinct_id',
            event: 'ruby test event',
            send_feature_flags: true
          }
        )
        properties = c.dequeue_last_message[:properties]
        expect(properties['$feature/beta-feature']).to eq('random-variant')
        expect(properties['$feature/alpha-feature']).to eq(true)
        expect(properties['$active_feature_flags']).to eq(%w[beta-feature alpha-feature])
      end

      it 'captures feature flags when no personal API key is present' do
        flags_response = { 'featureFlags' => { 'beta-feature' => 'random-variant' } }
        # Mock response for flags

        stub_request(
          :get,
          'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
        ).to_return(status: 401, body: { 'error' => 'not authorized' }.to_json)
        stub_request(:post, flags_endpoint)
          .to_return(status: 200, body: flags_response.to_json)
        c = Client.new(api_key: API_KEY, test_mode: true)

        c.capture(
          {
            distinct_id: 'distinct_id',
            event: 'ruby test event',
            send_feature_flags: true
          }
        )
        properties = c.dequeue_last_message[:properties]
        expect(properties['$feature/beta-feature']).to eq('random-variant')
        expect(properties['$active_feature_flags']).to eq(['beta-feature'])

        assert_not_requested :get, 'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      end

      it 'manages memory well when sending feature flags' do
        api_feature_flag_res = {
          flags: [
            {
              id: 1,
              name: 'Beta Feature',
              key: 'beta-feature',
              active: true,
              filters: {
                groups: [
                  {
                    properties: [],
                    rollout_percentage: 100
                  }
                ]
              }
            }
          ]
        }
        stub_request(
          :get,
          'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
        ).to_return(status: 200, body: api_feature_flag_res.to_json)

        stub_const('PostHog::Defaults::MAX_HASH_SIZE', 10)
        stub_const('PostHog::VERSION', '1.2.4')

        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

        expect(c.instance_variable_get(:@distinct_id_has_sent_flag_calls).length).to eq(0)

        1000.times do |i|
          distinct_id = "some-distinct-id#{i}"
          c.get_feature_flag('beta-feature', distinct_id)

          captured_message = c.dequeue_last_message
          expect(captured_message[:distinct_id]).to eq(distinct_id)
          expect(captured_message[:event]).to eq('$feature_flag_called')
          expect(captured_message[:properties]).to eq(
            '$feature_flag' => 'beta-feature',
            '$feature_flag_response' => true,
            '$lib' => 'posthog-ruby',
            '$lib_version' => '1.2.4',
            '$is_server' => true,
            '$groups' => {},
            'locally_evaluated' => true
          )
          expect(c.instance_variable_get(:@distinct_id_has_sent_flag_calls).length <= 10).to eq(true)
        end
      end

      it '$feature_flag_called is called appropriately when querying flags' do
        api_feature_flag_res = {
          'flags' => [
            {
              'id' => 1,
              'name' => 'Beta Feature',
              'key' => 'beta-feature',
              'active' => true,
              'filters' => {
                'groups' => [
                  {
                    'properties' => [{ 'key' => 'region', 'value' => 'USA' }],
                    'rollout_percentage' => 100
                  }
                ]
              }
            },
            {
              'id' => 2,
              'name' => 'Beta Feature',
              'key' => 'decide-flag',
              'active' => true,
              'filters' => {
                'groups' => [
                  {
                    'properties' => [{ 'key' => 'region?????', 'value' => 'USA' }],
                    'rollout_percentage' => 100
                  }
                ]
              }
            }
          ]
        }

        stub_request(:post, flags_endpoint)
          .to_return(status: 200, body: { 'featureFlags' => { 'decide-flag' => 'decide-value' } }.to_json)

        stub_request(
          :get,
          'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
        ).to_return(status: 200, body: api_feature_flag_res.to_json)

        stub_const('PostHog::Defaults::MAX_HASH_SIZE', 10)
        stub_const('PostHog::VERSION', '1.2.4')

        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)
        allow(c).to receive(:capture)
        expect(c).to receive(:capture).with({
                                              distinct_id: 'some-distinct-id',
                                              event: '$feature_flag_called',
                                              properties: {
                                                '$feature_flag' => 'beta-feature',
                                                '$feature_flag_response' => true,
                                                'locally_evaluated' => true
                                              },
                                              groups: {}
                                            }).exactly(1).times
        expect(c.get_feature_flag('beta-feature', 'some-distinct-id',
                                  person_properties: { 'region' => 'USA', 'name' => 'Aloha' })).to eq(true)

        # reset capture mock
        RSpec::Mocks.space.proxy_for(c).reset
        allow(c).to receive(:capture)
        # called again for same user, shouldn't call capture again
        expect(c).not_to receive(:capture)
        expect(c.get_feature_flag('beta-feature', 'some-distinct-id',
                                  person_properties: { 'region' => 'USA', 'name' => 'Aloha' })).to eq(true)

        RSpec::Mocks.space.proxy_for(c).reset
        allow(c).to receive(:capture)
        # called for different user, should call capture again
        expect(c).to receive(:capture).with({
                                              distinct_id: 'some-distinct-id2',
                                              event: '$feature_flag_called',
                                              properties: {
                                                '$feature_flag' => 'beta-feature',
                                                '$feature_flag_response' => true,
                                                'locally_evaluated' => true
                                              },
                                              groups: {}
                                            }).exactly(1).times
        expect(c.get_feature_flag('beta-feature', 'some-distinct-id2',
                                  person_properties: { 'region' => 'USA', 'name' => 'Aloha' })).to eq(true)

        # called for different user, but send configuration is false, so should NOT call capture again
        expect(c.get_feature_flag(
                 'beta-feature',
                 'some-distinct-id23',
                 person_properties: { 'region' => 'USA', 'name' => 'Aloha' },
                 send_feature_flag_events: false
               )).to eq(true)

        # called for different flag, falls back to decide, should call capture again
        expect(c).to receive(:capture).with({
                                              distinct_id: 'some-distinct-id2345',
                                              event: '$feature_flag_called',
                                              properties: {
                                                '$feature_flag' => 'decide-flag',
                                                '$feature_flag_response' => 'decide-value',
                                                'locally_evaluated' => false
                                              },
                                              groups: { organization: 'org1' }
                                            }).exactly(1).times
        expect(c.get_feature_flag(
                 'decide-flag',
                 'some-distinct-id2345',
                 person_properties: { 'region' => 'USA', 'name' => 'Aloha' },
                 groups: { organization: 'org1' }
               )).to eq('decide-value')

        expect(c).not_to receive(:capture)
        expect(c.is_feature_enabled(
                 'decide-flag',
                 'some-distinct-id2345',
                 person_properties: { 'region' => 'USA', 'name' => 'Aloha' },
                 groups: { 'organization' => 'org1' }
               )).to eq(true)
      end

      context '$feature_flag_called group-context deduplication' do
        let(:group_flag_api_res) do
          {
            'flags' => [
              {
                'id' => 1,
                'name' => 'Group flag',
                'key' => 'group-flag',
                'active' => true,
                'filters' => {
                  'groups' => [
                    { 'properties' => [], 'rollout_percentage' => 100 }
                  ]
                }
              }
            ]
          }
        end

        let(:group_flag_client) do
          stub_request(
            :get,
            'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
          ).to_return(status: 200, body: group_flag_api_res.to_json)
          c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)
          allow(c).to receive(:capture)
          c
        end

        it 'fires once per distinct group context' do
          expect(group_flag_client).to receive(:capture).with(hash_including(
                                                                distinct_id: 'user-1',
                                                                event: '$feature_flag_called',
                                                                groups: { organization: 'org-a' }
                                                              )).exactly(1).times
          expect(group_flag_client).to receive(:capture).with(hash_including(
                                                                distinct_id: 'user-1',
                                                                event: '$feature_flag_called',
                                                                groups: { organization: 'org-b' }
                                                              )).exactly(1).times

          group_flag_client.get_feature_flag('group-flag', 'user-1', groups: { organization: 'org-a' })
          group_flag_client.get_feature_flag('group-flag', 'user-1', groups: { organization: 'org-b' })
        end

        [
          ['repeated calls with the same context', { organization: 'org-a' }, { organization: 'org-a' }],
          ['same groups in different key order',
           { organization: 'org-a', team: 'red' },
           { team: 'red', organization: 'org-a' }]
        ].each do |description, first_groups, second_groups|
          it "dedupes on #{description}" do
            expect(group_flag_client)
              .to receive(:capture).with(hash_including(event: '$feature_flag_called')).exactly(1).times

            group_flag_client.get_feature_flag('group-flag', 'user-1', groups: first_groups)
            group_flag_client.get_feature_flag('group-flag', 'user-1', groups: second_groups)
          end
        end
      end

      it 'captures groups' do
        client.capture(
          {
            distinct_id: 'distinct_id',
            event: 'test_event',
            groups: {
              'company' => 'id:5',
              'instance' => 'app.posthog.com'
            }
          }
        )
        properties = client.dequeue_last_message[:properties]
        expect(properties['$groups']).to eq({ 'company' => 'id:5', 'instance' => 'app.posthog.com' })
      end

      it 'captures uuid when provided' do
        allow(logger).to receive(:warn)

        client.capture(
          {
            distinct_id: 'distinct_id',
            event: 'test_event',
            uuid: '123e4567-e89b-12d3-a456-426614174000'
          }
        )
        last_message = client.dequeue_last_message
        expect(last_message['uuid']).to eq('123e4567-e89b-12d3-a456-426614174000')
        expect(logger).not_to have_received(:warn)
      end

      it 'falls back to a valid message_id when uuid is invalid' do
        client.capture(
          {
            distinct_id: 'distinct_id',
            event: 'test_event',
            uuid: 'i am obviously not a uuid',
            message_id: '123e4567-e89b-12d3-a456-426614174000'
          }
        )

        message = client.dequeue_last_message
        expect(message['uuid']).to eq('123e4567-e89b-12d3-a456-426614174000')
        expect(logger).to have_received(:warn).with(
          'UUID is not valid: i am obviously not a uuid. Ignoring it.'
        )
      end

      it 'generates a uuid when message_id is invalid' do
        client.capture(
          {
            distinct_id: 'distinct_id',
            event: 'test_event',
            message_id: 'i am also not a uuid'
          }
        )

        message = client.dequeue_last_message
        expect(message['uuid']).to match(/^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$/i)
        expect(logger).to have_received(:warn).with(
          'UUID is not valid: i am also not a uuid. Ignoring it.'
        )
      end

      it 'generates a uuid when uuid is absent' do
        allow(logger).to receive(:warn)

        client.capture(
          {
            distinct_id: 'distinct_id',
            event: 'test_event'
          }
        )

        message = client.dequeue_last_message
        expect(message['uuid']).to match(/^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$/i)
        expect(logger).not_to have_received(:warn)
      end

      it 'generates a uuid when provided uuid is invalid' do
        client.capture(
          {
            distinct_id: 'distinct_id',
            event: 'test_event',
            uuid: 'i am obviously not a uuid'
          }
        )

        message = client.dequeue_last_message
        expect(message['uuid']).to match(/^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$/i)
        expect(logger).to have_received(:warn).with(
          'UUID is not valid: i am obviously not a uuid. Ignoring it.'
        )
      end

      it 'captures feature flags with hash options' do
        flags_response = { featureFlags: { 'beta-feature': 'hash-variant' } }
        api_feature_flag_res = {
          flags: [
            {
              id: 1,
              name: 'Beta Feature',
              key: 'beta-feature',
              active: true,
              is_simple_flag: false,
              rollout_percentage: 100
            }
          ]
        }

        stub_request(
          :get,
          'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
        ).to_return(status: 200, body: api_feature_flag_res.to_json)
        stub_request(:post, flags_endpoint)
          .to_return(status: 200, body: flags_response.to_json)
        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

        c.capture(
          {
            distinct_id: 'distinct_id',
            event: 'ruby test event',
            send_feature_flags: {
              person_properties: { plan: 'premium' },
              group_properties: { company: { industry: 'tech' } }
            }
          }
        )
        properties = c.dequeue_last_message[:properties]
        expect(properties['$feature/beta-feature']).to eq(false)
        expect(properties['$active_feature_flags']).to eq([])
      end

      it 'captures feature flags with SendFeatureFlagsOptions object' do
        flags_response = { featureFlags: { 'beta-feature': 'object-variant' } }
        api_feature_flag_res = {
          flags: [
            {
              id: 1,
              name: 'Beta Feature',
              key: 'beta-feature',
              active: true,
              is_simple_flag: false,
              rollout_percentage: 100
            }
          ]
        }

        stub_request(
          :get,
          'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
        ).to_return(status: 200, body: api_feature_flag_res.to_json)
        stub_request(:post, flags_endpoint)
          .to_return(status: 200, body: flags_response.to_json)
        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

        options = PostHog::SendFeatureFlagsOptions.new(
          person_properties: { plan: 'enterprise' },
          group_properties: { company: { size: 'large' } }
        )

        c.capture(
          {
            distinct_id: 'distinct_id',
            event: 'ruby test event',
            send_feature_flags: options
          }
        )
        properties = c.dequeue_last_message[:properties]
        expect(properties['$feature/beta-feature']).to eq(false)
        expect(properties['$active_feature_flags']).to eq([])
      end

      it 'ignores feature flags with invalid send_feature_flags parameter' do
        stub_request(
          :get,
          'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
        ).to_return(status: 200, body: { flags: [] }.to_json)
        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

        c.capture(
          {
            distinct_id: 'distinct_id',
            event: 'ruby test event',
            send_feature_flags: 'invalid_string'
          }
        )
        properties = c.dequeue_last_message[:properties]
        expect(properties['$feature/beta-feature']).to be_nil
        expect(properties['$active_feature_flags']).to be_nil
      end

      it 'respects only_evaluate_locally option in SendFeatureFlagsOptions' do
        # Setup local flags that would normally trigger a server fallback
        api_feature_flag_res = {
          flags: [
            {
              id: 1,
              name: 'Beta Feature',
              key: 'beta-feature',
              active: true,
              filters: {
                groups: [
                  {
                    properties: [{ key: 'region', value: 'USA', type: 'person' }],
                    rollout_percentage: 100
                  }
                ]
              }
            }
          ]
        }
        stub_request(
          :get,
          'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
        ).to_return(status: 200, body: api_feature_flag_res.to_json)

        # This should NOT be called because only_evaluate_locally is true
        stub_request(:post, flags_endpoint)
          .to_return(status: 200, body: { featureFlags: { 'beta-feature' => 'server-value' } }.to_json)

        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

        # Use SendFeatureFlagsOptions with only_evaluate_locally: true
        options = PostHog::SendFeatureFlagsOptions.new(only_evaluate_locally: true)
        c.capture(
          {
            distinct_id: 'distinct_id',
            event: 'ruby test event',
            send_feature_flags: options
          }
        )

        properties = c.dequeue_last_message[:properties]

        # Since local evaluation fails (no region property provided) and only_evaluate_locally is true,
        # no server fallback should happen and feature flags should be empty
        expect(properties.key?('$feature/beta-feature')).to be_falsy
        expect(properties['$active_feature_flags']).to eq([])

        # Verify the server was not called
        assert_not_requested :post, flags_endpoint
      end

      it 'respects only_evaluate_locally option from hash' do
        # Setup local flags that would normally trigger a server fallback
        api_feature_flag_res = {
          flags: [
            {
              id: 1,
              name: 'Beta Feature',
              key: 'beta-feature',
              active: true,
              filters: {
                groups: [
                  {
                    properties: [{ key: 'region', value: 'USA', type: 'person' }],
                    rollout_percentage: 100
                  }
                ]
              }
            }
          ]
        }
        stub_request(
          :get,
          'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
        ).to_return(status: 200, body: api_feature_flag_res.to_json)

        # This should NOT be called because only_evaluate_locally is true
        stub_request(:post, flags_endpoint)
          .to_return(status: 200, body: { featureFlags: { 'beta-feature' => 'server-value' } }.to_json)

        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

        # Use hash with only_evaluate_locally: true
        c.capture(
          {
            distinct_id: 'distinct_id',
            event: 'ruby test event',
            send_feature_flags: { only_evaluate_locally: true }
          }
        )

        properties = c.dequeue_last_message[:properties]

        # Since local evaluation fails (no region property provided) and only_evaluate_locally is true,
        # no server fallback should happen and feature flags should be empty
        expect(properties.key?('$feature/beta-feature')).to be_falsy
        expect(properties['$active_feature_flags']).to eq([])

        # Verify the server was not called
        assert_not_requested :post, flags_endpoint
      end

      it 'handles explicit false value for only_evaluate_locally correctly' do
        # Setup local flags that would require server fallback (complex property matching)
        api_feature_flag_res = {
          flags: [
            {
              id: 1,
              name: 'Beta Feature',
              key: 'beta-feature',
              active: true,
              filters: {
                groups: [
                  {
                    properties: [{ key: 'region', value: 'USA', type: 'person' }],
                    rollout_percentage: 100
                  }
                ]
              }
            }
          ]
        }
        stub_request(
          :get,
          'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
        ).to_return(status: 200, body: api_feature_flag_res.to_json)

        # This SHOULD be called because only_evaluate_locally is explicitly false
        stub_request(:post, flags_endpoint)
          .to_return(status: 200, body: { featureFlags: { 'beta-feature' => 'server-value' } }.to_json)

        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

        # Use hash with explicit only_evaluate_locally: false (this was the bug!)
        # Note: We don't provide the 'region' property, so local evaluation fails
        c.capture(
          {
            distinct_id: 'distinct_id',
            event: 'ruby test event',
            send_feature_flags: { only_evaluate_locally: false, 'only_evaluate_locally' => true }
          }
        )

        properties = c.dequeue_last_message[:properties]

        # Since only_evaluate_locally is explicitly false (not nil), should fallback to server
        expect(properties['$feature/beta-feature']).to eq('server-value')
        expect(properties['$active_feature_flags']).to eq(['beta-feature'])

        # Verify the server was called because only_evaluate_locally was false
        assert_requested :post, flags_endpoint, times: 1
      end
      it 'generates a uuid when provided uuid is not a string' do
        client.capture(
          {
            distinct_id: 'distinct_id',
            event: 'test_event',
            uuid: { 'not a uuid' => 'not a uuid' }
          }
        )

        message = client.dequeue_last_message
        expect(message['uuid']).to match(/^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$/i)
        expect(logger).to have_received(:warn).with(
          'UUID is not a string. Ignoring it.'
        )
      end
    end

    describe '#before_send' do
      it 'can edit events in before_send' do
        client = Client.new(api_key: API_KEY, test_mode: true, before_send: lambda { |message|
          message[:inserted] = true
          message[:event] = 'edited_event'
          message
        })

        client.capture(
          {
            distinct_id: 'distinct_id',
            event: 'test_event'
          }
        )
        last_message = client.dequeue_last_message
        expect(last_message[:event]).to eq('edited_event')
        expect(last_message[:inserted]).to eq(true)
      end

      it 'can reject events in before_send' do
        client = Client.new(api_key: API_KEY, test_mode: true, before_send: lambda { |_message|
        })

        allow(logger).to receive(:warn)

        # Spy on the queue's << operator
        queue = client.instance_variable_get(:@queue)
        allow(queue).to receive(:<<)

        client.capture(
          {
            distinct_id: 'distinct_id',
            event: 'test_event'
          }
        )

        expect(queue).not_to have_received(:<<)
        expect(logger).to have_received(:warn).with('Event test_event was rejected in beforeSend function')
      end

      it 'warns when event is emptied by before_send' do
        client = Client.new(api_key: API_KEY, test_mode: true, before_send: lambda { |_message|
          {}
        })

        allow(logger).to receive(:warn)

        # Spy on the queue's << operator
        queue = client.instance_variable_get(:@queue)
        allow(queue).to receive(:<<)

        client.capture(
          {
            distinct_id: 'distinct_id',
            event: 'test_event'
          }
        )

        expect(queue).not_to have_received(:<<)
        warning_message = 'Event test_event has no properties after beforeSend function, this is likely an error'
        expect(logger).to have_received(:warn).with(warning_message)
      end

      it 'drops queued events when before_send mutates and then raises without raising to the caller' do
        client = Client.new(api_key: API_KEY, test_mode: true, before_send: lambda { |message|
          message[:event] = 'mutated_event'
          raise 'e by gum'
        })
        queue = client.instance_variable_get(:@queue)
        allow(queue).to receive(:<<)

        result = nil
        expect do
          result = client.capture(
            {
              distinct_id: 'distinct_id',
              event: 'test_event'
            }
          )
        end.not_to raise_error

        expect(result).to be(false)
        expect(queue).not_to have_received(:<<)
        expect(client.queued_messages).to eq(0)
        expect(logger).to have_received(:error).with('Error in beforeSend function - dropping event: e by gum')
      end

      it 'drops synchronous events when before_send mutates and then raises without raising to the caller' do
        client = Client.new(api_key: API_KEY, sync_mode: true, before_send: lambda { |message|
          message[:event] = 'mutated_event'
          raise 'e by gum'
        })
        expect(client).not_to receive(:send_sync)

        result = nil
        expect do
          result = client.capture(
            {
              distinct_id: 'distinct_id',
              event: 'test_event'
            }
          )
        end.not_to raise_error

        expect(result).to be(false)
        expect(client.queued_messages).to eq(0)
        expect(logger).to have_received(:error).with('Error in beforeSend function - dropping event: e by gum')
      end

      it 'runs an array of before_send hooks in order, each receiving the previous result' do
        first = lambda { |message|
          message[:order] = 'first'
          message
        }
        second = lambda { |message|
          message[:order] += '-second'
          message[:event] = 'edited_event'
          message
        }
        client = Client.new(api_key: API_KEY, test_mode: true, before_send: [first, second])

        client.capture(
          {
            distinct_id: 'distinct_id',
            event: 'test_event'
          }
        )

        last_message = client.dequeue_last_message
        expect(last_message[:event]).to eq('edited_event')
        expect(last_message[:order]).to eq('first-second')
      end

      it 'stops the chain and drops the event when a hook rejects it' do
        later_hook_called = false
        dropping = ->(_message) {}
        later = lambda { |message|
          later_hook_called = true
          message
        }
        client = Client.new(api_key: API_KEY, test_mode: true, before_send: [dropping, later])

        allow(logger).to receive(:warn)
        queue = client.instance_variable_get(:@queue)
        allow(queue).to receive(:<<)

        client.capture(
          {
            distinct_id: 'distinct_id',
            event: 'test_event'
          }
        )

        expect(later_hook_called).to be(false)
        expect(queue).not_to have_received(:<<)
        expect(logger).to have_received(:warn).with('Event test_event was rejected in beforeSend function')
      end

      it 'stops the chain and drops the event when a hook raises' do
        later_hook_called = false
        transforming = lambda { |message|
          message[:event] = 'mutated_event'
          message
        }
        throwing = ->(_message) { raise 'e by gum' }
        later = lambda { |message|
          later_hook_called = true
          message
        }
        client = Client.new(api_key: API_KEY, test_mode: true, before_send: [transforming, throwing, later])

        queue = client.instance_variable_get(:@queue)
        allow(queue).to receive(:<<)

        result = nil
        expect do
          result = client.capture(
            {
              distinct_id: 'distinct_id',
              event: 'test_event'
            }
          )
        end.not_to raise_error

        expect(result).to be(false)
        expect(later_hook_called).to be(false)
        expect(queue).not_to have_received(:<<)
        expect(client.queued_messages).to eq(0)
        expect(logger).to have_received(:error).with('Error in beforeSend function - dropping event: e by gum')
      end

      it 'sends the event unchanged when before_send is an empty array' do
        client = Client.new(api_key: API_KEY, test_mode: true, before_send: [])

        client.capture(
          {
            distinct_id: 'distinct_id',
            event: 'test_event'
          }
        )

        expect(client.dequeue_last_message[:event]).to eq('test_event')
      end
    end

    describe 'request context' do
      it 'keeps context helpers internal rather than exposing new public client methods' do
        expect { PostHog::Internal }.to raise_error(NameError)

        %i[
          with_context
          enter_context
          get_context
          identify_context
          set_context_session
          tag_context
        ].each do |method_name|
          expect(client).not_to respond_to(method_name)
          expect(PostHog).not_to respond_to(method_name)
        end
      end

      it 'applies context distinct_id, session_id, and properties to capture' do
        context_class.with_context(
          distinct_id: 'context-user',
          session_id: 'context-session',
          properties: { 'plan' => 'pro' }
        ) do
          client.capture(event: 'context_event')
        end

        message = client.dequeue_last_message
        expect(message[:distinct_id]).to eq('context-user')
        expect(message[:properties]['$session_id']).to eq('context-session')
        expect(message[:properties]['plan']).to eq('pro')
        expect(message[:properties]).not_to have_key('$process_person_profile')
      end

      it 'allows explicit distinct_id and properties to override context' do
        context_class.with_context(
          distinct_id: 'context-user',
          session_id: 'context-session',
          properties: { 'plan' => 'free' }
        ) do
          client.capture(
            event: 'override_event',
            distinct_id: 'explicit-user',
            properties: { 'plan' => 'paid', '$session_id' => 'explicit-session' }
          )
        end

        message = client.dequeue_last_message
        expect(message[:distinct_id]).to eq('explicit-user')
        expect(message[:properties]['plan']).to eq('paid')
        expect(message[:properties]['$session_id']).to eq('explicit-session')
      end

      it 'inherits nested context by default and isolates fresh context' do
        context_class.with_context(
          distinct_id: 'outer-user',
          session_id: 'outer-session',
          properties: { 'outer' => true, 'shared' => 'parent' }
        ) do
          context_class.with_context(properties: { 'inner' => true, 'shared' => 'child' }) do
            client.capture(event: 'inherited_event')
          end

          context_class.with_context({ properties: { 'fresh' => true } }, fresh: true) do
            client.capture(event: 'fresh_event')
          end
        end

        inherited = client.dequeue_last_message
        fresh = client.dequeue_last_message

        expect(inherited[:distinct_id]).to eq('outer-user')
        expect(inherited[:properties]['$session_id']).to eq('outer-session')
        expect(inherited[:properties]['outer']).to be true
        expect(inherited[:properties]['inner']).to be true
        expect(inherited[:properties]['shared']).to eq('child')

        expect(fresh[:distinct_id]).to be_a(String)
        expect(fresh[:distinct_id]).not_to eq('outer-user')
        expect(fresh[:properties]['$process_person_profile']).to be false
        expect(fresh[:properties]).not_to have_key('outer')
        expect(fresh[:properties]).not_to have_key('$session_id')
        expect(fresh[:properties]['fresh']).to be true
      end

      it 'allows a child context session_id to override the inherited session_id' do
        context_class.with_context(session_id: 'outer-session') do
          context_class.with_context(session_id: 'inner-session') do
            client.capture(event: 'session_override_event', distinct_id: 'user')
          end
        end

        message = client.dequeue_last_message
        expect(message[:properties]['$session_id']).to eq('inner-session')
      end

      it 'restores context after the block exits' do
        context_class.with_context(distinct_id: 'context-user') do
          client.capture(event: 'inside_context')
        end
        client.capture(event: 'outside_context')

        inside = client.dequeue_last_message
        outside = client.dequeue_last_message
        expect(inside[:distinct_id]).to eq('context-user')
        expect(outside[:distinct_id]).not_to eq('context-user')
        expect(outside[:properties]['$process_person_profile']).to be false
      end

      it 'isolates context across concurrent threads' do
        threads = 5.times.map do |index|
          Thread.new do
            context_class.with_context(
              distinct_id: "user-#{index}",
              session_id: "session-#{index}",
              properties: { 'index' => index }
            ) do
              client.capture(event: 'thread_event')
            end
          end
        end
        threads.each(&:join)

        messages = 5.times.map { client.dequeue_last_message }
        messages.each do |message|
          index = message[:properties]['index']
          expect(message[:distinct_id]).to eq("user-#{index}")
          expect(message[:properties]['$session_id']).to eq("session-#{index}")
        end
      end

      it 'applies context to exception capture and allows explicit overrides' do
        context_class.with_context(
          distinct_id: 'context-user',
          session_id: 'context-session',
          properties: { 'request_id' => 'ctx-req' }
        ) do
          begin
            raise StandardError, 'context error'
          rescue StandardError => e
            client.capture_exception(e)
          end

          begin
            raise StandardError, 'explicit error'
          rescue StandardError => e
            client.capture_exception(
              e,
              'explicit-user',
              { '$session_id' => 'explicit-session', 'request_id' => 'explicit-req' }
            )
          end
        end

        context_message = client.dequeue_last_message
        explicit_message = client.dequeue_last_message

        expect(context_message[:event]).to eq('$exception')
        expect(context_message[:distinct_id]).to eq('context-user')
        expect(context_message[:properties]['$session_id']).to eq('context-session')
        expect(context_message[:properties]['request_id']).to eq('ctx-req')
        expect(context_message[:properties]).not_to have_key('$process_person_profile')

        expect(explicit_message[:distinct_id]).to eq('explicit-user')
        expect(explicit_message[:properties]['$session_id']).to eq('explicit-session')
        expect(explicit_message[:properties]['request_id']).to eq('explicit-req')
      end
    end

    describe '#identify' do
      it 'errors without any user id' do
        expect { client.identify({}) }.to raise_error(ArgumentError)
      end

      [
        { distinct_id: 'user', properties: { plan: 'pro' } },
        { 'distinct_id' => 'user', 'properties' => { 'plan' => 'pro' } }
      ].each do |attributes|
        it "enqueues identify with #{attributes.keys.first.class} keys" do
          expect(client.identify(attributes)).to be(true)
          expect(client.queued_messages).to eq(1)
          message = client.dequeue_last_message

          expect(message).to include(distinct_id: 'user', event: '$identify')
          expect(message[:$set].transform_keys(&:to_s)).to eq('plan' => 'pro')
          expect(client.queued_messages).to eq(0)
        end
      end

      it 'keeps person properties in $set and out of the event properties' do
        client.identify(distinct_id: 'user', properties: { email: 'user@example.com', 'plan' => 'pro' })
        message = client.dequeue_last_message

        expect(message[:$set]).to eq(email: 'user@example.com', 'plan' => 'pro')
        expect(message[:properties]).to eq(
          '$lib' => 'posthog-ruby',
          '$lib_version' => PostHog::VERSION.to_s,
          '$is_server' => true
        )
      end

      it 'converts time and date properties into iso8601 format' do
        client.identify(
          {
            distinct_id: 'user',
            properties: {
              time: Time.utc(2013),
              time_with_zone: Time.zone.parse('2013-01-01'),
              date_time: DateTime.new(2013, 1, 1),
              date: Date.new(2013, 1, 1),
              nottime: 'x'
            }
          }
        )

        properties = client.dequeue_last_message[:$set] # NB!!!!!

        date_time = DateTime.new(2013, 1, 1)
        expect(Time.iso8601(properties[:time])).to eq(date_time)
        expect(Time.iso8601(properties[:time_with_zone])).to eq(date_time)
        expect(Time.iso8601(properties[:date_time])).to eq(date_time)

        date = Date.new(2013, 1, 1)
        expect(Date.iso8601(properties[:date])).to eq(date)

        expect(properties[:nottime]).to eq('x')
      end
    end

    describe '#group_identify' do
      [
        [{ group_type: 'organization' }, 'group_key must be given'],
        [{ group_key: 'id:5' }, 'group type must be given']
      ].each do |attributes, message|
        it "rejects missing group identity: #{message}" do
          expect { client.group_identify(attributes) }.to raise_error(ArgumentError, message)
          expect(client.queued_messages).to eq(0)
        end
      end

      it 'identifies group with unique id' do
        client.group_identify(
          {
            group_type: 'organization',
            group_key: 'id:5',
            properties: {
              trait: 'value'
            }
          }
        )
        msg = client.dequeue_last_message

        expect(msg[:properties][:$group_key]).to eq('id:5')
        expect(msg[:distinct_id]).to eq('$organization_id:5')
        expect(msg[:event]).to eq('$groupidentify')
        expect(msg[:properties][:$group_type]).to eq('organization')
        expect(msg[:properties][:$group_set][:trait]).to eq('value')
      end

      it 'allows passing optional distinct_id to identify group' do
        client.group_identify(
          {
            group_type: 'organization',
            group_key: 'id:5',
            properties: {
              trait: 'value'
            },
            distinct_id: '123'
          }
        )
        msg = client.dequeue_last_message

        expect(msg[:distinct_id]).to eq('123')
        expect(msg[:event]).to eq('$groupidentify')
        expect(msg[:properties][:$group_type]).to eq('organization')
        expect(msg[:properties][:$group_set][:trait]).to eq('value')
      end

      it 'sets $is_server at the top level, not inside $group_set' do
        client.group_identify(group_type: 'organization', group_key: 'id:5', properties: { trait: 'value' })
        msg = client.dequeue_last_message

        expect(msg[:properties]['$is_server']).to be true
        expect(msg[:properties][:$group_set]).not_to have_key('$is_server')
      end
    end

    describe '#alias' do
      it 'errors without from' do
        expect { client.alias distinct_id: 1234 }.to raise_error(ArgumentError)
      end

      it 'errors without to' do
        expect { client.alias alias: 1234 }.to raise_error(ArgumentError)
      end

      [
        { distinct_id: 'user', alias: 'anonymous' },
        { 'distinct_id' => 'user', 'alias' => 'anonymous' }
      ].each do |attributes|
        it "enqueues alias with #{attributes.keys.first.class} keys" do
          expect(client.alias(attributes)).to be(true)
          expect(client.queued_messages).to eq(1)
          message = client.dequeue_last_message

          expect(message).to include(distinct_id: 'user', event: '$create_alias')
          expect(message[:properties]).to include(distinct_id: 'user', alias: 'anonymous')
          expect(client.queued_messages).to eq(0)
        end
      end

      it 'sets distinct_id property' do
        client.alias(
          {
            distinct_id: 'old_user',
            alias: 'new_user'
          }
        )

        message = client.dequeue_last_message
        expect(message).to include(
          {
            type: 'alias',
            distinct_id: 'old_user',
            event: '$create_alias'
          }
        )
        expect(message[:properties]).to include(
          distinct_id: 'old_user',
          alias: 'new_user'
        )
      end
    end

    describe '#flush' do
      before do
        clients_queue = client.instance_variable_get(:@queue)
        empyting_worker = Class.new(NoopWorker) do # A worker that empties jobs
          def run
            @queue.clear
          end
        end.new(clients_queue)
        client.instance_variable_set(:@worker, empyting_worker)
      end

      it 'waits for the queue to finish on a flush' do
        client.identify Queued::IDENTIFY
        client.capture Queued::CAPTURE
        client.flush

        expect(client.queued_messages).to eq(0)
      end

      it 'returns true when the queue drains' do
        PostHog::Transport.stub = true
        async_client = Client.new(api_key: API_KEY)
        async_client.capture Queued::CAPTURE

        expect(async_client.flush(timeout: 5)).to eq(true)
        expect(async_client.queued_messages).to eq(0)
      ensure
        async_client&.shutdown
        PostHog::Transport.stub = false
      end

      it 'returns false when the queue does not drain before the timeout' do
        client.instance_variable_set(:@worker, stuck_worker)

        client.capture Queued::CAPTURE

        expect(client.flush(timeout: 0.2)).to eq(false)
        expect(client.queued_messages).to eq(1)
      ensure
        stuck_worker.shutdown
        client.instance_variable_get(:@worker_thread)&.join
      end

      unless defined?(JRUBY_VERSION)
        it 'completes when the process forks' do
          client.identify Queued::IDENTIFY

          pid = Process.fork do
            client.capture Queued::CAPTURE
            flushed = client.flush(timeout: 1)
            exit!(flushed && client.queued_messages.zero? ? 0 : 1)
          end

          _, status = Process.wait2(pid)
          expect(status).to be_success
        end

        it 'completes after fork when the async worker has a partial batch' do
          PostHog::Transport.stub = true
          async_client = Client.new(api_key: API_KEY, batch_size: 10, flush_interval_seconds: 60)
          worker = async_client.instance_variable_get(:@worker)
          queue = async_client.instance_variable_get(:@queue)

          async_client.capture(Queued::CAPTURE)
          eventually do
            expect(queue).to be_empty
            expect(worker.is_requesting?).to eq(true)
          end

          reader, writer = IO.pipe
          pid = Process.fork do
            reader.close
            flush_thread = Thread.new { async_client.flush }
            result = flush_thread.join(0.5) == flush_thread ? 'returned' : 'hung'
            flush_thread.kill if flush_thread.alive?
            writer.write(result)
            writer.close
            exit! 0
          end

          writer.close
          result = reader.read
          Process.wait(pid)
          reader.close

          expect(result).to eq('returned')
        ensure
          async_client&.shutdown
          PostHog::Transport.stub = false
        end
      end
    end

    describe '#shutdown' do
      it 'returns true when pending events are sent' do
        PostHog::Transport.stub = true
        async_client = Client.new(api_key: API_KEY)
        async_client.capture Queued::CAPTURE

        expect(async_client.shutdown(timeout: 5)).to eq(true)
        expect(async_client.queued_messages).to eq(0)
      ensure
        PostHog::Transport.stub = false
      end

      it 'returns true when an in-flight request completes before the timeout' do
        async_client = Client.new(api_key: API_KEY, batch_size: 1)
        worker = async_client.instance_variable_get(:@worker)
        transport = worker.instance_variable_get(:@transport)
        sending = Queue.new
        allow(transport).to receive(:send) do
          sending << true
          sleep(0.05)
          PostHog::Response.new(200, nil)
        end

        async_client.capture Queued::CAPTURE
        sending.pop

        expect(async_client.shutdown(timeout: 0.2)).to eq(true)
      ensure
        async_client&.shutdown
      end

      it 'returns false while a dequeued event is still being processed' do
        queue = client.instance_variable_get(:@queue)
        worker = Class.new do
          def initialize(queue)
            @queue = queue
            @flush_requested = Queue.new
            @dequeued = Queue.new
            @release = Queue.new
            @state_mutex = Mutex.new
            @requesting = false
          end

          def run
            @flush_requested.pop
            @state_mutex.synchronize { @requesting = true }
            @queue.pop
            @dequeued << true
            @release.pop
            @state_mutex.synchronize { @requesting = false }
          end

          def is_requesting?
            @state_mutex.synchronize { @requesting }
          end

          def request_flush
            @flush_requested << true
          end

          def notify; end

          def shutdown
            @dequeued.pop
          end

          def release
            @release << true
          end
        end.new(queue)
        client.instance_variable_set(:@worker, worker)

        client.capture Queued::CAPTURE

        expect(client.shutdown(timeout: 0.01)).to eq(false)
      ensure
        worker&.release
        client.instance_variable_get(:@worker_thread)&.join
      end

      it 'returns the completed result to concurrent callers' do
        async_client = Client.new(api_key: API_KEY, batch_size: 1)
        worker = async_client.instance_variable_get(:@worker)
        transport = worker.instance_variable_get(:@transport)
        sending = Queue.new
        release_send = Queue.new
        allow(transport).to receive(:send) do
          sending << true
          release_send.pop
          PostHog::Response.new(200, nil)
        end

        async_client.capture Queued::CAPTURE
        sending.pop
        first_shutdown = Thread.new { async_client.shutdown(timeout: 0.5) }
        shutdown_mutex = async_client.instance_variable_get(:@shutdown_mutex)
        loop do
          shutdown_started = shutdown_mutex.synchronize do
            async_client.instance_variable_get(:@shutdown)
          end
          break if shutdown_started

          Thread.pass
        end
        second_shutdown = Thread.new { async_client.shutdown(timeout: 0.5) }
        eventually { expect(second_shutdown.status).to eq('sleep') }

        release_send << true

        expect(first_shutdown.value).to eq(true)
        expect(second_shutdown.value).to eq(true)
      ensure
        release_send&.push(true) if first_shutdown&.alive?
        first_shutdown&.join
        second_shutdown&.join
        async_client&.shutdown
      end

      it 'returns false when the queue does not drain before the timeout' do
        client.instance_variable_set(:@worker, stuck_worker)

        client.capture Queued::CAPTURE

        expect(client.shutdown(timeout: 0.2)).to eq(false)
        eventually { expect(client.instance_variable_get(:@worker_thread)).not_to be_alive }
        expect(client.shutdown).to eq(false)
        expect(client.queued_messages).to eq(1)
      end

      it 'does not wait past the timeout for a worker that is still sending' do
        client.instance_variable_set(:@worker, stuck_worker)
        allow(stuck_worker).to receive(:shutdown)
        client.capture Queued::CAPTURE

        started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        expect(client.shutdown(timeout: 0.2)).to eq(false)
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at).to be < 0.7
      ensure
        stuck_worker.instance_variable_get(:@stop) << true
      end

      it 'clears feature flag call dedupe cache' do
        client.instance_variable_get(:@distinct_id_has_sent_flag_calls)['user'] = ['flag_true']

        client.shutdown

        expect(client.instance_variable_get(:@distinct_id_has_sent_flag_calls).length).to eq(0)
      end

      it 'is idempotent and stops accepting new events' do
        worker = instance_spy(PostHog::NoopWorker, is_requesting?: false)
        client.instance_variable_set(:@worker, worker)

        expect { 2.times { client.shutdown } }.to_not raise_error

        expect(worker).to have_received(:shutdown).once
        expect(client.capture(Queued::CAPTURE)).to eq(false)
      end
    end

    %i[flush shutdown].each do |method|
      describe "##{method} with NoopWorker" do
        it 'clears queued test mode events without hanging' do
          test_client = Client.new(api_key: API_KEY, test_mode: true)
          test_client.capture(Queued::CAPTURE)

          thread = Thread.new { test_client.public_send(method) }
          begin
            expect(thread.join(1)).to eq(thread)
            thread.value
          ensure
            thread.kill if thread.alive?
          end
          expect(test_client.queued_messages).to eq(0)
        end
      end
    end

    describe 'feature flags' do
      it 'returns defaults without requests when the client is disabled' do
        disabled_client = Client.new(api_key: " \n\t ", test_mode: true)

        expect(disabled_client.instance_variable_get(:@feature_flags_poller)).to be_nil
        expect(disabled_client.get_remote_config_payload('remote-config')).to be_nil
        expect(disabled_client.get_feature_flag('flag', 'some id')).to be_nil
        expect(disabled_client.get_feature_flag_result('flag', 'some id')).to be_nil
        expect(disabled_client.get_feature_flag_payload('flag', 'some id')).to be_nil
        expect(disabled_client.get_all_flags('some id')).to eq({})
        expect(disabled_client.get_all_flags_and_payloads('some id')).to eq(
          { featureFlags: {}, featureFlagPayloads: {} }
        )

        flags = disabled_client.evaluate_flags('some id')
        expect(flags.keys).to eq([])
        expect(flags.enabled?('flag')).to eq(false)
        expect(flags.get_flag('flag')).to be_nil
        expect(flags.get_flag_payload('flag')).to be_nil

        expect(WebMock).not_to have_requested(:get, /.*/)
        expect(WebMock).not_to have_requested(:post, /.*/)
      end

      it 'evaluates flags correctly' do
        api_feature_flag_res = {
          flags: [
            {
              id: 719,
              name: '',
              key: 'simple_flag',
              active: true,
              is_simple_flag: true,
              rollout_percentage: nil,
              filters: {
                groups: [
                  { properties: [], rollout_percentage: nil }
                ]
              }
            },
            {
              id: 720,
              name: '',
              key: 'disabled_flag',
              active: false,
              is_simple_flag: true,
              filters: {
                groups: [
                  { properties: [], rollout_percentage: nil }
                ]
              }
            },
            {
              id: 721,
              name: '',
              key: 'complex_flag',
              active: true,
              is_simple_flag: false,
              rollout_percentage: nil,
              filters: {
                groups: [
                  { properties: [], rollout_percentage: nil }
                ]
              }
            }
          ]
        }

        flags_response = { featureFlags: { complex_flag: true } }

        # Mock response for api/feature_flag
        stub_request(
          :get,
          'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
        ).to_return(status: 200, body: api_feature_flag_res.to_json)

        # Mock response for `/flags`
        stub_request(:post, flags_endpoint)
          .to_return(status: 200, body: flags_response.to_json)

        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

        expect(c.is_feature_enabled('simple_flag', 'some id')).to eq(true)
        expect(c.is_feature_enabled('disabled_flag', 'some id')).to eq(false)
        expect(c.is_feature_enabled('complex_flag', 'some id')).to eq(true)
      end

      it 'doesnt fail without a personal api key' do
        client = Client.new(api_key: API_KEY, test_mode: true)

        stub_request(:post, flags_endpoint)
          .to_return(status: 200, body: { 'featureFlags' => { 'some_key' => true } }.to_json)

        expect(client.is_feature_enabled('some_key', 'some id')).to eq(true)
      end

      it 'default properties get added properly' do
        client = Client.new(api_key: API_KEY, test_mode: true)

        stub_request(:post, flags_endpoint)
          .to_return(status: 200, body: {
            'featureFlags' => { 'beta-feature' => 'random-variant', 'alpha-feature' => true,
                                'off-feature' => false }, 'featureFlagPayloads' => {}
          }.to_json)

        client.get_feature_flag(
          'random_key',
          'some_id',
          groups: { 'company' => 'id:5', 'instance' => 'app.posthog.com' },
          person_properties: { 'x1' => 'y1' },
          group_properties: { 'company' => { 'x' => 'y' } }
        )
        assert_requested :post, flags_endpoint, times: 1
        expect(WebMock).to have_requested(:post, flags_endpoint).with(
          body: {
            'distinct_id' => 'some_id',
            'groups' => { 'company' => 'id:5', 'instance' => 'app.posthog.com' },
            'group_properties' => {
              'company' => { '$group_key' => 'id:5', 'x' => 'y' },
              'instance' => { '$group_key' => 'app.posthog.com' }
            },
            'person_properties' => { 'x1' => 'y1' }, 'geoip_disable' => false, 'token' => 'testsecret'
          }
        )

        WebMock.reset_executed_requests!

        client.get_feature_flag(
          'random_key',
          'some_id',
          groups: { 'company' => 'id:5', 'instance' => 'app.posthog.com' },
          person_properties: { 'distinct_id' => 'override' },
          group_properties: { 'company' => { '$group_key' => 'group_override' } }
        )

        assert_requested :post, flags_endpoint, times: 1
        expect(WebMock).to have_requested(:post, flags_endpoint).with(
          body: {
            'distinct_id' => 'some_id',
            'groups' => { 'company' => 'id:5', 'instance' => 'app.posthog.com' },
            'group_properties' => {
              'company' => { '$group_key' => 'group_override' },
              'instance' => { '$group_key' => 'app.posthog.com' }
            },
            'person_properties' => { 'distinct_id' => 'override' },
            'geoip_disable' => false, 'token' => 'testsecret'
          }
        )
        WebMock.reset_executed_requests!

        # test nones
        client.get_all_flags_and_payloads('some_id', groups: {}, person_properties: nil, group_properties: nil)
        assert_requested :post, flags_endpoint, times: 1
        expect(WebMock).to have_requested(:post, flags_endpoint).with(
          body: { 'distinct_id' => 'some_id', 'groups' => {}, 'group_properties' => {},
                  'person_properties' => {}, 'geoip_disable' => false, 'token' => 'testsecret' }
        )
        WebMock.reset_executed_requests!

        client.get_all_flags('some_id', groups: { 'company' => 'id:5' }, person_properties: nil, group_properties: nil)
        assert_requested :post, flags_endpoint, times: 1
        expect(WebMock).to have_requested(:post, flags_endpoint).with(
          body: {
            'distinct_id' => 'some_id',
            'groups' => { 'company' => 'id:5' },
            'group_properties' => { 'company' => { '$group_key' => 'id:5' } },
            'person_properties' => {},
            'geoip_disable' => false, 'token' => 'testsecret'
          }
        )
        WebMock.reset_executed_requests!

        client.get_feature_flag_payload(
          'random_key',
          'some_id',
          groups: {},
          person_properties: nil,
          group_properties: nil
        )
        assert_requested :post, flags_endpoint, times: 1
        expect(WebMock).to have_requested(:post, flags_endpoint).with(
          body: { 'distinct_id' => 'some_id', 'groups' => {}, 'group_properties' => {},
                  'person_properties' => {}, 'geoip_disable' => false, 'token' => 'testsecret' }
        )
        WebMock.reset_executed_requests!

        client.is_feature_enabled('random_key', 'some_id', groups: {}, person_properties: nil, group_properties: nil)
        assert_requested :post, flags_endpoint, times: 1
        expect(WebMock).to have_requested(:post, flags_endpoint).with(
          body: { 'distinct_id' => 'some_id', 'groups' => {}, 'group_properties' => {},
                  'person_properties' => {}, 'geoip_disable' => false, 'token' => 'testsecret' }
        )
        WebMock.reset_executed_requests!
      end
    end

    describe '#capture_exception' do
      before do
        allow($stderr).to receive(:puts)
      end

      it 'captures exception' do
        begin
          raise StandardError, 'Test exception'
        rescue StandardError => e
          client.capture_exception(e, 'user-123', { 'user_agent' => 'Test Agent', 'request_id' => 'req-123' })
          expect(client.capture_exception(e)).to be(false)
        end

        message = client.dequeue_last_message

        expect(message[:event]).to eq('$exception')
        expect(message[:distinct_id]).to eq('user-123')
        expect(message[:properties]['$exception_list'].first['type']).to eq('StandardError')
        expect(message[:properties]['$exception_list'].first['value']).to eq('Test exception')

        expect(message[:properties]).not_to have_key('$process_person_profile')

        expect(message[:properties]['user_agent']).to eq('Test Agent')
        expect(message[:properties]['request_id']).to eq('req-123')
      end

      describe 'ambient trace context' do
        let(:trace_api) { Module.new }
        let(:trace_id) { '0123456789abcdef0123456789abcdef' }
        let(:span_id) { '0123456789abcdef' }
        let(:span_context) { double('span context', valid?: true, hex_trace_id: trace_id, hex_span_id: span_id) }
        let(:span) { double('span', context: span_context, recording?: false) }

        before do
          stub_const('OpenTelemetry::Trace', trace_api)
          allow(trace_api).to receive(:current_span).and_return(span)
        end

        [
          ['sampled', '0123456789abcdef0123456789abcdef', '0123456789abcdef', true],
          ['unsampled', '0123456789abcdef0123456789abcdef', '0123456789abcdef', false],
          ['with leading zeros', '00000000000000000000000000000003', '0000000000000004', true]
        ].each do |name, trace_id, span_id, sampled|
          it "adds IDs from a valid span #{name}" do
            allow(span_context).to receive_messages(hex_trace_id: trace_id, hex_span_id: span_id)
            allow(span_context).to receive(:trace_flags).and_return(double('trace flags', sampled?: sampled))

            client.capture_exception(StandardError.new('example error'), 'example-user')

            message = client.dequeue_last_message
            expect(message[:event]).to eq('$exception')
            expect(message[:properties]).to include('$trace_id' => trace_id, '$span_id' => span_id)
          end
        end

        [
          ['no active span', false, '0' * 32, '0' * 16],
          ['zero trace ID', true, '0' * 32, '0123456789abcdef'],
          ['zero span ID', true, '0123456789abcdef0123456789abcdef', '0' * 16],
          ['short trace ID', true, '1234', '0123456789abcdef'],
          ['non-hex span ID', true, '0123456789abcdef0123456789abcdef', 'not-a-hex-string']
        ].each do |name, valid, trace_id, span_id|
          it "captures without derived IDs for #{name}" do
            allow(span_context).to receive_messages(valid?: valid, hex_trace_id: trace_id, hex_span_id: span_id)

            client.capture_exception(StandardError.new('example error'), 'example-user')

            message = client.dequeue_last_message
            expect(message[:event]).to eq('$exception')
            expect(message[:properties]).not_to have_key('$trace_id')
            expect(message[:properties]).not_to have_key('$span_id')
          end
        end

        [StandardError, LoadError].each do |error_class|
          it "still captures if reading the span raises #{error_class}" do
            allow(trace_api).to receive(:current_span).and_raise(error_class, 'example lookup failure')

            client.capture_exception(StandardError.new('example error'), 'example-user')

            message = client.dequeue_last_message
            expect(message[:event]).to eq('$exception')
            expect(message[:properties]).not_to have_key('$trace_id')
            expect(message[:properties]).not_to have_key('$span_id')
          end
        end

        [
          ['string trace only', { '$trace_id' => 'request-trace' }, {},
           { '$trace_id' => 'request-trace', '$span_id' => '0123456789abcdef' }],
          ['symbol span only', { :$span_id => 'request-span' }, {},
           { '$trace_id' => '0123456789abcdef0123456789abcdef', :$span_id => 'request-span' }],
          ['both string IDs', { '$trace_id' => 'request-trace', '$span_id' => 'request-span' }, {},
           { '$trace_id' => 'request-trace', '$span_id' => 'request-span' }],
          ['both symbol IDs', { :$trace_id => 'request-trace', :$span_id => 'request-span' }, {},
           { :$trace_id => 'request-trace', :$span_id => 'request-span' }],
          ['nil and empty IDs', { '$trace_id' => nil, :$span_id => '' }, {},
           { '$trace_id' => nil, :$span_id => '' }],
          ['explicit string trace ID', { :$trace_id => 'request-trace' }, { '$trace_id' => 'caller-trace' },
           { '$trace_id' => 'caller-trace', '$span_id' => '0123456789abcdef' }],
          ['explicit symbol span ID', { '$span_id' => 'request-span' }, { :$span_id => 'caller-span' },
           { '$trace_id' => '0123456789abcdef0123456789abcdef', :$span_id => 'caller-span' }]
        ].each do |name, request_properties, caller_properties, expected_ids|
          it "keeps request and caller trace properties for #{name}" do
            context_class.with_context(properties: request_properties.freeze) do
              client.capture_exception(StandardError.new('example error'), 'example-user', caller_properties.freeze)
            end

            properties = client.dequeue_last_message[:properties]
            actual_ids = properties.select { |key, _| ['$trace_id', '$span_id'].include?(key.to_s) }
            expect(actual_ids).to eq(expected_ids)
          end
        end

        it 'keeps caller-supplied properties ahead of derived IDs' do
          properties = { '$trace_id' => 'caller-trace', '$span_id' => 'caller-span' }.freeze

          client.capture_exception(StandardError.new('example error'), 'example-user', properties)

          expect(client.dequeue_last_message[:properties]).to include(properties)
        end

        it 'still captures when the OpenTelemetry API is not installed' do
          hide_const('OpenTelemetry')

          client.capture_exception(StandardError.new('example error'), 'example-user')

          message = client.dequeue_last_message
          expect(message[:event]).to eq('$exception')
          expect(message[:properties]).not_to have_key('$trace_id')
          expect(message[:properties]).not_to have_key('$span_id')
        end
      end

      describe 'with the real OpenTelemetry API' do
        before do
          require 'opentelemetry-api'
        rescue LoadError
          skip 'Install the gemfiles/otel.gemfile bundle to run OpenTelemetry integration'
        end

        [0, 1].each do |trace_flags|
          it "reads the active span with trace flags #{trace_flags} and clears context after its scope" do
            trace_id = '00000000000000000000000000000003'
            span_id = '0000000000000004'
            context = OpenTelemetry::Trace::SpanContext.new(
              trace_id: [trace_id].pack('H*'),
              span_id: [span_id].pack('H*'),
              trace_flags: OpenTelemetry::Trace::TraceFlags.from_byte(trace_flags)
            )
            span = OpenTelemetry::Trace.non_recording_span(context)

            OpenTelemetry::Trace.with_span(span) do
              client.capture_exception(StandardError.new('example error'), 'example-user')
            end

            expect(client.dequeue_last_message[:properties]).to include('$trace_id' => trace_id, '$span_id' => span_id)

            client.capture_exception(StandardError.new('outside span'), 'example-user')

            properties = client.dequeue_last_message[:properties]
            expect(properties).not_to have_key('$trace_id')
            expect(properties).not_to have_key('$span_id')
          end
        end
      end

      it 'emits the SDK-generated exception timestamp in UTC' do
        allow(Time).to receive(:now).and_return(Time.new(2024, 7, 16, 13, 30, Rational(123, 1000), '+09:30'))

        client.capture_exception(StandardError.new('Test exception'), 'user-123')

        expect(client.dequeue_last_message[:timestamp]).to eq('2024-07-16T04:00:00.123Z')
      end

      it 'does not mark an exception when it could not be queued' do
        error = StandardError.new('boom')
        allow(client).to receive(:capture).and_return(false, true)

        expect(client.capture_exception(error)).to be(false)
        expect(client.capture_exception(error)).to be(true)
        expect(client.capture_exception(error)).to be(false)
      end

      %i[dup clone].each do |operation|
        it "captures a distinct exception created with #{operation}" do
          error = StandardError.new('boom')
          expect(client.capture_exception(error)).to be(true)

          copy = error.public_send(operation)
          expect(client.capture_exception(copy)).to be(true)
          expect(client.capture_exception(copy)).to be(false)
          expect(client.queued_messages).to eq(2)
        end
      end

      it 'captures a replacement exception raised with a different message' do
        error = StandardError.new('original')
        client.capture_exception(error)

        expect { raise error, 'different failure' }.to raise_error('different failure') do |replacement|
          expect(client.capture_exception(replacement)).to be(true)
        end

        expect(client.queued_messages).to eq(2)
        expect(client.dequeue_last_message[:properties]['$exception_list'].first['value']).to eq('original')
        expect(client.dequeue_last_message[:properties]['$exception_list'].first['value']).to eq('different failure')
      end

      %i[instance_variable_get instance_variable_set].each do |operation|
        it "still captures when the exception marker's #{operation} fails" do
          error = StandardError.new('boom')
          allow(error).to receive(operation).and_raise(StandardError, 'marker failed')

          expect(client.capture_exception(error)).to be(true)
          expect(client.queued_messages).to eq(1)
        end
      end

      it 'can capture frozen exceptions' do
        expect(client.capture_exception(StandardError.new('boom').freeze)).to be(true)
      end

      it 'captures the full cause chain outermost-first' do
        begin
          begin
            raise ArgumentError, 'Root cause'
          rescue ArgumentError
            raise StandardError, 'Wrapper error'
          end
        rescue StandardError => e
          client.capture_exception(e, 'user-123')
          expect(client.capture_exception(e.cause)).to be(false)
        end

        message = client.dequeue_last_message
        exception_list = message[:properties]['$exception_list']

        expect(exception_list.length).to eq(2)
        expect(exception_list[0]['type']).to eq('StandardError')
        expect(exception_list[0]['mechanism']['type']).to eq('generic')
        expect(exception_list[0]['mechanism']['handled']).to be true
        expect(exception_list[1]['type']).to eq('ArgumentError')
        expect(exception_list[1]['mechanism']['type']).to eq('chained')
        expect(exception_list[1]['mechanism']['parent_id']).to eq(0)
      end

      it 'applies a custom mechanism' do
        begin
          raise StandardError, 'Test exception'
        rescue StandardError => e
          client.capture_exception(e, 'user-123', {}, mechanism: { 'type' => 'rails', 'handled' => false })
        end

        message = client.dequeue_last_message
        mechanism = message[:properties]['$exception_list'].first['mechanism']

        expect(mechanism['type']).to eq('rails')
        expect(mechanism['handled']).to be false
      end

      it 'generates UUID as distinct_id when none was provided' do
        begin
          raise StandardError, 'Test error'
        rescue StandardError => e
          client.capture_exception(e)
        end

        message = client.dequeue_last_message

        expect(message[:distinct_id]).to be_a(String)
        expect(message[:distinct_id].length).to eq(36)
        expect(message[:properties]['$process_person_profile']).to be false
      end
    end

    describe 'release id from POSTHOG_RELEASE_ID' do
      let(:release_id) { '01928f3c-6f1d-7c5e-9a1b-2c3d4e5f6a7b' }
      let(:release_id_env) { release_id }
      let(:client) { Client.new(api_key: API_KEY, test_mode: true) }

      before do
        allow(ENV).to receive(:fetch).and_call_original
        allow(ENV).to receive(:fetch).with('POSTHOG_RELEASE_ID', nil).and_return(release_id_env)
      end

      {
        'capture' => ->(c) { c.capture(distinct_id: 'user', event: 'Event') },
        'capture_exception' => ->(c) { c.capture_exception(StandardError.new('boom'), 'user') },
        'identify' => ->(c) { c.identify(distinct_id: 'user', properties: { 'plan' => 'pro' }) },
        'group_identify' => ->(c) { c.group_identify(group_type: 'company', group_key: 'id:5') },
        'alias' => ->(c) { c.alias(distinct_id: 'user', alias: 'anon') }
      }.each do |method_name, call|
        it "sends $release_id on #{method_name} events" do
          call.call(client)

          expect(client.dequeue_last_message[:properties]['$release_id']).to eq(release_id)
        end
      end

      it 'keeps $release_id out of the person and group properties' do
        client.identify(distinct_id: 'user', properties: { 'plan' => 'pro' })
        expect(client.dequeue_last_message[:$set]).to eq('plan' => 'pro')

        client.group_identify(group_type: 'company', group_key: 'id:5', properties: { 'name' => 'Acme' })
        expect(client.dequeue_last_message[:properties][:$group_set]).to eq('name' => 'Acme')
      end

      [
        ['a string key', { '$release_id' => 'explicit' }, '$release_id'],
        ['a symbol key', { '$release_id': 'explicit' }, :$release_id]
      ].each do |description, properties, key|
        it "keeps an explicit $release_id passed with #{description}" do
          client.capture(distinct_id: 'user', event: 'Event', properties: properties)

          sent = client.dequeue_last_message[:properties]
          expect(sent[key]).to eq('explicit')
          expect(sent.keys.count { |k| k.to_s == '$release_id' }).to eq(1)
        end
      end

      it 'sends $release_id on a non-exception event that carries $app_namespace and $app_version' do
        client.capture(distinct_id: 'user', event: 'Save',
                       properties: { '$app_namespace' => 'com.example.app', '$app_version' => '1.2.3' })

        expect(client.dequeue_last_message[:properties]['$release_id']).to eq(release_id)
      end

      [
        ['string', { '$app_namespace' => 'com.example.app', '$app_version' => '1.2.3' }],
        ['symbol', { '$app_namespace': 'com.example.app', '$app_build': '7' }]
      ].each do |description, properties|
        it "leaves $release_id off an exception that carries app properties with #{description} keys" do
          client.capture_exception(StandardError.new('boom'), 'user', properties)

          expect(client.dequeue_last_message[:properties].keys.map(&:to_s)).not_to include('$release_id')
        end
      end

      it 'sends $release_id on an exception that carries only $app_namespace' do
        client.capture_exception(StandardError.new('boom'), 'user', { '$app_namespace' => 'com.example.app' })

        expect(client.dequeue_last_message[:properties]['$release_id']).to eq(release_id)
      end

      [
        ['a non-exception event', ->(c, props) { c.capture(distinct_id: 'user', event: 'Save', properties: props) }],
        ['an exception', ->(c, props) { c.capture_exception(StandardError.new('boom'), 'user', props) }]
      ].each do |description, call|
        [{ '$release_id' => nil }, { '$release_id': nil }].each do |properties|
          it "keeps an explicit nil #{properties.keys.first.inspect} on #{description}" do
            call.call(client, properties)

            sent = client.dequeue_last_message[:properties]
            expect(sent.keys.select { |k| k.to_s == '$release_id' }).to eq(properties.keys)
            expect(sent[properties.keys.first]).to be_nil
          end
        end
      end

      it 'passes $release_id to before_send, which can remove it' do
        client = Client.new(
          api_key: API_KEY,
          test_mode: true,
          before_send: lambda do |event|
            event[:properties].delete('$release_id')
            event
          end
        )
        client.capture(distinct_id: 'user', event: 'Event')

        expect(client.dequeue_last_message[:properties]).not_to have_key('$release_id')
      end

      context 'when the value has surrounding whitespace' do
        let(:release_id_env) { "  #{release_id}\n" }

        it 'trims it' do
          client.capture(distinct_id: 'user', event: 'Event')

          expect(client.dequeue_last_message[:properties]['$release_id']).to eq(release_id)
        end
      end

      [nil, '', "  \n"].each do |value|
        context "when the variable is #{value.inspect}" do
          let(:release_id_env) { value }

          it 'omits $release_id' do
            client.capture(distinct_id: 'user', event: 'Event')

            expect(client.dequeue_last_message[:properties]).not_to have_key('$release_id')
          end
        end
      end
    end

    describe 'error_tracking release option' do
      let(:release_id_env) { nil }
      let(:release) { { name: 'my-app', version: 'abc123' } }
      let(:client) { Client.new(api_key: API_KEY, test_mode: true, error_tracking: { release: release }) }

      before do
        allow(ENV).to receive(:fetch).and_call_original
        allow(ENV).to receive(:fetch).with('POSTHOG_RELEASE_ID', nil).and_return(release_id_env)
      end

      def exception_properties(additional_properties = {})
        client.capture_exception(StandardError.new('boom'), 'user', additional_properties)
        client.dequeue_last_message[:properties]
      end

      def release_properties_of(properties)
        properties.select { |key, _| %w[$release_id $app_namespace $app_version $app_build].include?(key.to_s) }
      end

      it 'sends the name and version as app properties on exceptions' do
        expect(release_properties_of(exception_properties)).to eq(
          '$app_namespace' => 'my-app', '$app_version' => 'abc123'
        )
      end

      context 'with a build' do
        let(:release) { { name: 'my-app', version: 'abc123', build: '42' } }

        it 'sends it as $app_build' do
          expect(exception_properties).to include('$app_build' => '42')
        end
      end

      context 'with string keys and surrounding whitespace' do
        let(:release) { { 'name' => ' my-app ', 'version' => "abc123\n", 'build' => ' 42 ' } }
        let(:client) { Client.new(api_key: API_KEY, test_mode: true, error_tracking: { 'release' => release }) }

        it 'reads the keys and trims the values' do
          expect(release_properties_of(exception_properties)).to eq(
            '$app_namespace' => 'my-app', '$app_version' => 'abc123', '$app_build' => '42'
          )
        end
      end

      context 'with a blank build' do
        let(:release) { { name: 'my-app', version: 'abc123', build: '  ' } }

        it 'omits $app_build' do
          expect(exception_properties).not_to have_key('$app_build')
        end
      end

      context 'with a release id' do
        let(:release) { { id: ' release-id ' } }

        it 'sends the trimmed id as $release_id on exceptions' do
          expect(release_properties_of(exception_properties)).to eq('$release_id' => 'release-id')
        end
      end

      it 'sends the release on an exception sent through capture' do
        client.capture(distinct_id: 'user', event: '$exception', properties: { '$exception_list' => [] })

        expect(client.dequeue_last_message[:properties]).to include('$app_namespace' => 'my-app')
      end

      it 'does not send the release on other events' do
        client.capture(distinct_id: 'user', event: 'Event')

        expect(release_properties_of(client.dequeue_last_message[:properties])).to be_empty
      end

      context 'when POSTHOG_RELEASE_ID is set' do
        let(:release_id_env) { 'env-release-id' }

        it 'sends the option instead of the env id on exceptions' do
          expect(release_properties_of(exception_properties)).to eq(
            '$app_namespace' => 'my-app', '$app_version' => 'abc123'
          )
        end

        it 'still sends the env id on other events' do
          client.capture(distinct_id: 'user', event: 'Event')

          expect(release_properties_of(client.dequeue_last_message[:properties])).to eq(
            '$release_id' => 'env-release-id'
          )
        end
      end

      [
        ['$release_id', { '$release_id' => 'explicit' }],
        ['$app_namespace and $app_version', { '$app_namespace' => 'other-app', '$app_version' => '2.0' }],
        ['$app_namespace and $app_build as symbol keys', { '$app_namespace': 'other-app', '$app_build': '7' }]
      ].each do |description, properties|
        it "keeps a release the exception sets with #{description}" do
          expect(release_properties_of(exception_properties(properties))).to eq(properties)
        end
      end

      it 'keeps a nil $release_id the exception sets instead of the option' do
        expect(release_properties_of(exception_properties('$release_id' => nil))).to eq('$release_id' => nil)
      end

      it 'replaces an incomplete release the exception sets with only $app_namespace' do
        expect(release_properties_of(exception_properties('$app_namespace' => 'other-app'))).to eq(
          '$app_namespace' => 'my-app', '$app_version' => 'abc123'
        )
      end

      it 'replaces an incomplete symbol-keyed release without adding a string twin' do
        expect(release_properties_of(exception_properties('$app_namespace': 'other-app'))).to eq(
          '$app_namespace' => 'my-app', '$app_version' => 'abc123'
        )
      end
      it 'keeps a release the request context sets' do
        context_class.with_context(properties: { '$release_id' => 'context-release-id' }) do
          client.capture_exception(StandardError.new('boom'), 'user')
        end

        expect(release_properties_of(client.dequeue_last_message[:properties])).to eq(
          '$release_id' => 'context-release-id'
        )
      end

      [
        { id: 'release-id', name: 'my-app', version: 'abc123' },
        { id: 'release-id', build: '42' },
        { id: '  ' },
        { name: 'my-app' },
        { version: 'abc123' },
        { name: 'my-app', version: '  ' },
        { name: :my_app, version: 'abc123' },
        { name: 'my-app', version: 'abc123', build: 42 },
        'my-app@abc123'
      ].each do |invalid_release|
        context "with #{invalid_release.inspect}" do
          let(:release) { invalid_release }
          let(:release_id_env) { 'env-release-id' }

          it 'ignores it with a warning and sends the env id' do
            expect(release_properties_of(exception_properties)).to eq('$release_id' => 'env-release-id')
            expect(logger).to have_received(:warn).with(/Ignoring the error_tracking option/)
          end
        end
      end

      it 'ignores an error_tracking option that is not a hash with a warning' do
        client = Client.new(api_key: API_KEY, test_mode: true, error_tracking: 'my-app@abc123')
        client.capture_exception(StandardError.new('boom'), 'user')

        expect(release_properties_of(client.dequeue_last_message[:properties])).to be_empty
        expect(logger).to have_received(:warn).with(/Ignoring the error_tracking option/)
      end

      [nil, {}, { release: nil }].each do |error_tracking|
        it "sends no release and no warning for error_tracking: #{error_tracking.inspect}" do
          client = Client.new(api_key: API_KEY, test_mode: true, error_tracking: error_tracking)
          client.capture_exception(StandardError.new('boom'), 'user')

          expect(release_properties_of(client.dequeue_last_message[:properties])).to be_empty
          expect(logger).not_to have_received(:warn).with(/error_tracking/)
        end
      end
    end

    context 'common' do
      let(:message_id) { '123e4567-e89b-12d3-a456-426614174000' }

      let(:data) do
        { distinct_id: 1, alias: 3, message_id: message_id, event: 'cockatoo' }
      end

      %i[capture identify alias].each do |method_name|
        it "returns false for #{method_name} if queue is full" do
          client.instance_variable_set(:@max_queue_size, 1)

          expect(client.send(method_name, data)).to eq(true)
          expect(client.send(method_name, data)).to eq(false) # Queue is full
        end
      end

      it 'does not exceed max queue size with concurrent producers' do
        client.instance_variable_set(:@max_queue_size, 1)
        queue = client.instance_variable_get(:@queue)

        class << queue
          alias_method :original_length_for_concurrency_spec, :length

          # Widen the old check-then-push TOCTOU window. The production fix holds
          # @queue_mutex across both this length check and the subsequent push, so
          # concurrent producers cannot observe the same stale queue length.
          def length
            value = original_length_for_concurrency_spec
            Thread.pass
            sleep 0.001
            value
          end
        end

        threads = 20.times.map do |index|
          Thread.new { client.capture(event: 'concurrent', distinct_id: index.to_s) }
        end
        threads.each(&:join)

        expect(queue.length).to eq(1)
      end

      %i[capture identify alias].each do |method_name|
        it "normalizes deprecated metadata into canonical fields for #{method_name}" do
          client.send(method_name, data)
          message = client.dequeue_last_message

          expect(message).not_to have_key(:messageId)
          expect(message).not_to have_key(:library)
          expect(message).not_to have_key(:library_version)
          expect(message['uuid']).to eq(message_id)
          expect(message[:properties]['$lib']).to eq('posthog-ruby')
          expect(message[:properties]['$lib_version']).to eq(PostHog::VERSION.to_s)
        end
      end
    end
  end
end
