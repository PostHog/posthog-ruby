# frozen_string_literal: true

require 'spec_helper'

# The flags service doesn't resolve a flag dependency inside a cohort. A flag_evaluates_to leaf never
# matches there, so `negation` turns it into a match. Any other operator compares the leaf's key with
# person properties.
RSpec.describe PostHog::FeatureFlagsPoller, 'flag leaves in cohorts' do
  let(:poller) { described_class.new(60, nil, API_KEY, 'https://us.i.posthog.com', 3) }

  after { poller.shutdown_poller }

  def dependency_leaf(**overrides)
    { key: 'parent', type: 'flag', operator: 'flag_evaluates_to', value: true, dependency_chain: ['parent'] }
      .merge(overrides)
  end

  def evaluate(leaf, person_properties = {})
    poller._apply_flag_definitions(
      flags: [
        { key: 'parent', active: true, filters: { groups: [{ properties: [], rollout_percentage: 100 }] } },
        { key: 'child', active: true,
          filters: { groups: [{ properties: [{ key: 'id', type: 'cohort', value: 1 }], rollout_percentage: 100 }] } }
      ],
      cohorts: { '1' => { type: 'OR', values: [{ type: 'AND', values: [leaf] }] } }
    )
    poller.get_feature_flag('child', 'user-1', {}, person_properties, {}, true)[0]
  end

  it 'never matches a flag_evaluates_to leaf, whatever the referenced flag returns' do
    expect(evaluate(dependency_leaf)).to be(false)
    expect(evaluate(dependency_leaf(value: false))).to be(false)
    expect(evaluate(dependency_leaf, { 'parent' => true })).to be(false)
  end

  it 'applies negation to the non-match' do
    expect(evaluate(dependency_leaf(negation: true))).to be(true)
  end

  it 'decides a flag_evaluates_to leaf without a value or chain' do
    leaf = dependency_leaf
    leaf.delete(:value)
    leaf.delete(:dependency_chain)
    expect(evaluate(leaf)).to be(false)
  end

  it 'matches a leaf with another operator against person properties' do
    leaf = { key: 'parent', type: 'flag', operator: 'exact', value: true }
    expect(evaluate(leaf, { 'parent' => true })).to be(true)
    expect(evaluate(leaf, { 'parent' => false })).to be(false)
    expect(evaluate(leaf)).to be_nil
  end

  # The flags service can't parse a flag leaf whose key isn't a string or number, and fails the whole
  # cohort even when another filter already decides it.
  [nil, :absent, ['parent'], { 'a' => 1 }].each do |key|
    it "falls back to the server for a leaf with key #{key.inspect}" do
      leaf = dependency_leaf(negation: true)
      key == :absent ? leaf.delete(:key) : leaf[:key] = key
      cohorts = { '1' => { type: 'AND', values: [{ type: 'AND', values: [leaf, { key: 'plan', value: 'pro' }] }] } }
      expect do
        described_class.match_property({ key: 'id', type: 'cohort', value: 1 }, { 'plan' => 'free' }, cohorts)
      end.to raise_error(PostHog::RequiresServerEvaluation)
      expect(evaluate(leaf)).to be_nil
      expect(described_class.send(:unsupported_property?, { key: 'id', type: 'cohort', value: 1 }, {}, cohorts,
                                  Set.new)).to be(true)
    end
  end

  [
    ['AND', { key: 'plan', value: 'pro' }],
    ['OR', { key: 'plan', value: 'free' }]
  ].each do |group_type, deciding_leaf|
    [
      { key: nil, type: 'flag', operator: 'flag_evaluates_to', value: true, negation: true },
      { type: 'flag', operator: 'exact', value: true },
      { key: ['parent'], type: 'flag', operator: 'exact', value: true }
    ].each do |bad_leaf|
      it "falls back when #{bad_leaf.inspect} follows a leaf that decides the #{group_type} group" do
        cohorts = { '1' => { type: group_type, values: [deciding_leaf, bad_leaf] } }
        expect do
          described_class.match_property({ key: 'id', type: 'cohort', value: 1 }, { 'plan' => 'free' }, cohorts)
        end.to raise_error(PostHog::RequiresServerEvaluation)
        expect(described_class.send(:unsupported_property?, { key: 'id', type: 'cohort', value: 1 }, {}, cohorts,
                                    Set.new)).to be(true)
      end
    end
  end

  it 'falls back when a referenced cohort has a flag leaf without a usable key' do
    cohorts = {
      '1' => { type: 'OR', values: [{ key: 'plan', value: 'free' }, { key: 'id', type: 'cohort', value: 2 }] },
      '2' => { type: 'AND', values: [{ type: 'flag', operator: 'exact', value: true }] }
    }
    expect do
      described_class.match_property({ key: 'id', type: 'cohort', value: 1 }, { 'plan' => 'free' }, cohorts)
    end.to raise_error(PostHog::RequiresServerEvaluation)
  end

  it 'accepts a numeric key, as the flags service does' do
    expect(evaluate(dependency_leaf(key: 7, negation: true))).to be(true)
    expect(evaluate({ key: 7, type: 'flag', operator: 'exact', value: 'x' }, { '7' => 'x' })).to be(true)
  end

  it 'does not report a flag_evaluates_to leaf as an unsupported definition' do
    cohorts = { '1' => { 'type' => 'OR', 'values' => [{ 'type' => 'AND', 'values' => [dependency_leaf] }] } }
    unsupported = described_class.send(:unsupported_property?, { key: 'id', type: 'cohort', value: 1 }, {}, cohorts,
                                       Set.new)
    expect(unsupported).to be(false)
  end
end
