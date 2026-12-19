# frozen_string_literal: true

require 'spec_helper'

module PostHog
  describe 'known-absent property keys' do
    let(:definitions_endpoint) { 'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true' }
    let(:flags_endpoint) { 'https://us.i.posthog.com/flags/?v=2' }
    let(:remote_response) do
      { flags: { 'remote-flag' => { key: 'remote-flag', enabled: true, variant: nil, metadata: { id: 9 } } } }
    end

    def flag(key, *properties, **extra)
      { id: 1, key: key, active: true, filters: { groups: [{ properties: properties, rollout_percentage: 100 }] } }
        .merge(extra)
    end

    def person(key, operator, value = nil)
      filter = { key: key, operator: operator, type: 'person' }
      filter[:value] = value unless value.nil?
      filter
    end

    def local_client(*flags, cohorts: {}, group_type_mapping: {})
      stub_request(:get, definitions_endpoint).to_return(
        status: 200, body: { flags: flags, cohorts: cohorts, group_type_mapping: group_type_mapping }.to_json
      )
      stub_request(:post, flags_endpoint).to_return(status: 200, body: remote_response.to_json)
      Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)
    end

    def plan_scope
      KnownAbsentPropertyKeys.build(['plan'], nil).person_scope
    end

    def flags_request_body
      body = nil
      expect(WebMock).to(have_requested(:post, flags_endpoint).with { |request| body = JSON.parse(request.body) })
      body
    end

    describe 'operator results for a listed key' do
      {
        ['is_not_set', nil] => true,
        ['is_set', nil] => false,
        %w[exact pro] => false,
        %w[is_not pro] => true,
        %w[icontains pro] => false,
        %w[not_icontains pro] => true,
        %w[starts_with pro] => false,
        %w[not_starts_with pro] => true,
        %w[ends_with pro] => false,
        %w[not_ends_with pro] => true,
        ['regex', '^pro'] => false,
        ['not_regex', '^pro'] => true,
        %w[gt 10] => false,
        %w[gte 10] => false,
        %w[lt 10] => false,
        %w[lte 10] => false,
        ['is_date_before', '2025-01-01T10:00:00Z'] => false,
        ['is_date_after', '2025-01-01T10:00:00Z'] => false,
        ['semver_eq', '1.2.3'] => false,
        ['semver_neq', '1.2.3'] => false,
        ['semver_gt', '1.2.3'] => false,
        ['semver_gte', '1.2.3'] => false,
        ['semver_lt', '1.2.3'] => false,
        ['semver_lte', '1.2.3'] => false,
        ['semver_tilde', '1.2.3'] => false,
        ['semver_caret', '1.2.3'] => false,
        ['semver_wildcard', '1.2.*'] => false
      }.each do |(operator, value), expected|
        it "#{expected ? 'matches' : 'does not match'} #{operator}" do
          property = { key: 'plan', operator: operator, value: value, type: 'person' }
          expect(FeatureFlagsPoller.match_property(property, {}, known_absent_scope: plan_scope)).to be(expected)
        end
      end

      it 'resolves the flag locally without a remote request' do
        c = local_client(flag('incomplete', person('plan', 'is_not_set')), flag('complete', person('plan', 'is_set')))

        snapshot = c.evaluate_flags('user-1', flag_keys: %w[incomplete complete],
                                              person_property_keys_known_absent: ['plan'])

        expect(snapshot.get_flag('incomplete')).to be(true)
        expect(snapshot.get_flag('complete')).to be(false)
        expect(WebMock).not_to have_requested(:post, flags_endpoint)
      end
    end

    it 'overrides a supplied value for a listed key' do
      c = local_client(flag('incomplete', person('plan', 'is_not_set')))

      snapshot = c.evaluate_flags('user-1', flag_keys: ['incomplete'], person_properties: { plan: 'pro' },
                                            person_property_keys_known_absent: [:plan])

      expect(snapshot.get_flag('incomplete')).to be(true)
      expect(WebMock).not_to have_requested(:post, flags_endpoint)
    end

    it 'overrides the distinct_id the SDK adds to person properties' do
      c = local_client(flag('no-distinct-id', person('distinct_id', 'is_not_set')))

      snapshot = c.evaluate_flags('user-1', flag_keys: ['no-distinct-id'], only_evaluate_locally: true,
                                            person_property_keys_known_absent: ['distinct_id'])

      expect(snapshot.get_flag('no-distinct-id')).to be(true)
    end

    it 'keeps an omitted key that is not listed inconclusive' do
      c = local_client(flag('incomplete', person('plan', 'is_not_set')))

      snapshot = c.evaluate_flags('user-1', flag_keys: ['incomplete'], only_evaluate_locally: true,
                                            person_property_keys_known_absent: ['region'])

      expect(snapshot.unresolved_flags).to eq('incomplete' => UnresolvedFlagReason::MISSING_CONTEXT)
    end

    { 'an omitted' => :omitted, 'a nil' => nil, 'an empty' => '' }.each do |description, type|
      it "applies the person listing to a filter with #{description} type" do
        filter = { key: 'plan', operator: 'is_not_set' }
        filter[:type] = type unless type == :omitted
        c = local_client(flag('incomplete', filter))

        supplied = c.evaluate_flags('user-1', flag_keys: ['incomplete'], only_evaluate_locally: true,
                                              person_properties: { plan: 'pro' },
                                              person_property_keys_known_absent: ['plan'])
        omitted = c.evaluate_flags('user-1', flag_keys: ['incomplete'], only_evaluate_locally: true,
                                             person_property_keys_known_absent: ['plan'])

        expect(supplied.get_flag('incomplete')).to be(true)
        expect(omitted.get_flag('incomplete')).to be(true)
      end
    end

    it 'ignores person keys with the person-metadata prefix' do
      key = '__posthog_person_metadata__created_at'
      c = local_client(flag('old-account', person(key, 'is_date_before', '2025-01-01T00:00:00Z')))

      snapshot = c.evaluate_flags('user-1', flag_keys: ['old-account'], only_evaluate_locally: true,
                                            person_properties: { key => '2024-01-01T00:00:00Z' },
                                            person_property_keys_known_absent: [key])

      expect(snapshot.get_flag('old-account')).to be(true)
    end

    it 'still sends a person-metadata key to /flags as provided' do
      known_absent = KnownAbsentPropertyKeys.build(%w[__posthog_person_metadata__created_at plan], nil)

      expect(known_absent.person_keys).to eq(Set['plan'])
      expect(known_absent.request_fields).to eq(
        person_property_keys_known_absent: %w[__posthog_person_metadata__created_at plan]
      )
    end

    describe 'group keys' do
      let(:org_tier_not_set) do
        flag('org-incomplete', { key: 'tier', operator: 'is_not_set', type: 'group', group_type_index: 0 })
          .tap { |definition| definition[:filters][:aggregation_group_type_index] = 0 }
      end

      def group_client(definition)
        local_client(definition, group_type_mapping: { '0' => 'organization', '1' => 'project' })
      end

      it 'apply to their own group type' do
        c = group_client(org_tier_not_set)

        snapshot = c.evaluate_flags('user-1', flag_keys: ['org-incomplete'], groups: { organization: 'acme' },
                                              group_property_keys_known_absent: { organization: ['tier'] })

        expect(snapshot.get_flag('org-incomplete')).to be(true)
        expect(WebMock).not_to have_requested(:post, flags_endpoint)
      end

      it 'do not apply to another group type' do
        c = group_client(org_tier_not_set)

        snapshot = c.evaluate_flags('user-1', flag_keys: ['org-incomplete'], groups: { organization: 'acme' },
                                              only_evaluate_locally: true,
                                              group_property_keys_known_absent: { 'project' => ['tier'] })

        expect(snapshot.unresolved_flags).to eq('org-incomplete' => UnresolvedFlagReason::MISSING_CONTEXT)
      end

      it 'do not apply to person properties' do
        c = local_client(flag('incomplete', person('tier', 'is_not_set')))

        snapshot = c.evaluate_flags('user-1', flag_keys: ['incomplete'], only_evaluate_locally: true,
                                              group_property_keys_known_absent: { organization: ['tier'] })

        expect(snapshot.unresolved_flags).to eq('incomplete' => UnresolvedFlagReason::MISSING_CONTEXT)
      end

      it 'override the $group_key the SDK adds to group properties' do
        definition = flag('no-group-key', { key: '$group_key', operator: 'is_not_set', type: 'group',
                                            group_type_index: 0 })
        definition[:filters][:aggregation_group_type_index] = 0
        c = group_client(definition)

        snapshot = c.evaluate_flags('user-1', flag_keys: ['no-group-key'], groups: { organization: 'acme' },
                                              only_evaluate_locally: true,
                                              group_property_keys_known_absent: { organization: ['$group_key'] })

        expect(snapshot.get_flag('no-group-key')).to be(true)
      end

      it 'apply to a group condition in a mixed-targeting flag' do
        definition = flag('mixed')
        definition[:filters][:groups] = [{
          properties: [{ key: 'tier', operator: 'is_not_set', type: 'group', group_type_index: 1 }],
          rollout_percentage: 100, aggregation_group_type_index: 1
        }]
        c = group_client(definition)

        snapshot = c.evaluate_flags('user-1', flag_keys: ['mixed'], groups: { project: 'p1' },
                                              only_evaluate_locally: true,
                                              group_property_keys_known_absent: { project: ['tier'] })

        expect(snapshot.get_flag('mixed')).to be(true)
      end
    end

    describe 'filters local evaluation cannot use' do
      [
        ['not_icontains_multi', ['pro']],
        ['not_between', [1, 2]],
        ['icontains_multi', ['pro']],
        ['between', [1, 2]],
        %w[future_operator pro]
      ].each do |operator, value|
        it "stays unsupported for #{operator} #{value.inspect} on a listed key" do
          property = { key: 'plan', operator: operator, value: value, type: 'person' }
          expect do
            FeatureFlagsPoller.match_property(property, {}, known_absent_scope: plan_scope)
          end.to raise_error(InconclusiveMatchError) { |e|
            expect(e.reason).to eq(UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
          }
        end
      end

      [
        ['is_not omitted', { operator: 'is_not' }],
        ['is_not null', { operator: 'is_not', value: nil }],
        ['exact null', { operator: 'exact', value: nil }],
        ['gt null', { operator: 'gt', value: nil }]
      ].each do |name, filter|
        it "stays unsupported for #{name} condition value on a listed key" do
          property = { key: 'plan', type: 'person' }.merge(filter)
          expect do
            FeatureFlagsPoller.match_property(property, {}, known_absent_scope: plan_scope)
          end.to raise_error(InconclusiveMatchError) { |e|
            expect(e.reason).to eq(UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
          }
        end
      end

      it 'stays unsupported for a JSON null condition value with a String-keyed filter' do
        property = JSON.parse('{"key": "plan", "operator": "is_not", "value": null, "type": "person"}')
        expect do
          FeatureFlagsPoller.match_property(property, {}, known_absent_scope: plan_scope)
        end.to raise_error(InconclusiveMatchError) { |e|
          expect(e.reason).to eq(UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
        }
      end

      { 'is_not_set' => true, 'is_set' => false }.each do |operator, expected|
        it "still resolves #{operator} with a null condition value on a listed key" do
          property = { key: 'plan', operator: operator, value: nil, type: 'person' }
          expect(FeatureFlagsPoller.match_property(property, {}, known_absent_scope: plan_scope)).to be(expected)
        end
      end

      [
        ['omitted', { key: 'plan', operator: 'is_not', type: 'person' }],
        ['null', { key: 'plan', operator: 'is_not', type: 'person', value: nil }]
      ].each do |name, property|
        it "leave an #{name} is_not condition value unresolved in local-only mode" do
          c = local_client(flag('no-value', property))

          snapshot = c.evaluate_flags('user-1', flag_keys: ['no-value'], only_evaluate_locally: true,
                                                person_property_keys_known_absent: ['plan'])

          expect(snapshot.get_flag('no-value')).to be_nil
          expect(snapshot.unresolved_flags).to eq('no-value' => UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
          expect(WebMock).not_to have_requested(:post, flags_endpoint)
        end

        it "fall back to /flags for an #{name} is_not condition value" do
          c = local_client(flag('no-value', property))
          stub_request(:post, flags_endpoint).to_return(
            status: 200,
            body: { flags: { 'no-value' => { key: 'no-value', enabled: false, variant: nil,
                                             metadata: { id: 1 } } } }.to_json
          )

          snapshot = c.evaluate_flags('user-1', flag_keys: ['no-value'], person_property_keys_known_absent: ['plan'])

          expect(snapshot.get_flag('no-value')).to be(false)
          expect(flags_request_body['person_property_keys_known_absent']).to eq(['plan'])
        end
      end

      it 'fall back to /flags with the listed keys' do
        c = local_client(flag('multi', person('plan', 'not_icontains_multi', ['pro'])))
        stub_request(:post, flags_endpoint).to_return(
          status: 200,
          body: { flags: { 'multi' => { key: 'multi', enabled: true, variant: nil, metadata: { id: 1 } } } }.to_json
        )

        snapshot = c.evaluate_flags('user-1', flag_keys: ['multi'], person_property_keys_known_absent: ['plan'])

        expect(snapshot.get_flag('multi')).to be(true)
        expect(flags_request_body['person_property_keys_known_absent']).to eq(['plan'])
      end
    end

    describe 'condition values a listed key does not read' do
      unusable_values = {
        ['not_regex', '['] => true,
        ['regex', '['] => false,
        ['not_regex', '(?=pro)'] => true,
        ['regex', '(?=pro)'] => false,
        ['not_regex', '\p{L}'] => true,
        ['regex', '\p{L}'] => false,
        %w[gt not-a-number] => false,
        %w[gte not-a-number] => false,
        %w[lt not-a-number] => false,
        %w[lte not-a-number] => false,
        %w[semver_eq not-a-version] => false,
        %w[semver_neq not-a-version] => false,
        %w[semver_gt not-a-version] => false,
        %w[semver_gte not-a-version] => false,
        %w[semver_lt not-a-version] => false,
        %w[semver_lte not-a-version] => false,
        %w[semver_tilde not-a-version] => false,
        %w[semver_caret not-a-version] => false,
        %w[semver_wildcard not-a-version] => false,
        %w[is_date_before not-a-date] => false,
        %w[is_date_after not-a-date] => false
      }

      unusable_values.each do |(operator, value), expected|
        it "resolves #{operator} #{value.inspect} to #{expected} on a listed key" do
          property = { key: 'plan', operator: operator, value: value, type: 'person' }
          expect(FeatureFlagsPoller.match_property(property, {}, known_absent_scope: plan_scope)).to be(expected)
        end
      end

      def unusable_value_flags(values)
        values.each_with_index.map do |((operator, value), _expected), index|
          flag("unusable-#{index}", person('plan', operator, value))
        end
      end

      def expected_unusable_values(values)
        values.each_with_index.to_h { |(_filter, expected), index| ["unusable-#{index}", expected] }
      end

      it 'resolves the flags in local-only mode' do
        c = local_client(*unusable_value_flags(unusable_values))
        expected = expected_unusable_values(unusable_values)

        snapshot = c.evaluate_flags('user-1', flag_keys: expected.keys, only_evaluate_locally: true,
                                              person_property_keys_known_absent: ['plan'])

        expect(expected.keys.to_h { |key| [key, snapshot.get_flag(key)] }).to eq(expected)
        expect(snapshot.unresolved_flags).to eq({})
      end

      it 'resolves the flags with the default getter without a remote request' do
        c = local_client(*unusable_value_flags(unusable_values))
        expected = expected_unusable_values(unusable_values)

        snapshot = c.evaluate_flags('user-1', flag_keys: expected.keys, person_property_keys_known_absent: ['plan'])

        expect(expected.keys.to_h { |key| [key, snapshot.get_flag(key)] }).to eq(expected)
        expect(WebMock).not_to have_requested(:post, flags_endpoint)
      end

      it 'still reads the condition value for a key that is not listed' do
        c = local_client(flag('bad-number', person('plan', 'gt', 'not-a-number')))

        snapshot = c.evaluate_flags('user-1', flag_keys: ['bad-number'], only_evaluate_locally: true,
                                              person_properties: { plan: 5 },
                                              person_property_keys_known_absent: ['region'])

        expect(snapshot.unresolved_flags).to eq('bad-number' => UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
      end
    end

    describe 'dynamic cohorts' do
      let(:cohorts) do
        {
          '7' => { type: 'AND', values: [{ type: 'AND', values: [
            { key: 'plan', operator: 'is_set', type: 'person', negation: true }
          ] }] }
        }
      end

      it 'apply negation after the known-absent result' do
        c = local_client(flag('no-plan-cohort', { key: 'id', value: 7, type: 'cohort' }), cohorts: cohorts)

        snapshot = c.evaluate_flags('user-1', flag_keys: ['no-plan-cohort'], only_evaluate_locally: true,
                                              person_property_keys_known_absent: ['plan'])

        expect(snapshot.get_flag('no-plan-cohort')).to be(true)
      end

      describe 'a flag leaf with an operator other than flag_evaluates_to' do
        let(:cohorts) do
          { '9' => { type: 'AND', values: [{ type: 'AND', values: [
            { key: 'parent', type: 'flag', operator: 'exact', value: 'pro' }
          ] }] } }
        end

        [{}, { 'parent' => 'pro' }].each do |person_properties|
          it "reads the listing with person properties #{person_properties.inspect}" do
            c = local_client(flag('leaf-cohort', { key: 'id', value: 9, type: 'cohort' }), cohorts: cohorts)

            snapshot = c.evaluate_flags('user-1', flag_keys: ['leaf-cohort'], only_evaluate_locally: true,
                                                  person_properties: person_properties,
                                                  person_property_keys_known_absent: ['parent'])

            expect(snapshot.get_flag('leaf-cohort')).to be(false)
            expect(snapshot.unresolved_flags).to be_empty
          end
        end
      end

      [false, true].each do |negation|
        it "check operator support before the known-absent table with negation #{negation}" do
          range_cohorts = {
            '8' => { type: 'AND', values: [{ type: 'AND', values: [
              { key: 'plan', operator: 'not_between', value: [1, 2], type: 'person', negation: negation }
            ] }] }
          }
          c = local_client(flag('range-cohort', { key: 'id', value: 8, type: 'cohort' }), cohorts: range_cohorts)
          stub_request(:post, flags_endpoint).to_return(
            status: 200,
            body: { flags: { 'range-cohort' => { key: 'range-cohort', enabled: true, variant: nil,
                                                 metadata: { id: 1 } } } }.to_json
          )

          local = c.evaluate_flags('user-1', flag_keys: ['range-cohort'], only_evaluate_locally: true,
                                             person_property_keys_known_absent: ['plan'])
          expect(local.get_flag('range-cohort')).to be_nil
          expect(local.unresolved_flags).to eq('range-cohort' => UnresolvedFlagReason::UNSUPPORTED_DEFINITION)

          remote = c.evaluate_flags('user-1', flag_keys: ['range-cohort'],
                                              person_property_keys_known_absent: ['plan'])
          expect(remote.get_flag('range-cohort')).to be(true)
          expect(flags_request_body['person_property_keys_known_absent']).to eq(['plan'])
        end
      end
    end

    describe 'filter types' do
      let(:group_type_mapping) { { '0' => 'organization', '1' => 'project' } }

      def created_at(operator, value = nil)
        filter = { key: 'created_at', operator: operator, type: 'person_metadata' }
        filter[:value] = value unless value.nil?
        filter
      end

      def group_flag(key, *properties, group_type_index: 0)
        definition = flag(key, *properties)
        definition[:filters][:aggregation_group_type_index] = group_type_index
        definition
      end

      def flag_dependency(key)
        { key: key, type: 'flag', value: true, operator: 'flag_evaluates_to', dependency_chain: [key] }
      end

      [['is_not_set', nil], ['is_date_before', '2025-01-01T00:00:00Z'],
       ['is_date_after', '2025-01-01T00:00:00Z']].each do |operator, value|
        it "do not resolve a person_metadata #{operator} filter on a listed key" do
          c = local_client(flag('old-account', created_at(operator, value)))

          snapshot = c.evaluate_flags('user-1', flag_keys: ['old-account'], only_evaluate_locally: true,
                                                person_property_keys_known_absent: ['created_at'])

          expect(snapshot.unresolved_flags).to eq('old-account' => UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
        end

        it "do not resolve a person_metadata #{operator} cohort leaf on a listed key" do
          cohorts = { '9' => { type: 'AND', values: [{ type: 'AND', values: [created_at(operator, value)] }] } }
          c = local_client(flag('old-cohort', { key: 'id', value: 9, type: 'cohort' }), cohorts: cohorts)

          snapshot = c.evaluate_flags('user-1', flag_keys: ['old-cohort'], only_evaluate_locally: true,
                                                person_property_keys_known_absent: ['created_at'])

          expect(snapshot.unresolved_flags).to eq('old-cohort' => UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
        end
      end

      it 'do not resolve a person_metadata filter on a listed key from a supplied value' do
        c = local_client(flag('old-account', created_at('is_date_before', '2025-01-01T00:00:00Z')))

        snapshot = c.evaluate_flags('user-1', flag_keys: ['old-account'], only_evaluate_locally: true,
                                              person_properties: { created_at: '2024-01-01T00:00:00Z' },
                                              person_property_keys_known_absent: ['created_at'])

        expect(snapshot.get_flag('old-account')).to be_nil
        expect(snapshot.unresolved_flags).to eq('old-account' => UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
      end

      it 'fall back to /flags for a person_metadata filter on a listed key' do
        c = local_client(flag('old-account', created_at('is_date_before', '2025-01-01T00:00:00Z')))
        stub_request(:post, flags_endpoint).to_return(
          status: 200,
          body: { flags: { 'old-account' => { key: 'old-account', enabled: true, variant: nil,
                                              metadata: { id: 1 } } } }.to_json
        )

        snapshot = c.evaluate_flags('user-1', flag_keys: ['old-account'],
                                              person_property_keys_known_absent: ['created_at'])

        expect(snapshot.get_flag('old-account')).to be(true)
        expect(flags_request_body['person_property_keys_known_absent']).to eq(['created_at'])
      end

      it 'do not resolve a group filter in a person-aggregated flag from person keys' do
        c = local_client(flag('person-flag', { key: 'tier', operator: 'is_not_set', type: 'group',
                                               group_type_index: 0 }),
                         group_type_mapping: group_type_mapping)

        snapshot = c.evaluate_flags('user-1', flag_keys: ['person-flag'], groups: { organization: 'acme' },
                                              only_evaluate_locally: true,
                                              person_property_keys_known_absent: ['tier'])

        expect(snapshot.unresolved_flags).to eq('person-flag' => UnresolvedFlagReason::MISSING_CONTEXT)
      end

      it 'do not resolve a group filter in a group-aggregated flag from person keys' do
        c = local_client(group_flag('org-flag', { key: 'tier', operator: 'is_not_set', type: 'group',
                                                  group_type_index: 0 }),
                         group_type_mapping: group_type_mapping)

        snapshot = c.evaluate_flags('user-1', flag_keys: ['org-flag'], groups: { organization: 'acme' },
                                              only_evaluate_locally: true,
                                              person_property_keys_known_absent: ['tier'])

        expect(snapshot.unresolved_flags).to eq('org-flag' => UnresolvedFlagReason::MISSING_CONTEXT)
      end

      it 'do not resolve a group filter for another group type from group keys' do
        c = local_client(group_flag('org-flag', { key: 'tier', operator: 'is_not_set', type: 'group',
                                                  group_type_index: 1 }),
                         group_type_mapping: group_type_mapping)

        snapshot = c.evaluate_flags('user-1', flag_keys: ['org-flag'], groups: { organization: 'acme', project: 'web' },
                                              only_evaluate_locally: true,
                                              group_property_keys_known_absent: { organization: ['tier'] })

        expect(snapshot.unresolved_flags).to eq('org-flag' => UnresolvedFlagReason::MISSING_CONTEXT)
      end

      it 'do not resolve a person filter in a group-aggregated flag from group keys' do
        c = local_client(group_flag('org-flag', person('plan', 'is_not_set')), group_type_mapping: group_type_mapping)

        snapshot = c.evaluate_flags('user-1', flag_keys: ['org-flag'], groups: { organization: 'acme' },
                                              only_evaluate_locally: true,
                                              group_property_keys_known_absent: { organization: ['plan'] })

        expect(snapshot.unresolved_flags).to eq('org-flag' => UnresolvedFlagReason::MISSING_CONTEXT)
      end

      it 'do not resolve a person cohort leaf in a group-aggregated flag from group keys' do
        cohorts = { '7' => { type: 'AND', values: [{ type: 'AND', values: [person('plan', 'is_not_set')] }] } }
        c = local_client(group_flag('org-cohort', { key: 'id', value: 7, type: 'cohort' }),
                         cohorts: cohorts, group_type_mapping: group_type_mapping)

        snapshot = c.evaluate_flags('user-1', flag_keys: ['org-cohort'], groups: { organization: 'acme' },
                                              only_evaluate_locally: true,
                                              group_property_keys_known_absent: { organization: ['plan'] })

        expect(snapshot.unresolved_flags).to eq('org-cohort' => UnresolvedFlagReason::MISSING_CONTEXT)
      end

      it 'do not leak person keys into a group-aggregated flag dependency' do
        org_parent = group_flag('org-parent', { key: 'tier', operator: 'is_not_set', type: 'group',
                                                group_type_index: 0 })
        c = local_client(org_parent, flag('person-child', flag_dependency('org-parent')),
                         group_type_mapping: group_type_mapping)

        snapshot = c.evaluate_flags('user-1', flag_keys: ['person-child'], groups: { organization: 'acme' },
                                              group_properties: { organization: { tier: 'enterprise' } },
                                              person_property_keys_known_absent: ['tier'],
                                              only_evaluate_locally: true)

        expect(snapshot.get_flag('person-child')).to be(false)
        expect(snapshot.unresolved_flags).to eq({})
      end

      it 'do not leak group keys into a person-aggregated flag dependency' do
        org_child = group_flag('org-child', flag_dependency('person-parent'))
        c = local_client(flag('person-parent', person('tier', 'is_not_set')), org_child,
                         group_type_mapping: group_type_mapping)

        snapshot = c.evaluate_flags('user-1', flag_keys: ['org-child'], groups: { organization: 'acme' },
                                              person_properties: { tier: 'pro' },
                                              group_property_keys_known_absent: { organization: ['tier'] },
                                              only_evaluate_locally: true)

        expect(snapshot.get_flag('org-child')).to be(false)
        expect(snapshot.unresolved_flags).to eq({})
      end

      it 'apply the group keys of a group-aggregated dependency instead of person values' do
        org_parent = group_flag('org-parent', { key: 'tier', operator: 'exact', value: 'pro', type: 'group',
                                                group_type_index: 0 })
        c = local_client(org_parent, flag('person-child', flag_dependency('org-parent')),
                         group_type_mapping: group_type_mapping)

        snapshot = c.evaluate_flags('user-1', flag_keys: %w[person-child org-parent],
                                              groups: { organization: 'acme' },
                                              person_properties: { tier: 'pro' },
                                              group_property_keys_known_absent: { organization: ['tier'] },
                                              only_evaluate_locally: true)

        expect(snapshot.get_flag('org-parent')).to be(false)
        expect(snapshot.get_flag('person-child')).to be(false)
      end

      it 'evaluate a group-aggregated dependency as false when its group is not passed' do
        org_parent = group_flag('org-parent', { key: 'tier', operator: 'is_not_set', type: 'group',
                                                group_type_index: 0 })
        c = local_client(org_parent, flag('person-child', flag_dependency('org-parent')),
                         group_type_mapping: group_type_mapping)

        snapshot = c.evaluate_flags('user-1', flag_keys: %w[person-child org-parent], groups: {},
                                              group_property_keys_known_absent: { organization: ['tier'] },
                                              only_evaluate_locally: true)

        expect(snapshot.get_flag('org-parent')).to be(false)
        expect(snapshot.get_flag('person-child')).to be(false)
      end

      it 'evaluate a group-aggregated dependency with its group properties, not person properties' do
        org_parent = group_flag('org-parent',
                                { key: 'tier', operator: 'is_not_set', type: 'group', group_type_index: 0 },
                                { key: 'region', operator: 'exact', value: 'us', type: 'group', group_type_index: 0 })
        c = local_client(org_parent, flag('person-child', flag_dependency('org-parent')),
                         group_type_mapping: group_type_mapping)

        snapshot = c.evaluate_flags('user-1', flag_keys: %w[person-child org-parent],
                                              groups: { organization: 'acme' },
                                              person_properties: { region: 'us' },
                                              group_properties: { organization: { region: 'eu' } },
                                              group_property_keys_known_absent: { organization: ['tier'] },
                                              only_evaluate_locally: true)

        expect(snapshot.get_flag('org-parent')).to be(false)
        expect(snapshot.get_flag('person-child')).to be(false)
      end

      it 'evaluate a person-aggregated dependency with person properties, not group properties' do
        person_parent = flag('person-parent', person('plan', 'is_not_set'), person('region', 'exact', 'us'))
        c = local_client(person_parent, group_flag('org-child', flag_dependency('person-parent')),
                         group_type_mapping: group_type_mapping)

        snapshot = c.evaluate_flags('user-1', flag_keys: %w[org-child person-parent],
                                              groups: { organization: 'acme' },
                                              person_properties: { region: 'us' },
                                              group_properties: { organization: { region: 'eu' } },
                                              person_property_keys_known_absent: ['plan'],
                                              only_evaluate_locally: true)

        expect(snapshot.get_flag('person-parent')).to be(true)
        expect(snapshot.get_flag('org-child')).to be(true)
      end

      it 'apply group keys to a legacy group filter without group_type_index' do
        legacy_exact = group_flag('legacy-exact', { key: 'tier', operator: 'exact', value: 'enterprise',
                                                    type: 'group' })
        legacy_unset = group_flag('legacy-unset', { key: 'tier', operator: 'is_not_set', type: 'group' })
        c = local_client(legacy_exact, legacy_unset, group_type_mapping: group_type_mapping)

        snapshot = c.evaluate_flags('user-1', flag_keys: %w[legacy-exact legacy-unset],
                                              groups: { organization: 'acme' },
                                              group_properties: { organization: { tier: 'enterprise' } },
                                              group_property_keys_known_absent: { organization: ['tier'] },
                                              only_evaluate_locally: true)

        expect(snapshot.get_flag('legacy-exact')).to be(false)
        expect(snapshot.get_flag('legacy-unset')).to be(true)
      end

      it 'do not apply group keys to a group filter for another group type' do
        other_type = group_flag('other-type', { key: 'tier', operator: 'is_not_set', type: 'group',
                                                group_type_index: 1 })
        c = local_client(other_type, group_type_mapping: group_type_mapping)

        snapshot = c.evaluate_flags('user-1', flag_keys: ['other-type'],
                                              groups: { organization: 'acme', project: 'web' },
                                              group_property_keys_known_absent: { organization: ['tier'] },
                                              only_evaluate_locally: true)

        expect(snapshot.unresolved_flags).to eq('other-type' => UnresolvedFlagReason::MISSING_CONTEXT)
      end

      it 'apply group keys to a dependency with the same group aggregation' do
        org_parent = group_flag('org-parent', { key: 'tier', operator: 'is_not_set', type: 'group',
                                                group_type_index: 0 })
        c = local_client(org_parent, group_flag('org-child', flag_dependency('org-parent')),
                         group_type_mapping: group_type_mapping)

        snapshot = c.evaluate_flags('user-1', flag_keys: ['org-child'], groups: { organization: 'acme' },
                                              group_property_keys_known_absent: { organization: ['tier'] },
                                              only_evaluate_locally: true)

        expect(snapshot.get_flag('org-child')).to be(true)
      end
    end

    it 'applies to flag dependencies' do
      dependency = { key: 'incomplete', type: 'flag', value: true, operator: 'flag_evaluates_to',
                     dependency_chain: ['incomplete'] }
      c = local_client(flag('incomplete', person('plan', 'is_not_set')), flag('dependent', dependency))

      snapshot = c.evaluate_flags('user-1', flag_keys: ['dependent'], only_evaluate_locally: true,
                                            person_property_keys_known_absent: ['plan'])

      expect(snapshot.get_flag('dependent')).to be(true)
    end

    describe 'feature enrollment' do
      let(:enrollment_key) { '$feature_enrollment/beta-feature' }

      def enrollment_flag(*properties)
        flag('beta-feature', *properties).tap { |f| f[:filters][:feature_enrollment] = true }
      end

      it 'resolves from the release conditions when the enrollment key is listed' do
        c = local_client(enrollment_flag)

        expect(c.get_feature_flag('beta-feature', 'user-1', person_property_keys_known_absent: [enrollment_key]))
          .to be(true)
        expect(WebMock).not_to have_requested(:post, flags_endpoint)
      end

      it 'lets the listing override a supplied enrollment value' do
        c = local_client(enrollment_flag(person('plan', 'exact', 'pro')))

        snapshot = c.evaluate_flags('user-1', flag_keys: ['beta-feature'], only_evaluate_locally: true,
                                              person_properties: { enrollment_key => true },
                                              person_property_keys_known_absent: [enrollment_key, 'plan'])

        expect(snapshot.get_flag('beta-feature')).to be(false)
        expect(snapshot.unresolved_flags).to be_empty
      end

      it 'resolves a dependency on the enrollment flag when the enrollment key is listed' do
        dependency = { key: 'beta-feature', type: 'flag', value: true, operator: 'flag_evaluates_to',
                       dependency_chain: ['beta-feature'] }
        c = local_client(enrollment_flag, flag('dependent', dependency))

        unlisted = c.evaluate_flags('user-1', flag_keys: ['dependent'], only_evaluate_locally: true)
        listed = c.evaluate_flags('user-1', flag_keys: ['dependent'], only_evaluate_locally: true,
                                            person_property_keys_known_absent: [enrollment_key])

        expect(unlisted.unresolved_flags).to eq('dependent' => UnresolvedFlagReason::UNRESOLVED_DEPENDENCY)
        expect(listed.get_flag('dependent')).to be(true)
      end

      it 'reports a definition cause of the release conditions when the enrollment key is listed' do
        dependency = { key: 'needs-region', type: 'flag', value: true, operator: 'flag_evaluates_to',
                       dependency_chain: ['needs-region'] }
        beta = enrollment_flag(dependency).tap do |f|
          f[:filters][:groups] << { properties: [person('plan', 'future_operator', 'x')], rollout_percentage: 100 }
        end
        c = local_client(beta, flag('needs-region', { key: 'id', value: 42, type: 'cohort' }))

        snapshot = c.evaluate_flags('user-1', flag_keys: ['beta-feature'], only_evaluate_locally: true,
                                              person_property_keys_known_absent: [enrollment_key])

        expect(snapshot.unresolved_flags).to eq('beta-feature' => UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
      end
    end

    describe 'the /flags request body' do
      let(:inconclusive_flag) { flag('needs-region', person('region', 'exact', 'eu')) }

      it 'includes the listed person and group keys on fallback' do
        c = local_client(inconclusive_flag)

        c.evaluate_flags('user-1', groups: { organization: 'acme' },
                                   person_property_keys_known_absent: ['plan'],
                                   group_property_keys_known_absent: { organization: ['tier'] })

        body = flags_request_body
        expect(body['person_property_keys_known_absent']).to eq(['plan'])
        expect(body['group_property_keys_known_absent']).to eq('organization' => ['tier'])
      end

      it 'omits the fields when nothing was provided' do
        c = local_client(inconclusive_flag)

        c.evaluate_flags('user-1')

        body = flags_request_body
        expect(body).not_to have_key('person_property_keys_known_absent')
        expect(body).not_to have_key('group_property_keys_known_absent')
      end

      it 'omits empty fields' do
        c = local_client(inconclusive_flag)

        c.evaluate_flags('user-1', person_property_keys_known_absent: [],
                                   group_property_keys_known_absent: { organization: [] })

        body = flags_request_body
        expect(body).not_to have_key('person_property_keys_known_absent')
        expect(body).not_to have_key('group_property_keys_known_absent')
      end

      it 'includes the listed keys for the legacy single-flag getter' do
        c = local_client(inconclusive_flag)
        allow(Kernel).to receive(:warn)

        c.get_feature_flag_result('needs-region', 'user-1', person_property_keys_known_absent: ['plan'])

        expect(flags_request_body['person_property_keys_known_absent']).to eq(['plan'])
      end

      it 'includes the listed keys for all flags and payloads' do
        c = local_client(inconclusive_flag)

        c.get_all_flags_and_payloads('user-1', group_property_keys_known_absent: { organization: ['tier'] })

        expect(flags_request_body['group_property_keys_known_absent']).to eq('organization' => ['tier'])
      end

      it 'includes the listed keys for send_feature_flags on capture' do
        c = local_client(inconclusive_flag)
        allow(Kernel).to receive(:warn)

        c.capture(distinct_id: 'user-1', event: 'signed_up',
                  send_feature_flags: { person_property_keys_known_absent: ['plan'] })

        expect(flags_request_body['person_property_keys_known_absent']).to eq(['plan'])
      end

      it 'includes the listed keys for a SendFeatureFlagsOptions object on capture' do
        c = local_client(inconclusive_flag)
        allow(Kernel).to receive(:warn)
        options = SendFeatureFlagsOptions.new(group_property_keys_known_absent: { organization: ['tier'] })

        c.capture(distinct_id: 'user-1', event: 'signed_up', send_feature_flags: options)

        expect(flags_request_body['group_property_keys_known_absent']).to eq('organization' => ['tier'])
      end
    end

    describe 'public flag getters' do
      {
        'get_feature_flag' => ->(c, key, **kw) { c.get_feature_flag(key, 'user-1', **kw) },
        'is_feature_enabled' => ->(c, key, **kw) { c.is_feature_enabled(key, 'user-1', **kw) },
        'get_feature_flag_result' => ->(c, key, **kw) { c.get_feature_flag_result(key, 'user-1', **kw)&.value },
        'get_feature_flag_payload' => ->(c, key, **kw) { c.get_feature_flag_payload(key, 'user-1', **kw) },
        'get_all_flags' => ->(c, key, **kw) { c.get_all_flags('user-1', **kw)[key] },
        'get_all_flags_and_payloads' => lambda { |c, key, **kw|
          c.get_all_flags_and_payloads('user-1', **kw)[:featureFlagPayloads][key]
        },
        'evaluate_flags' => ->(c, key, **kw) { c.evaluate_flags('user-1', flag_keys: [key], **kw).get_flag(key) }
      }.each do |method, call|
        context method do
          it 'resolves a listed key locally without a remote request' do
            definition = flag('incomplete', person('plan', 'is_not_set'))
            definition[:filters][:payloads] = { 'true' => '"listed"' }
            c = local_client(definition)

            result = call.call(c, 'incomplete', person_property_keys_known_absent: ['plan'])

            expect(result).to(satisfy { |value| [true, '"listed"'].include?(value) })
            expect(WebMock).not_to have_requested(:post, flags_endpoint)
          end

          it 'sends the listed keys on fallback' do
            c = local_client(flag('needs-region', person('region', 'exact', 'eu')))

            call.call(c, 'needs-region', person_property_keys_known_absent: ['plan'],
                                         group_property_keys_known_absent: { organization: ['tier'] })

            body = flags_request_body
            expect(body['person_property_keys_known_absent']).to eq(['plan'])
            expect(body['group_property_keys_known_absent']).to eq('organization' => ['tier'])
          end
        end
      end
    end

    describe 'capture(send_feature_flags:)' do
      def group_filter(key, operator, value = nil)
        filter = { key: key, operator: operator, type: 'group', group_type_index: 1 }
        filter[:value] = value unless value.nil?
        filter
      end

      before { allow(Kernel).to receive(:warn) }

      it 'resolves a mixed-targeting group condition locally without group_properties' do
        definition = flag('mixed')
        definition[:filters][:groups] = [{
          properties: [group_filter('tier', 'is_not_set')], rollout_percentage: 100, aggregation_group_type_index: 1
        }]
        c = local_client(definition, group_type_mapping: { '1' => 'project' })

        c.capture(distinct_id: 'user-1', event: 'signed_up', groups: { project: 'p1' },
                  send_feature_flags: { only_evaluate_locally: true,
                                        group_property_keys_known_absent: { project: ['tier'] } })

        properties = c.dequeue_last_message[:properties]
        expect(properties['$feature/mixed']).to be(true)
        expect(properties['$active_feature_flags']).to eq(['mixed'])
        expect(WebMock).not_to have_requested(:post, flags_endpoint)
      end

      it 'resolves a group flag that also reads $group_key without group_properties' do
        definition = flag('group-flag', group_filter('tier', 'is_not_set'), group_filter('$group_key', 'exact', 'acme'))
        definition[:filters][:aggregation_group_type_index] = 1
        c = local_client(definition, group_type_mapping: { '1' => 'project' })
        options = SendFeatureFlagsOptions.new(only_evaluate_locally: true,
                                              group_property_keys_known_absent: { project: ['tier'] })

        c.capture(distinct_id: 'user-1', event: 'signed_up', groups: { project: 'acme' }, send_feature_flags: options)

        message = c.dequeue_last_message
        expect(message[:properties]['$feature/group-flag']).to be(true)
        expect(message[:properties]['$groups']).to eq(project: 'acme')
      end

      it 'warns and still captures the event without flags for an invalid listing' do
        c = local_client(flag('incomplete', person('plan', 'is_not_set')))
        logger = instance_double(Logger, warn: nil)
        allow(c).to receive(:logger).and_return(logger)

        result = c.capture(distinct_id: 'user-1', event: 'signed_up',
                           send_feature_flags: { person_property_keys_known_absent: 'plan' })

        expect(result).to be(true)
        message = c.dequeue_last_message
        expect(message[:event]).to eq('signed_up')
        expect(message[:properties]).not_to have_key('$feature/incomplete')
        expect(logger).to have_received(:warn).with(/person_property_keys_known_absent must be an Array/)
        expect(WebMock).not_to have_requested(:post, flags_endpoint)
      end
    end

    describe 'other inputs' do
      it 'accepts Set inputs for person and group keys' do
        definition = flag('incomplete', person('plan', 'is_not_set'))
        c = local_client(definition)

        snapshot = c.evaluate_flags('user-1', only_evaluate_locally: true,
                                              person_property_keys_known_absent: Set['plan'],
                                              group_property_keys_known_absent: { organization: Set['tier'] })

        expect(snapshot.get_flag('incomplete')).to be(true)
      end

      it 'resolves get_feature_flag_payload locally for a listed key' do
        definition = flag('incomplete', person('plan', 'is_not_set'))
        definition[:filters][:payloads] = { 'true' => '{"tier":"starter"}' }
        c = local_client(definition)

        payload = c.get_feature_flag_payload('incomplete', 'user-1', person_property_keys_known_absent: ['plan'])

        expect(payload).to eq('{"tier":"starter"}')
        expect(WebMock).not_to have_requested(:post, flags_endpoint)
      end

      it 'sends the listed keys when get_feature_flag_payload falls back to /flags' do
        c = local_client(flag('incomplete', person('region', 'exact', 'eu')))

        c.get_feature_flag_payload('incomplete', 'user-1', person_property_keys_known_absent: ['plan'])

        expect(flags_request_body['person_property_keys_known_absent']).to eq(['plan'])
      end
    end

    describe 'limits' do
      let(:too_many) { Array.new(KnownAbsentPropertyKeys::MAX_KEYS + 1, 'plan') }

      it 'accepts 1000 keys' do
        c = local_client(flag('needs-region', person('region', 'exact', 'eu')))

        c.evaluate_flags('user-1', person_property_keys_known_absent: Array.new(1000) { |i| "key-#{i}" })

        expect(flags_request_body['person_property_keys_known_absent'].length).to eq(1000)
      end

      it 'rejects more than 1000 person keys, counting duplicates, without a request' do
        c = local_client(flag('needs-region', person('region', 'exact', 'eu')))

        expect do
          c.evaluate_flags('user-1', person_property_keys_known_absent: too_many)
        end.to raise_error(ArgumentError, /person_property_keys_known_absent allows at most 1000 keys/)
        expect(WebMock).not_to have_requested(:post, flags_endpoint)
      end

      it 'rejects more than 1000 person keys for an empty flag scope' do
        c = local_client(flag('needs-region', person('region', 'exact', 'eu')))

        expect do
          c.evaluate_flags('user-1', flag_keys: [], person_property_keys_known_absent: too_many)
        end.to raise_error(ArgumentError, /person_property_keys_known_absent allows at most 1000 keys/)
      end

      it 'rejects more than 1000 keys for one group type' do
        c = local_client(flag('needs-region', person('region', 'exact', 'eu')))

        expect do
          c.get_all_flags('user-1', group_property_keys_known_absent: { organization: too_many })
        end.to raise_error(ArgumentError, /group_property_keys_known_absent\[organization\] allows at most 1000/)
        expect(WebMock).not_to have_requested(:post, flags_endpoint)
      end

      it 'counts group keys per group type' do
        known_absent = KnownAbsentPropertyKeys.build(
          nil, { organization: Array.new(1000, 'tier'), project: Array.new(1000, 'tier') }
        )

        expect(known_absent.group_keys(:project)).to eq(Set['tier'])
      end

      it 'merges String and Symbol names for the same group type before the limit check' do
        known_absent = KnownAbsentPropertyKeys.build(nil, { organization: ['tier'], 'organization' => ['region'] })

        expect(known_absent.group_keys(:organization)).to eq(Set['tier', 'region'])
        expect(known_absent.request_fields)
          .to eq(group_property_keys_known_absent: { 'organization' => %w[tier region] })
        too_many = { organization: Array.new(600, 'tier'), 'organization' => Array.new(401, 'region') }
        expect { KnownAbsentPropertyKeys.build(nil, too_many) }
          .to raise_error(ArgumentError, /allows at most 1000 keys, got 1001/)
      end

      it 'rejects inputs of the wrong type' do
        expect { KnownAbsentPropertyKeys.build('plan', nil) }.to raise_error(ArgumentError)
        expect { KnownAbsentPropertyKeys.build(nil, ['tier']) }.to raise_error(ArgumentError)
        expect { KnownAbsentPropertyKeys.build([1], nil) }.to raise_error(ArgumentError)
        expect { KnownAbsentPropertyKeys.build(nil, { 1 => ['tier'] }) }.to raise_error(ArgumentError)
      end
    end
  end
end
