# frozen_string_literal: true

require 'spec_helper'

module PostHog
  describe 'configured super properties' do
    let(:context_class) { PostHog.const_get(:Internal).const_get(:Context) }
    let(:logger) { instance_double(Logger) }
    let(:client) do
      Client.new(
        api_key: API_KEY,
        test_mode: true,
        super_properties: { 'environment' => 'production', 'region' => 'us' }
      )
    end

    before do
      allow(PostHog::Logging).to receive(:logger).and_return(logger)
      allow(logger).to receive(:warn)
      allow(logger).to receive(:info)
      allow(logger).to receive(:debug)
      allow(logger).to receive(:error)
    end

    it 'attaches them to the first captured event' do
      client.capture(distinct_id: 'user', event: 'First Action')

      expect(client.dequeue_last_message[:properties]).to include(
        'environment' => 'production',
        'region' => 'us'
      )
    end

    it 'attaches them to exceptions, identify, group_identify and alias' do
      client.capture_exception(StandardError.new('boom'), 'user')
      expect(client.dequeue_last_message[:properties]).to include('environment' => 'production')

      client.identify(distinct_id: 'user', properties: { 'plan' => 'pro' })
      identify_message = client.dequeue_last_message
      expect(identify_message[:properties]).to include('environment' => 'production')
      # Person properties belong in "$set" only, so the super properties stay out of it.
      expect(identify_message[:$set]).to eq({ 'plan' => 'pro' })

      client.group_identify(group_type: 'company', group_key: 'acme', properties: { 'name' => 'Acme' })
      expect(client.dequeue_last_message[:properties]).to include('environment' => 'production')

      client.alias(distinct_id: 'user', alias: 'user-2')
      expect(client.dequeue_last_message[:properties]).to include('environment' => 'production')
    end

    it 'lets the caller, the request context and the SDK own a key they also set' do
      client.capture(distinct_id: 'user', event: 'Override Check', properties: { 'environment' => 'staging' })
      properties = client.dequeue_last_message[:properties]
      expect(properties['environment']).to eq('staging')
      expect(properties['region']).to eq('us')

      context_class.with_context(properties: { 'region' => 'eu' }) do
        client.capture(distinct_id: 'user', event: 'Context Check')
      end
      expect(client.dequeue_last_message[:properties]).to include('region' => 'eu', 'environment' => 'production')

      labelled = Client.new(api_key: API_KEY, test_mode: true, super_properties: { '$lib' => 'not-the-sdk' })
      labelled.capture(distinct_id: 'user', event: 'Lib Check')
      expect(labelled.dequeue_last_message[:properties]['$lib']).to eq('posthog-ruby')
    end

    it 'resolves a caller symbol key against a configured string key' do
      client.capture(distinct_id: 'user', event: 'Symbol Check', properties: { environment: 'staging' })

      properties = client.dequeue_last_message[:properties]
      expect(properties).not_to have_key('environment')
      expect(properties[:environment]).to eq('staging')
    end

    it 'keeps a configured $process_person_profile off the identity events' do
      personless = Client.new(
        api_key: API_KEY,
        test_mode: true,
        super_properties: { 'environment' => 'production', '$process_person_profile' => false }
      )

      personless.capture(distinct_id: 'user', event: 'Regular Event')
      expect(personless.dequeue_last_message[:properties]['$process_person_profile']).to be(false)

      personless.identify(distinct_id: 'user', properties: { 'plan' => 'pro' })
      identify_message = personless.dequeue_last_message
      expect(identify_message[:properties]).not_to have_key('$process_person_profile')
      expect(identify_message[:properties]).to include('environment' => 'production')

      personless.capture(distinct_id: 'user', event: '$set', properties: { '$set' => { 'plan' => 'pro' } })
      expect(personless.dequeue_last_message[:properties]).not_to have_key('$process_person_profile')
    end

    it 'leaves the personless default alone when a configured value already answers it' do
      personless = Client.new(
        api_key: API_KEY,
        test_mode: true,
        super_properties: { '$process_person_profile' => true }
      )

      personless.capture(event: 'No Identity')

      expect(personless.dequeue_last_message[:properties]['$process_person_profile']).to be(true)
    end

    it 'keeps them off minimal $feature_flag_called events' do
      client.capture(
        distinct_id: 'user',
        event: '$feature_flag_called',
        properties: { '$feature_flag' => 'test-flag', '$feature_flag_response' => true },
        _minimal_flag_called_event: true
      )

      properties = client.dequeue_last_message[:properties]
      expect(properties).to include('$feature_flag' => 'test-flag')
      expect(properties).not_to have_key('environment')
    end

    it 'converts configured dates once, at initialization' do
      dated = Client.new(
        api_key: API_KEY,
        test_mode: true,
        super_properties: { 'deployed_at' => Time.utc(2024, 1, 2, 11, 4, 5, 123_000) }
      )

      dated.identify(distinct_id: 'user')

      expect(dated.dequeue_last_message[:properties]['deployed_at']).to eq('2024-01-02T11:04:05.123Z')
    end

    it 'ignores an option that is not a hash, with a warning' do
      expect(logger).to receive(:warn).with(/must be a Hash/)

      invalid = Client.new(api_key: API_KEY, test_mode: true, super_properties: 'production')
      invalid.capture(distinct_id: 'user', event: 'Still Works')

      expect(invalid.dequeue_last_message[:properties]).to include('$lib' => 'posthog-ruby')
    end

    it 'changes nothing when the option is absent or empty' do
      [nil, {}].each do |value|
        plain = Client.new(api_key: API_KEY, test_mode: true, super_properties: value)
        plain.capture(distinct_id: 'user', event: 'Plain')

        expect(plain.dequeue_last_message[:properties].keys).to contain_exactly('$lib', '$lib_version', '$is_server')
      end
    end
  end
end
