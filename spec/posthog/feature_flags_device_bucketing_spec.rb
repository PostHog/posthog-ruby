# frozen_string_literal: true

require 'spec_helper'

# Hash values below are computed with the flag hash `sha1("<key>.<id><salt>")`:
#   device-flag    rollout: user-1 0.2536, user-2 0.8285, device-2 0.1331, device-3 0.7171
#   device-variant variant: user-1 0.5174, device-2 0.3276
#   mixed-flag     rollout: user-4 0.9975, device-3 0.0223, device-4 0.5857, company-1 0.8143, company-2 0.0572
#   parent-flag    rollout: user-3 1.0000, device-6 0.0334
RSpec.describe PostHog::FeatureFlagsPoller, 'device id bucketing' do
  let(:poller) { described_class.new(60, nil, API_KEY, 'https://us.i.posthog.com', 3) }
  let(:group_type_mapping) { { '0' => 'company' } }

  after { poller.shutdown_poller }

  def person_condition(rollout_percentage, **extra)
    { properties: [], rollout_percentage: rollout_percentage }.merge(extra)
  end

  def company_condition(rollout_percentage)
    { properties: [], rollout_percentage: rollout_percentage, aggregation_group_type_index: 0 }
  end

  def device_flag(key, conditions, bucketing_identifier: 'device_id', variants: nil, **filters)
    definition_filters = { groups: conditions }.merge(filters)
    definition_filters[:multivariate] = { variants: variants } if variants
    { key: key, active: true, bucketing_identifier: bucketing_identifier, filters: definition_filters }
  end

  def load(*flags)
    poller._apply_flag_definitions({ flags: flags, group_type_mapping: group_type_mapping, cohorts: {} })
  end

  def compute(flag, distinct_id, device_id: nil, groups: {}, person_properties: {}, group_properties: {})
    load(flag) unless poller.feature_flags_by_key&.key?(flag[:key])
    poller.send(:_compute_flag_locally, flag, distinct_id, groups, person_properties, group_properties,
                device_id: device_id)
  end

  def expect_missing_context(&block)
    expect(&block).to raise_error(PostHog::InconclusiveMatchError) do |error|
      expect(error.reason).to eq(PostHog::UnresolvedFlagReason::MISSING_CONTEXT)
    end
  end

  let(:rollout_flag) { device_flag('device-flag', [person_condition(50)]) }

  describe 'bucketing identifier' do
    it 'hashes the device id for a person condition rollout' do
      expect(compute(rollout_flag, 'user-2', device_id: 'device-2')).to be(true)
      expect(compute(rollout_flag, 'user-1', device_id: 'device-3')).to be(false)
    end

    it 'hashes the device id for variant selection' do
      flag = device_flag('device-variant', [person_condition(100)],
                         variants: [{ key: 'control', rollout_percentage: 50 },
                                    { key: 'test', rollout_percentage: 50 }])

      expect(compute(flag, 'user-1', device_id: 'device-2')).to eq('control')
    end

    it 'reads filters.bucketing_identifier when the top-level field is absent' do
      flag = device_flag('device-flag', [person_condition(50)], bucketing_identifier: nil)
      flag.delete(:bucketing_identifier)
      flag[:filters][:bucketing_identifier] = 'device_id'

      expect(compute(flag, 'user-2', device_id: 'device-2')).to be(true)
    end

    [nil, 'distinct_id', 'unknown'].each do |identifier|
      it "keeps distinct id bucketing for bucketing_identifier #{identifier.inspect}" do
        flag = device_flag('device-flag', [person_condition(50)], bucketing_identifier: identifier)

        expect(compute(flag, 'user-2', device_id: 'device-2')).to be(false)
        expect(compute(flag, 'user-1')).to be(true)
      end
    end
  end

  describe 'device id input' do
    it 'falls back to the $device_id person property' do
      expect(compute(rollout_flag, 'user-2', person_properties: { '$device_id': 'device-2' })).to be(true)
    end

    it 'prefers the explicit device id over the $device_id person property' do
      expect(compute(rollout_flag, 'user-1', device_id: 'device-3',
                                             person_properties: { '$device_id': 'device-2' })).to be(false)
    end

    it 'falls back to the $device_id person property when the explicit device id is empty' do
      expect(compute(rollout_flag, 'user-2', device_id: '', person_properties: { '$device_id': 'device-2' }))
        .to be(true)
    end

    [
      ['no device id', {}, nil],
      ['an empty explicit device id', {}, ''],
      ['an empty $device_id property', { '$device_id': '' }, nil],
      ['a non-string $device_id property', { '$device_id': 123 }, nil]
    ].each do |description, person_properties, device_id|
      it "treats #{description} as missing context" do
        expect_missing_context do
          compute(rollout_flag, 'user-1', device_id: device_id, person_properties: person_properties)
        end
      end
    end
  end

  describe 'missing device id' do
    # Every person condition of a device-bucketed flag needs the device id once its filters match,
    # whatever its rollout or variants: it is never bucketed on the distinct id.
    {
      'a 100% rollout condition without variants' => [{ properties: [], rollout_percentage: 100 }, nil],
      'a condition without a rollout percentage' => [{ properties: [] }, nil],
      'a 100% rollout condition with hash-dependent variants' =>
        [{ properties: [], rollout_percentage: 100 },
         [{ key: 'control', rollout_percentage: 50 }, { key: 'test', rollout_percentage: 50 }]],
      'a 100% rollout condition that pins a valid variant' =>
        [{ properties: [], rollout_percentage: 100, variant: 'test' },
         [{ key: 'control', rollout_percentage: 50 }, { key: 'test', rollout_percentage: 50 }]],
      'a condition that pins a variant the flag does not define' =>
        [{ properties: [], rollout_percentage: 100, variant: 'unknown' },
         [{ key: 'control', rollout_percentage: 50 }, { key: 'test', rollout_percentage: 50 }]],
      'a 100% rollout condition whose first live variant takes everyone' =>
        [{ properties: [], rollout_percentage: 100 },
         [{ key: 'control', rollout_percentage: 0 }, { key: 'test', rollout_percentage: 100 }]]
    }.each do |description, (condition, variants)|
      it "is inconclusive for #{description}" do
        flag = device_flag('device-variant', [condition], variants: variants)

        expect_missing_context { compute(flag, 'user-1') }
      end
    end

    it 'is inconclusive for an explicit person condition inside a group flag' do
      flag = device_flag('mixed-flag', [person_condition(100).merge(aggregation_group_type_index: nil)],
                         aggregation_group_type_index: 0)

      expect_missing_context do
        compute(flag, 'user-4', groups: { company: 'company-1' }, group_properties: { company: {} })
      end
    end

    it 'returns false locally when a property filter fails to match even without a device id' do
      flag = device_flag(
        'device-flag',
        [{ properties: [{ key: 'plan', value: 'pro', operator: 'exact', type: 'person' }], rollout_percentage: 100 }]
      )

      expect(compute(flag, 'user-1', person_properties: { plan: 'free' })).to be(false)
    end

    it 'is inconclusive when properties match, rollout_percentage is omitted, and variants are hash-dependent' do
      flag = device_flag(
        'device-variant',
        [{ properties: [{ key: 'plan', value: 'pro', operator: 'exact', type: 'person' }] }],
        variants: [{ key: 'control', rollout_percentage: 50 }, { key: 'test', rollout_percentage: 50 }]
      )

      expect_missing_context { compute(flag, 'user-1', person_properties: { plan: 'pro' }) }
    end

    it 'reports unsupported_definition over missing_context for an unsupported filter' do
      flag = device_flag(
        'device-flag',
        [{ properties: [{ key: 'plan', value: 'pro', operator: 'unknown_op', type: 'person' }],
           rollout_percentage: 100 }]
      )

      expect { compute(flag, 'user-1', person_properties: { plan: 'pro' }) }
        .to raise_error(PostHog::InconclusiveMatchError) do |error|
          expect(error.reason).to eq(PostHog::UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
        end
    end

    it 'lets a later group condition decide the flag' do
      flag = device_flag('mixed-flag', [person_condition(50), company_condition(50)])

      expect(compute(flag, 'user-4', groups: { company: 'company-2' }, group_properties: { company: {} })).to be(true)
    end

    it 'stays inconclusive when a later group condition does not match' do
      flag = device_flag('mixed-flag', [person_condition(50), company_condition(50)])

      expect_missing_context do
        compute(flag, 'user-4', groups: { company: 'company-1' }, group_properties: { company: {} })
      end
    end
  end

  describe 'group aggregation' do
    it 'buckets a group condition on the group key rather than the device id' do
      flag = device_flag('mixed-flag', [company_condition(50)])

      expect(compute(flag, 'user-4', device_id: 'device-4', groups: { company: 'company-2' },
                                     group_properties: { company: {} })).to be(true)
      expect(compute(flag, 'user-4', device_id: 'device-3', groups: { company: 'company-1' },
                                     group_properties: { company: {} })).to be(false)
    end

    it 'buckets a flag-level group flag on the group key without a device id' do
      flag = device_flag('mixed-flag', [person_condition(50)], aggregation_group_type_index: 0)

      expect(compute(flag, 'user-4', groups: { company: 'company-2' }, group_properties: { company: {} })).to be(true)
      expect(compute(flag, 'user-4', groups: { company: 'company-1' }, group_properties: { company: {} })).to be(false)
    end
  end

  describe 'flag dependencies' do
    let(:parent) { device_flag('parent-flag', [person_condition(50)]) }
    let(:child) do
      device_flag('child-flag', [{
                    properties: [{ key: 'parent-flag', type: 'flag', value: true, operator: 'flag_evaluates_to',
                                   dependency_chain: ['parent-flag'] }],
                    rollout_percentage: 100
                  }], bucketing_identifier: nil)
    end

    before { load(parent, child) }

    it 'evaluates the dependency with the same device id' do
      expect(compute(child, 'user-3', device_id: 'device-6')).to be(true)
    end

    it 'preserves distinct_id for a distinct-id-bucketed dependency of a device-bucketed flag' do
      distinct_parent = device_flag('parent-flag', [person_condition(50)], bucketing_identifier: nil)
      device_child = device_flag('child-flag', [{
                                   properties: [{ key: 'parent-flag', type: 'flag', value: true,
                                                  operator: 'flag_evaluates_to', dependency_chain: ['parent-flag'] }],
                                   rollout_percentage: 100
                                 }], bucketing_identifier: 'device_id')
      load(distinct_parent, device_child)

      expect(compute(device_child, 'user-3', device_id: 'device-6')).to be(false)
    end

    it 'evaluates the dependency with the $device_id person property' do
      expect(compute(child, 'user-3', person_properties: { '$device_id': 'device-6' })).to be(true)
    end

    it 'is inconclusive when the dependency needs a missing device id' do
      expect { compute(child, 'user-3') }.to raise_error(PostHog::InconclusiveMatchError) do |error|
        expect(error.reason).to eq(PostHog::UnresolvedFlagReason::UNRESOLVED_DEPENDENCY)
      end
    end
  end

  describe 'holdouts' do
    def holdout_flag(exclusion_percentage, **filters)
      device_flag('checkout', [person_condition(100, variant: 'control')],
                  variants: [{ key: 'control', rollout_percentage: 50 }, { key: 'test', rollout_percentage: 50 }],
                  holdout: { id: 727, exclusion_percentage: exclusion_percentage }, **filters)
    end

    it 'uses the device id for holdout membership' do
      expect(compute(holdout_flag(20), 'user-5', device_id: 'user-1')).to eq('holdout-727')
      expect(compute(holdout_flag(20), 'user-1', device_id: 'user-5')).to eq('control')
    end

    it 'is inconclusive for a partial holdout without a device id' do
      expect_missing_context { compute(holdout_flag(20), 'user-1') }
    end

    [20, 100].each do |exclusion_percentage|
      it "reports unsupported_definition over missing_context for a #{exclusion_percentage}% holdout flag " \
         'with an unsupported filter' do
        flag = device_flag(
          'checkout',
          [{ properties: [{ key: 'plan', value: 'pro', operator: 'unknown_op', type: 'person' }],
             rollout_percentage: 100 }],
          holdout: { id: 727, exclusion_percentage: exclusion_percentage }
        )

        expect { compute(flag, 'user-1') }.to raise_error(PostHog::InconclusiveMatchError) do |error|
          expect(error.reason).to eq(PostHog::UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
        end
      end
    end

    it 'needs no device id for a 0% holdout' do
      flag = device_flag('mixed-flag', [company_condition(100)], holdout: { id: 727, exclusion_percentage: 0 })

      expect(compute(flag, 'user-1', groups: { company: 'company-1' }, group_properties: { company: {} })).to be(true)
    end

    it 'is inconclusive for a 100% holdout without a device id' do
      expect_missing_context { compute(holdout_flag(100), 'user-5') }
    end

    it 'holds everyone out at 100% with a device id' do
      expect(compute(holdout_flag(100), 'user-5', device_id: 'device-2')).to eq('holdout-727')
    end

    it 'uses the group key for a flag-level group holdout' do
      flag = holdout_flag(20, aggregation_group_type_index: 0)

      expect(compute(flag, 'user-5', groups: { company: 'user-1' }, group_properties: { company: {} }))
        .to eq('holdout-727')
    end
  end
end

RSpec.describe PostHog::Client, 'device id bucketing' do
  let(:definitions_endpoint) { 'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true' }
  let(:flags_endpoint) { 'https://us.i.posthog.com/flags/?v=2' }
  let(:device_flag) do
    { key: 'device-flag', active: true, bucketing_identifier: 'device_id',
      filters: { groups: [{ properties: [], rollout_percentage: 50 }] } }
  end
  let(:client) { described_class.new(api_key: API_KEY, secret_key: API_KEY, test_mode: true) }

  before do
    stub_request(:get, definitions_endpoint).to_return(status: 200, body: { flags: [device_flag] }.to_json)
    stub_request(:post, flags_endpoint)
      .to_return(status: 200, body: { featureFlags: { 'device-flag' => 'remote' } }.to_json)
  end

  after { client.shutdown }

  def flags_request_body
    body = nil
    expect(WebMock).to(have_requested(:post, flags_endpoint).with { |request| body = JSON.parse(request.body) })
    body
  end

  it 'evaluates locally with an explicit device id across the flag APIs' do
    expect(client.evaluate_flags('user-2', device_id: 'device-2', only_evaluate_locally: true).get_flag('device-flag'))
      .to be(true)
    expect(client.get_feature_flag('device-flag', 'user-2', device_id: 'device-2')).to be(true)
    expect(client.get_feature_flag_result('device-flag', 'user-2', device_id: 'device-2').value).to be(true)
    expect(client.is_feature_enabled('device-flag', 'user-1', device_id: 'device-3')).to be(false)
    expect(client.get_all_flags('user-2', device_id: 'device-2')).to eq('device-flag' => true)
    expect(client.get_all_flags_and_payloads('user-2', device_id: 'device-2')[:featureFlags])
      .to eq('device-flag' => true)
    expect(client.get_feature_flag_payload('device-flag', 'user-2', device_id: 'device-2')).to be_nil
    expect(WebMock).not_to have_requested(:post, flags_endpoint)
  end

  context 'with a 100% rollout' do
    let(:device_flag) do
      { key: 'device-flag', active: true, bucketing_identifier: 'device_id',
        filters: { groups: [{ properties: [], rollout_percentage: 100 }] } }
    end

    it 'leaves the flag unresolved with missing_context in local-only evaluation without a device id' do
      snapshot = client.evaluate_flags('user-2', only_evaluate_locally: true)

      expect(snapshot.keys).not_to include('device-flag')
      expect(snapshot.unresolved_flags).to eq('device-flag' => PostHog::UnresolvedFlagReason::MISSING_CONTEXT)
      expect(WebMock).not_to have_requested(:post, flags_endpoint)
    end

    it 'falls back to /flags without a device id' do
      expect(client.get_feature_flag('device-flag', 'user-2')).to eq('remote')
    end
  end

  it 'falls back to /flags without a device id and does not send one' do
    expect(client.get_feature_flag('device-flag', 'user-2')).to eq('remote')
    expect(flags_request_body).not_to have_key('device_id')
  end

  context 'when local evaluation is inconclusive for another reason' do
    let(:device_flag) do
      { key: 'device-flag', active: true, bucketing_identifier: 'device_id',
        filters: { groups: [{ properties: [{ key: 'plan', value: 'pro', operator: 'exact', type: 'person' }],
                              rollout_percentage: 50 }] } }
    end

    it 'sends the explicit device id to /flags from evaluate_flags' do
      client.evaluate_flags('user-2', device_id: 'device-2')
      expect(flags_request_body['device_id']).to eq('device-2')
    end

    it 'sends the explicit device id to /flags from get_feature_flag' do
      expect(client.get_feature_flag('device-flag', 'user-2', device_id: 'device-2')).to eq('remote')
      expect(flags_request_body['device_id']).to eq('device-2')
    end

    it 'sends the explicit device id to /flags from get_all_flags' do
      client.get_all_flags('user-2', device_id: 'device-2')
      expect(flags_request_body['device_id']).to eq('device-2')
    end

    it 'sends the explicit device id to /flags from get_feature_flag_payload' do
      client.get_feature_flag_payload('device-flag', 'user-2', device_id: 'device-2')
      expect(flags_request_body['device_id']).to eq('device-2')
    end

    ['', 123].each do |invalid_device_id|
      it "omits #{invalid_device_id.inspect} explicit device_id from /flags requests" do
        client.evaluate_flags('user-2', device_id: invalid_device_id)
        expect(flags_request_body).not_to have_key('device_id')
      end
    end

    it 'does not send a device id taken from the $device_id person property' do
      client.evaluate_flags('user-2', person_properties: { '$device_id' => 'device-2' })
      body = flags_request_body
      expect(body).not_to have_key('device_id')
      expect(body['person_properties']['$device_id']).to eq('device-2')
    end
  end
end
