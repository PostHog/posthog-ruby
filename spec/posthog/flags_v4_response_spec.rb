# frozen_string_literal: true

require 'spec_helper'
require 'digest'

# The files in fixtures/feature_flag_rules_v2 are copied unchanged from a released
# PostHog/posthog-sdk-test-harness contract. SOURCE.json records the release and each file's digest.
module PostHog
  describe 'reading the /flags?v=4 response' do
    fixture_dir = File.join(__dir__, 'fixtures', 'feature_flag_rules_v2')
    readers = JSON.parse(File.read(File.join(fixture_dir, 'readers.json')))
    value_corpus = JSON.parse(File.read(File.join(fixture_dir, 'v2_value_evaluation.json')))

    let(:flags_endpoint) { 'https://us.i.posthog.com/flags/?v=4' }
    let(:definitions_endpoint) { 'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true' }
    let(:logger) { instance_spy(Logger) }
    let(:client) { Client.new(api_key: API_KEY, test_mode: true) }

    def respond_with(response)
      body = response.is_a?(String) ? response : JSON.generate(response)
      stub_request(:post, flags_endpoint).to_return(status: 200, body: body)
    end

    def response_with(flags)
      { 'flags' => flags, 'errorsWhileComputingFlags' => false, 'requestId' => 'request-1',
        'evaluatedAt' => 1_800_000_000_000 }
    end

    def set_member(document, path, value)
      *parents, last = path
      parents.reduce(document) { |target, token| target[token] }[last] = value
    end

    # Applies a fixture case: copies its template, removes members, then sets members.
    def build_case(fixture, test_case)
      document = JSON.parse(JSON.generate(fixture['templates'][test_case['template']]))
      tokens = ->(pointer) { pointer.split('/').drop(1).map { |token| token.gsub('~1', '/').gsub('~0', '~') } }
      test_case.fetch('remove', []).each do |pointer|
        *parents, last = tokens.call(pointer)
        parents.reduce(document) { |target, token| target[token] }.delete(last)
      end
      test_case.fetch('set', {}).each { |pointer, value| set_member(document, tokens.call(pointer), value) }
      document
    end

    def typed_record(value = 'compact', changes = {})
      record = {
        'key' => 'garden-layout', 'value' => value,
        'reason' => { 'code' => 'targeting_match', 'condition_index' => 0, 'description' => 'Matched rule 1' },
        'metadata' => {
          'id' => 201, 'version' => 7, 'config_version' => 2, 'has_experiment' => false, 'payload' => nil,
          'rule_type' => 'targeted_release', 'rule_id' => '10000000-0000-4000-8000-000000000001'
        }
      }
      changes.each { |path, changed| set_member(record, path.split('.'), changed) }
      record
    end

    def older_record(changes = {})
      record = {
        'key' => 'garden-layout', 'enabled' => true, 'variant' => 'compact',
        'reason' => { 'code' => 'condition_match', 'condition_index' => 0, 'description' => 'Matched' },
        'metadata' => { 'id' => 202, 'version' => 9, 'payload' => '{"columns":2}' }
      }
      changes.each { |path, changed| set_member(record, path.split('.'), changed) }
      record
    end

    def read(raw)
      FlagRecordReader.read('garden-layout', JSON.parse(JSON.generate(raw), symbolize_names: true))
    end

    def legacy_value(value)
      case value
      when nil then false
      when Numeric, Hash then true
      else value
      end
    end

    it 'vendors the contract fixtures unchanged from the recorded release' do
      source = JSON.parse(File.read(File.join(fixture_dir, 'SOURCE.json')))
      expect(source['release']).to eq('1.43.1')
      source['files'].each do |name, entry|
        expect(Digest::SHA256.file(File.join(fixture_dir, name)).hexdigest).to eq(entry['sha256']), name
      end
    end

    describe 'contract reader cases' do
      readers['cases'].each do |test_case|
        it "reads #{test_case['id']}" do
          response = build_case(readers, test_case)
          reader = test_case['reader']
          key = reader['requested_key']
          respond_with(response)
          snapshot = client.evaluate_flags('user')
          raw = response['flags'][key]

          if raw.nil?
            expect(snapshot.get_flag(key)).to be_nil
            next
          end

          details = snapshot.instance_variable_get(:@flags).merge(
            snapshot.instance_variable_get(:@failed_flags)
          ).fetch(key).details
          expect(details.unreadable?).to eq(reader['error_code'] == 'PARSE_ERROR')
          expect(details.metadata&.config_version).to eq(reader['config_version'])

          expected = if details.unreadable? then false
                     elsif raw['failed'] then nil
                     else legacy_value(raw.key?('value') ? raw['value'] : reader['value'])
                     end
          expect(snapshot.get_flag(key)).to eq(expected)
          expect(client.get_feature_flag(key, 'user')).to eq(expected)
          expect(snapshot.get_flag_payload(key)).to eq(reader['legacy_payload']) if reader.key?('legacy_payload')
        end
      end
    end

    describe 'legacy rendering of the value corpus' do
      successes = value_corpus['cases'].select { |test_case| test_case['expected']['status'] == 'success' }

      it 'has cases' do
        expect(successes).not_to be_empty
      end

      successes.each do |test_case|
        it "renders #{test_case['id']}" do
          value = test_case['expected']['value']
          legacy = test_case['legacy']
          respond_with(response_with('garden-layout' => typed_record(value)))
          snapshot = client.evaluate_flags('user')
          payload = value.is_a?(Numeric) || value.is_a?(Hash) ? value : nil

          expect(snapshot.get_flag('garden-layout')).to eq(legacy['value'])
          expect(snapshot.get_flag_payload('garden-layout')).to eq(payload)
          result = client.get_feature_flag_result('garden-layout', 'user')
          expect([result.enabled?, result.variant, result.payload]).to eq(
            [legacy['enabled'], legacy['variant'], payload]
          )
          expect(client.get_all_flags('user')).to eq('garden-layout' => legacy['value'])
        end
      end
    end

    it 'keeps the typed value, reason and rule metadata of a record on the snapshot' do
      respond_with(response_with('garden-layout' => typed_record(
        { 'columns' => 2 },
        'metadata.variant_key' => 'arm_a', 'metadata.forced_variant' => true, 'metadata.id' => 201.0
      )))
      snapshot = client.evaluate_flags('user').only(['garden-layout'])
      details = snapshot.instance_variable_get(:@flags).fetch('garden-layout').details

      expect(details).to have_attributes(value: { columns: 2 }, unreadable_field: nil)
      expect(details.reason).to have_attributes(code: 'targeting_match', condition_index: 0)
      expect(details.metadata).to have_attributes(
        id: 201, version: 7, config_version: 2, rule_type: 'targeted_release',
        rule_id: '10000000-0000-4000-8000-000000000001', variant_key: 'arm_a', forced_variant: true
      )
      expect(details.metadata.id).to be_an(Integer)
    end

    it 'ignores a payload sent with a number, and keeps one sent with a boolean' do
      respond_with(response_with(
                     'number' => typed_record(0, 'metadata.payload' => '{"sent":true}'),
                     'boolean' => typed_record(true, 'metadata.payload' => '{"sent":true}')
                   ))
      snapshot = client.evaluate_flags('user')

      expect(snapshot.get_flag('number')).to be(true)
      expect(snapshot.get_flag_payload('number')).to eq(0)
      expect(snapshot.get_flag_payload('boolean')).to eq('sent' => true)
    end

    it 'reads a number without metadata' do
      expect(read('value' => 3)).to have_attributes(value: 3, enabled: true, payload: '3', failed: nil)
    end

    it 'gives a failed record no value and no payload, whatever it carries' do
      record = read(typed_record('compact', 'failed' => true, 'metadata.payload' => '{"columns":2}'))

      expect(record).to have_attributes(
        value: nil, enabled: false, variant: nil, payload: nil, failed: true, unreadable?: false
      )
    end

    it 'reads a record without a value as config version 1 and ignores its rule context' do
      record = read(older_record('metadata.config_version' => 2, 'metadata.rule_type' => 3,
                                 'metadata.variant_key' => 'compact'))

      expect(record).to have_attributes(value: 'compact', variant: 'compact', payload: '{"columns":2}')
      expect(record.metadata).to have_attributes(id: 202, config_version: 1, rule_type: nil, variant_key: nil)
    end

    it 'takes the flag key from the map and ignores unknown and null fields' do
      record = read(typed_record('compact', 'key' => 'another', 'future' => [1], 'reason.future' => 1,
                                            'metadata.future' => {}, 'metadata.variant_key' => nil,
                                            'conditions' => 'not read'))

      expect(record).to have_attributes(key: 'garden-layout', value: 'compact', unreadable?: false)
    end

    describe 'a known field with the wrong JSON type' do
      shared_fields = {
        'key' => 1, 'failed' => 'true', 'reason' => 'targeting_match', 'reason.code' => 3,
        'reason.condition_index' => 0.5, 'reason.description' => ['Matched'], 'metadata' => [],
        'metadata.id' => '201', 'metadata.version' => true, 'metadata.description' => 1,
        'metadata.has_experiment' => 'false'
      }
      typed_fields = shared_fields.merge(
        'value' => [], 'metadata.config_version' => '2', 'metadata.rule_type' => 2, 'metadata.rule_id' => 3,
        'metadata.experiment_id' => '301', 'metadata.variant_key' => true, 'metadata.forced_variant' => 'yes'
      )
      older_fields = shared_fields.merge('enabled' => 'true', 'variant' => 7)

      { typed: typed_fields, older: older_fields }.each do |shape, fields|
        fields.each do |path, value|
          it "fails only its own #{shape} record: #{path}" do
            changes = { path => value }
            record = shape == :typed ? typed_record('compact', changes) : older_record(changes)

            expect(read(record)).to have_attributes(
              value: nil, enabled: false, variant: nil, payload: nil, failed: true, unreadable_field: path
            )
            respond_with(response_with('garden-layout' => record, 'sibling' => typed_record))
            snapshot = client.evaluate_flags('user')
            expect(snapshot.get_flag('garden-layout')).to be(false)
            expect(snapshot.enabled?('garden-layout')).to be(false)
            expect(snapshot.enabled?('garden-layout', default_value: true)).to be(true)
            expect(snapshot.get_flag_payload('garden-layout')).to be_nil
            expect(snapshot.get_flag('sibling')).to eq('compact')
            expect(client.get_all_flags('user')).to eq('sibling' => 'compact')
          end
        end
      end

      ['compact', nil, ['compact'], 7].each do |record|
        it "fails a record that is not an object: #{record.inspect}" do
          expect(read(record)).to have_attributes(value: nil, failed: true, unreadable_field: 'record')
        end
      end

      %w[1e400 {"a":1e400}].each do |value|
        it "fails a record whose value holds a number beyond the double range: #{value}" do
          respond_with(%({"flags":{"huge":{"value":#{value}},"sibling":{"value":true}}}))
          snapshot = client.evaluate_flags('user')

          expect(snapshot.get_flag('huge')).to be(false)
          expect(snapshot.get_flag('sibling')).to be(true)
        end
      end
    end

    {
      'single' => ->(reader) { reader.get_feature_flag('garden-layout', 'user') },
      'snapshot' => ->(reader) { reader.evaluate_flags('user').get_flag('garden-layout') }
    }.each do |kind, get|
      it "reports an unknown error without request details for a #{kind} read of an unreadable record" do
        respond_with(response_with('garden-layout' => typed_record('compact', 'reason' => 'oops')))

        expect(get.call(client)).to be(false)
        properties = client.dequeue_last_message[:properties]
        expect(properties).to include('$feature_flag_response' => false, '$feature_flag_error' => 'unknown_error')
        expect(properties.keys).not_to include('$feature_flag_request_id', '$feature_flag_evaluated_at')
      end
    end

    it 'leaves a flag with an unreadable record out of event enrichment' do
      respond_with(response_with('garden-layout' => typed_record('compact', 'reason' => 'oops'),
                                 'sibling' => typed_record))
      client.capture(distinct_id: 'user', event: 'example', flags: client.evaluate_flags('user'))
      client.capture(distinct_id: 'user', event: 'example', send_feature_flags: true)

      2.times do
        properties = client.dequeue_last_message[:properties]
        expect(properties).to include('$feature/sibling' => 'compact')
        expect(properties).not_to have_key('$feature/garden-layout')
      end
    end

    it 'keeps a record the server marks failed as failed when another field is unreadable' do
      respond_with(response_with('garden-layout' => typed_record(nil, 'failed' => true, 'metadata.id' => '201')))
      snapshot = client.evaluate_flags('user')

      expect(snapshot.get_flag('garden-layout')).to be_nil
      expect(client.dequeue_last_message[:properties]['$feature_flag_error']).to eq('evaluation_failed')
    end

    it 'warns once per flag about an unreadable record' do
      allow(Logging).to receive(:logger).and_return(logger)
      respond_with(response_with('garden-layout' => typed_record('compact', 'metadata.id' => '201')))
      2.times { client.evaluate_flags('user') }

      expect(logger).to have_received(:warn).with(/garden-layout.*`metadata.id`/).once
    end

    it 'keeps the local value of a flag whose remote record is unreadable' do
      local = { key: 'local', active: true, filters: { groups: [{ properties: [], rollout_percentage: 100 }] } }
      remote_only = local.merge(key: 'garden-layout', ensure_experience_continuity: true)
      stub_request(:get, definitions_endpoint)
        .to_return(status: 200, body: { flags: [local, remote_only] }.to_json)
      unreadable = typed_record('compact', 'reason' => 'oops')
      respond_with(response_with('local' => unreadable, 'garden-layout' => unreadable))
      local_client = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      expect(local_client.get_all_flags('user')).to eq('local' => true)
    ensure
      local_client&.shutdown
    end

    it 'sends the same $feature_flag_called properties for both response versions' do
      typed = typed_record('compact', 'reason' => older_record['reason'], 'metadata' => {
                             'id' => 202, 'version' => 9, 'payload' => '{"columns":2}', 'config_version' => 1,
                             'description' => nil, 'has_experiment' => false, 'variant_key' => 'compact'
                           })
      older = older_record('metadata.has_experiment' => false)
      snapshot_events, single_events = [typed, older].map do |record|
        respond_with(response_with('garden-layout' => record))
        reader = Client.new(api_key: API_KEY, test_mode: true)
        reader.evaluate_flags('user').get_flag('garden-layout')
        snapshot_event = reader.dequeue_last_message[:properties]
        reader.get_feature_flag('garden-layout', 'other-user')
        [snapshot_event, reader.dequeue_last_message[:properties]]
      end.transpose

      expect(snapshot_events.uniq.length).to eq(1)
      expect(single_events.uniq.length).to eq(1)
      expect(snapshot_events.first).to include(
        '$feature_flag_response' => 'compact', '$feature_flag_payload' => { 'columns' => 2 },
        '$feature_flag_id' => 202, '$feature_flag_version' => 9, '$feature_flag_reason' => 'Matched'
      )
    end

    describe 'the log for a server without typed values' do
      before { allow(Logging).to receive(:logger).and_return(logger) }

      it 'is written once per client' do
        respond_with(response_with('garden-layout' => older_record))
        2.times { client.evaluate_flags('user') }

        expect(logger).to have_received(:debug).with(/no typed flag values/).once
        expect(a_request(:post, flags_endpoint)).to have_been_made.twice
      end

      it 'is written for a response without flag records' do
        respond_with('featureFlags' => { 'garden-layout' => 'compact' })

        expect(client.evaluate_flags('user').get_flag('garden-layout')).to eq('compact')
        expect(logger).to have_received(:debug).with(/no typed flag values/).once
      end

      it 'is not written for typed records or a response without flags' do
        respond_with(response_with('garden-layout' => typed_record(nil)))
        client.evaluate_flags('user')
        respond_with(response_with({}))
        client.evaluate_flags('user')

        expect(logger).not_to have_received(:debug).with(/no typed flag values/)
      end
    end
  end
end
