# frozen_string_literal: true

require 'spec_helper'

module PostHog
  # Each property filter reads the properties of its own type, whatever the condition aggregates on, as the
  # flags service does: a person filter reads the person, and a group filter reads the group type it names.
  describe 'property filter routing' do
    let(:definitions_endpoint) { 'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true' }
    let(:flags_endpoint) { 'https://us.i.posthog.com/flags/?v=2' }
    let(:group_type_mapping) { { '0' => 'organization', '1' => 'project' } }

    def local_client(*flags)
      stub_request(:get, definitions_endpoint).to_return(
        status: 200, body: { flags: flags, cohorts: {}, group_type_mapping: group_type_mapping }.to_json
      )
      stub_request(:post, flags_endpoint).to_return(status: 200, body: { flags: {} }.to_json)
      Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)
    end

    def flag(property, aggregation: nil, **condition)
      filters = { groups: [{ properties: [property], rollout_percentage: 100 }.merge(condition)] }
      filters[:aggregation_group_type_index] = aggregation unless aggregation.nil?
      { id: 1, key: 'flag', active: true, filters: filters }
    end

    def tier(operator, value = nil, **extra)
      filter = { key: 'tier', operator: operator, type: 'group' }.merge(extra)
      filter[:value] = value unless value.nil?
      filter
    end

    def evaluate(definition, **options)
      snapshot = local_client(definition).evaluate_flags('user-1', only_evaluate_locally: true, **options)
      expect(WebMock).not_to have_requested(:post, flags_endpoint)
      [snapshot.get_flag('flag'), snapshot.unresolved_flags['flag']]
    end

    describe 'a person filter in a group condition' do
      let(:organization) { { groups: { organization: 'acme' }, group_properties: { organization: { plan: 'free' } } } }

      it 'reads person properties' do
        definition = flag({ key: 'plan', operator: 'exact', value: 'pro', type: 'person' }, aggregation: 0)

        expect(evaluate(definition, person_properties: { plan: 'pro' }, **organization)).to eq([true, nil])
        expect(evaluate(definition, person_properties: { plan: 'free' }, **organization)).to eq([false, nil])
      end

      # Older definitions omit the type of a filter on the flag's own aggregation, so it keeps reading the group.
      [nil, ''].each do |type|
        it "keeps reading the group properties with type #{type.inspect}" do
          definition = flag({ key: 'plan', operator: 'exact', value: 'free', type: type }, aggregation: 0)

          expect(evaluate(definition, person_properties: { plan: 'pro' }, **organization)).to eq([true, nil])
        end
      end

      it 'reads the person listing, not the group properties' do
        definition = flag({ key: 'plan', operator: 'is_not_set', type: 'person' }, aggregation: 0)

        result = evaluate(definition, groups: { organization: 'acme' },
                                      group_properties: { organization: { plan: 'pro' } },
                                      person_property_keys_known_absent: ['plan'])

        expect(result).to eq([true, nil])
      end
    end

    describe "a condition that overrides the flag's aggregation" do
      let(:conflicting) do
        { groups: { organization: 'acme' }, person_properties: { tier: 'free' },
          group_properties: { organization: { tier: 'enterprise' } } }
      end

      it 'routes an index-less group filter in a group condition of a person flag to that group' do
        definition = flag(tier('exact', 'enterprise'), aggregation_group_type_index: 0)

        expect(evaluate(definition, **conflicting)).to eq([true, nil])
        expect(FeatureFlagsPoller.definition_unresolved_reason(Utils.deep_symbolize_keys(definition), {}, {},
                                                               group_type_mapping)).to be_nil
      end

      it 'reads person properties for a person filter in a group condition of a person flag' do
        definition = flag({ key: 'tier', operator: 'exact', value: 'free', type: 'person' },
                          aggregation_group_type_index: 0)

        expect(evaluate(definition, **conflicting)).to eq([true, nil])
      end

      it 'is unsupported_definition for an index-less group filter in a person condition of a group flag' do
        definition = flag(tier('exact', 'enterprise'), aggregation: 0, aggregation_group_type_index: nil)

        expect(evaluate(definition, **conflicting)).to eq([nil, UnresolvedFlagReason::UNSUPPORTED_DEFINITION])
        expect(FeatureFlagsPoller.definition_unresolved_reason(Utils.deep_symbolize_keys(definition), {}, {},
                                                               group_type_mapping))
          .to eq(UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
      end
    end

    describe 'an index-less group filter in a person condition' do
      it 'is unsupported_definition whatever the person and group properties hold' do
        result = evaluate(flag(tier('exact', 'enterprise')),
                          groups: { organization: 'acme' }, person_properties: { tier: 'enterprise' },
                          group_properties: { organization: { tier: 'enterprise' } })

        expect(result).to eq([nil, UnresolvedFlagReason::UNSUPPORTED_DEFINITION])
      end

      it 'is unsupported_definition when the key is listed known absent' do
        result = evaluate(flag(tier('is_not_set')),
                          groups: { organization: 'acme' }, person_property_keys_known_absent: ['tier'],
                          group_property_keys_known_absent: { organization: ['tier'] })

        expect(result).to eq([nil, UnresolvedFlagReason::UNSUPPORTED_DEFINITION])
      end

      it 'is an unsupported definition when definitions load' do
        definition = Utils.deep_symbolize_keys(flag(tier('exact', 'enterprise')))

        expect(FeatureFlagsPoller.definition_unresolved_reason(definition, {}, {}, group_type_mapping))
          .to eq(UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
      end
    end

    describe 'a group filter of another group type' do
      let(:organization) do
        { groups: { organization: 'acme' }, group_properties: { organization: { tier: 'enterprise' } } }
      end

      def with_project(groups: {}, group_properties: {}, **options)
        organization.merge(groups: organization[:groups].merge(groups),
                           group_properties: organization[:group_properties].merge(group_properties), **options)
      end

      [
        ['is_not_set', nil, { groups: { project: 'web' }, group_property_keys_known_absent: { project: ['tier'] } },
         true],
        ['exact', 'pro', { groups: { project: 'web' }, group_properties: { project: { tier: 'pro' } } }, true],
        ['is_not_set', nil, {}, true],
        ['exact', 'enterprise', {}, false],
        ['exact', 'pro', { group_properties: { project: { tier: 'pro' } } }, true]
      ].each do |operator, value, project, expected|
        it "reads the project with #{operator} #{value.inspect} and #{project.inspect}" do
          definition = flag(tier(operator, value, group_type_index: 1), aggregation: 0)

          expect(evaluate(definition, **with_project(**project))).to eq([expected, nil])
        end
      end

      it 'is missing_context with a project key and no project properties or listing' do
        definition = flag(tier('is_not_set', group_type_index: 1), aggregation: 0)

        expect(evaluate(definition, **with_project(groups: { project: 'web' })))
          .to eq([nil, UnresolvedFlagReason::MISSING_CONTEXT])
      end

      it 'reads the group type it names in a person condition' do
        definition = flag(tier('exact', 'pro', group_type_index: 1))

        result = evaluate(definition, groups: { project: 'web' }, person_properties: { tier: 'enterprise' },
                                      group_properties: { project: { tier: 'pro' } })

        expect(result).to eq([true, nil])
      end
    end

    describe 'a group filter with an unmapped group type index' do
      [
        ['is_not_set', nil, { groups: { organization: 'acme' } }, false],
        ['is_not_set', nil, {}, true],
        ['exact', 'enterprise', {}, false],
        ['is_not_set', nil, { group_properties: { organization: { tier: 'enterprise' } } }, false],
        ['is_not_set', nil, { groups: { organization: '' } }, true]
      ].each do |operator, value, context, expected|
        it "resolves #{operator} #{value.inspect} with #{context.inspect} to #{expected}" do
          definition = flag(tier(operator, value, group_type_index: 7))

          expect(evaluate(definition, **context)).to eq([expected, nil])
        end
      end
    end

    it 'sends group properties without a group key to /flags' do
      local_client.evaluate_flags(
        'user-1', groups: { organization: 'acme' }, group_properties: { project: { tier: 'pro' } }
      )

      expect(WebMock).to(have_requested(:post, flags_endpoint).with do |request|
        JSON.parse(request.body)['group_properties'] ==
          { 'organization' => { '$group_key' => 'acme' }, 'project' => { 'tier' => 'pro' } }
      end)
    end
  end
end
