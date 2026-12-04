# frozen_string_literal: true

require 'spec_helper'

RSpec.describe PostHog::FeatureFlagsPoller, 'malformed filters at definitions load' do
  let(:poller) { described_class.new(60, nil, API_KEY, 'https://us.i.posthog.com', 3) }

  after { poller.shutdown_poller }

  let(:good_flag) do
    { key: 'good-flag', active: true, filters: { groups: [{ properties: [], rollout_percentage: 100 }] } }
  end
  let(:bad_flag) { { key: 'bad-flag', active: true, filters: ['not-a-hash'] } }

  it 'still applies the other definitions when one flag has non-hash filters' do
    expect do
      poller._apply_flag_definitions({ flags: [bad_flag, good_flag], group_type_mapping: {}, cohorts: {} })
    end.not_to raise_error

    expect(poller.send(:_compute_flag_locally, poller.feature_flags_by_key['good-flag'], 'user-1')).to be(true)
  end
end

RSpec.describe PostHog::Client, 'malformed filters at definitions load' do
  let(:definitions_endpoint) { 'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true' }
  let(:good_flag) do
    { key: 'good-flag', active: true, filters: { groups: [{ properties: [], rollout_percentage: 100 }] } }
  end
  let(:bad_flag) { { key: 'bad-flag', active: true, filters: ['not-a-hash'] } }

  before do
    stub_request(:get, definitions_endpoint).to_return(status: 200, body: { flags: [bad_flag, good_flag] }.to_json)
  end

  it 'constructs and evaluates the well-formed flag locally' do
    client = nil
    expect { client = described_class.new(api_key: API_KEY, secret_key: API_KEY, test_mode: true) }
      .not_to raise_error
    expect(client.get_feature_flag('good-flag', 'user-1', only_evaluate_locally: true)).to be(true)
  ensure
    client&.shutdown
  end
end
