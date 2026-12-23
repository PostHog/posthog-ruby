# frozen_string_literal: true

require 'spec_helper'
require 'bigdecimal'
require 'timecop'

module PostHog
  RSpec::Support::ObjectFormatter.default_instance.max_formatted_output_length = nil

  flags_endpoint = 'https://us.i.posthog.com/flags/?v=2'

  describe 'local evaluation' do
    describe 'numeric ordering' do
      [
        { operator: 'gt', filter: 2, properties: { score: '10' }, expected: true },
        { operator: 'lt', filter: 30, properties: { score: '100' }, expected: false },
        { operator: 'gte', filter: '5', properties: { score: '10' }, expected: true },
        { operator: 'lte', filter: '5', properties: { score: '10' }, expected: false },
        { operator: 'gt', filter: '2', properties: { score: BigDecimal('10') }, expected: true },
        { operator: 'gte', filter: '10', properties: { score: BigDecimal('10') }, expected: true },
        { operator: 'lt', filter: '30', properties: { score: BigDecimal('10') }, expected: true },
        { operator: 'lte', filter: '10', properties: { score: BigDecimal('10') }, expected: true },
        {
          operator: 'lte', filter: '9007199254740992',
          properties: { score: BigDecimal('9007199254740993') }, expected: true
        },
        { operator: 'gte', filter: '0', properties: { score: BigDecimal('1e-400') }, expected: true },
        { operator: 'lt', filter: '5', properties: { score: BigDecimal('NaN') }, expected: false },
        { operator: 'gt', filter: '5', properties: { score: BigDecimal('Infinity') }, expected: false },
        { operator: 'lt', filter: '5', properties: { score: BigDecimal('-Infinity') }, expected: false },
        { operator: 'gt', filter: '5', properties: { score: BigDecimal('1e400') }, expected: false },
        { operator: 'gt', filter: '5', properties: { score: '10px' }, expected: false },
        { operator: 'lt', filter: 5, properties: { score: nil }, expected: false },
        { operator: 'gt', filter: '5px', properties: { score: '10' }, expected: 'server-fallback' },
        { operator: 'gt', filter: '5px', properties: { score: nil }, expected: 'server-fallback' },
        { operator: 'gt', filter: '5', properties: {}, expected: 'server-fallback' }
      ].each do |test_case|
        it "evaluates #{test_case.inspect} with the expected fallback boundary" do
          flag = {
            key: 'numeric-flag', active: true,
            filters: {
              groups: [{
                properties: [{
                  key: 'score', type: 'person', operator: test_case[:operator], value: test_case[:filter]
                }],
                rollout_percentage: 100
              }]
            }
          }
          stub_request(:get, 'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true')
            .to_return(status: 200, body: { flags: [flag] }.to_json)
          stub_request(:post, flags_endpoint)
            .to_return(status: 200, body: { featureFlags: { 'numeric-flag' => 'server-fallback' } }.to_json)

          client = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)
          options = { person_properties: test_case[:properties], flag_keys: ['numeric-flag'] }
          local_expected = test_case[:expected] == 'server-fallback' ? nil : test_case[:expected]
          local_flags = client.evaluate_flags('test-id', **options, only_evaluate_locally: true)
          expect(local_flags.get_flag('numeric-flag')).to eq(local_expected)
          assert_not_requested :post, flags_endpoint

          flags = client.evaluate_flags('test-id', **options)
          expect(flags.get_flag('numeric-flag')).to eq(test_case[:expected])
          if test_case[:expected] == 'server-fallback'
            assert_requested :post, flags_endpoint, times: 1
          else
            assert_not_requested :post, flags_endpoint
          end
        ensure
          client&.shutdown
        end
      end
    end

    it 'evaluates person properties' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'person-flag',
            'is_simple_flag' => true,
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [
                    {
                      'key' => 'region',
                      'operator' => 'exact',
                      'value' => ['USA'],
                      'type' => 'person'
                    }
                  ],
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

      # shouldn't call flags
      stub_request(:post, flags_endpoint)
        .to_return(status: 400)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      expect(c.get_feature_flag('person-flag', 'some-distinct-id',
                                person_properties: { 'region' => 'USA' })).to eq(true)
      expect(c.get_feature_flag('person-flag', 'some-distinct-id',
                                person_properties: { 'region' => 'USA' })).to eq(true)
      expect(c.get_feature_flag('person-flag', 'some-distinct-id',
                                person_properties: { 'region' => 'Canada' })).to eq(false)
      expect(c.get_feature_flag('person-flag', 'some-distinct-id',
                                person_properties: { 'region' => 'Canada' })).to eq(false)
    end

    it 'evaluates distinct_id locally without sending it in person_properties' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Distinct ID Feature',
            'key' => 'distinct-id-flag',
            'is_simple_flag' => true,
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [
                    {
                      'key' => 'distinct_id',
                      'operator' => 'exact',
                      'value' => 'some-distinct-id',
                      'type' => 'person'
                    }
                  ],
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
      stub_request(:post, flags_endpoint).to_return(status: 400)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)
      person_properties = { region: 'USA' }

      expect(c.get_feature_flag('distinct-id-flag', 'some-distinct-id',
                                person_properties: person_properties,
                                only_evaluate_locally: true,
                                send_feature_flag_events: false)).to eq(true)
      expect(person_properties).not_to have_key(:distinct_id)
      expect(a_request(:post, flags_endpoint)).not_to have_been_made
    end

    it 'accepts symbol flag keys when evaluating locally' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Symbol Flag',
            'key' => 'symbol-flag',
            'is_simple_flag' => true,
            'active' => true,
            'filters' => {
              'groups' => [{ 'rollout_percentage' => 100 }],
              'payloads' => { 'true' => '{"source":"local"}' }
            }
          }
        ]
      }
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: api_feature_flag_res.to_json)
      stub_request(:post, flags_endpoint).to_return(status: 400)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      expect(c.get_feature_flag(:'symbol-flag', 'some-distinct-id',
                                send_feature_flag_events: false)).to eq(true)
      expect(c.is_feature_enabled(:'symbol-flag', 'some-distinct-id',
                                  send_feature_flag_events: false)).to eq(true)

      result = c.get_feature_flag_result(:'symbol-flag', 'some-distinct-id', send_feature_flag_events: false)
      expect(result.key).to eq('symbol-flag')
      expect(result.value).to eq(true)
      expect(c.get_feature_flag_payload(:'symbol-flag', 'some-distinct-id')).to eq('{"source":"local"}')
      assert_not_requested :post, flags_endpoint
    end

    it 'evaluates group properties' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'group-flag',
            'is_simple_flag' => true,
            'active' => true,
            'filters' => {
              'aggregation_group_type_index' => 0,
              'groups' => [
                {
                  'properties' => [
                    {
                      'group_type_index' => 0,
                      'key' => 'name',
                      'operator' => 'exact',
                      'value' => ['Project Name 1'],
                      'type' => 'group'
                    }
                  ],
                  'rollout_percentage' => 35
                }
              ]
            }
          }
        ],
        'group_type_mapping' => { '0' => 'company', '1' => 'project' }
      }
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: api_feature_flag_res.to_json)

      # shouldn't call flags
      stub_request(:post, flags_endpoint)
        .to_return(status: 200, body: { 'featureFlags' => { 'group-flag' => 'flags-fallback-value' } }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      # groups not passed in, hence false
      expect(c.get_feature_flag('group-flag', 'some-distinct-id',
                                group_properties: { 'company' => { 'name' => 'Project Name 1' } })).to eq(false)
      expect(c.get_feature_flag('group-flag', 'some-distinct-id',
                                group_properties: { 'company' => { 'name' => 'Project Name 1' } })).to eq(false)
      expect(c.get_feature_flag('group-flag', 'some-distinct-2',
                                group_properties: { 'company' => { 'name' => 'Project Name 2' } })).to eq(false)

      # this is good
      expect(c.get_feature_flag(
               'group-flag',
               'some-distinct-2',
               groups: { 'company' => 'amazon_without_rollout' },
               group_properties: { 'company' => { 'name' => 'Project Name 1' } }
             )).to eq(true)
      expect(c.get_feature_flag(
               'group-flag',
               'some-distinct-2',
               groups: { 'company' => 'amazon_without_rollout' },
               group_properties: { 'company' => { 'name' => 'Project Name 1' } }
             )).to eq(true)
      expect(c.get_feature_flag(
               'group-flag',
               'some-distinct-2',
               groups: { 'company' => 'amazon_without_rollout' },
               group_properties: { 'company' => { 'name' => 'Project Name 1' } }
             )).to eq(true)

      # rollout % not met
      expect(c.get_feature_flag(
               'group-flag',
               'some-distinct-2',
               groups: { 'company' => 'amazon' },
               group_properties: { 'company' => { 'name' => 'Project Name 1' } }
             )).to eq(false)

      # property mismatch
      expect(c.get_feature_flag(
               'group-flag',
               'some-distinct-2',
               groups: { 'company' => 'amazon_without_rollout' },
               group_properties: { 'company' => { 'name' => 'Project Name 2' } }
             )).to eq(false)

      assert_not_requested :post, flags_endpoint
    end

    it 'evaluates group properties and falls back to server when group_type_mappings not present' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'group-flag',
            'is_simple_flag' => true,
            'active' => true,
            'filters' => {
              'aggregation_group_type_index' => 0,
              'groups' => [
                {
                  'properties' => [
                    {
                      'group_type_index' => 0,
                      'key' => 'name',
                      'operator' => 'exact',
                      'value' => ['Project Name 1'],
                      'type' => 'group'
                    }
                  ],
                  'rollout_percentage' => 35
                }
              ]
            }
          }
        ]
        # "group_type_mapping" => {}
      }
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: api_feature_flag_res.to_json)

      stub_request(:post, flags_endpoint)
        .to_return(status: 200, body: { 'featureFlags' => { 'group-flag' => 'flags-fallback-value' } }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      # group_type_mappings not present, so fallback to `/flags`
      expect(c.get_feature_flag(
               'group-flag',
               'some-distinct-2',
               groups: { 'company' => 'amazon' },
               group_properties: { 'company' => { 'name' => 'Project Name 2' } }
             )).to eq('flags-fallback-value')
      assert_requested :post, flags_endpoint, times: 1
    end

    it 'evaluates flag with complex definition' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'complex-flag',
            'is_simple_flag' => false,
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [
                    {
                      'key' => 'region',
                      'operator' => 'exact',
                      'value' => ['USA'],
                      'type' => 'person'
                    },
                    {
                      'key' => 'name',
                      'operator' => 'exact',
                      'value' => ['Aloha'],
                      'type' => 'person'
                    }
                  ],
                  'rollout_percentage' => 100
                },
                {
                  'properties' => [
                    {
                      'key' => 'email',
                      'operator' => 'exact',
                      'value' => ['a@b.com', 'b@c.com'],
                      'type' => 'person'
                    }
                  ],
                  'rollout_percentage' => 30
                },
                {
                  'properties' => [
                    {
                      'key' => 'doesnt_matter',
                      'operator' => 'exact',
                      'value' => %w[1 2],
                      'type' => 'person'
                    }
                  ],
                  'rollout_percentage' => 0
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
        .to_return(status: 200, body: { 'featureFlags' => { 'complex-flag' => 'flags-fallback-value' } }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      expect(c.get_feature_flag('complex-flag', 'some-distinct-id',
                                person_properties: { 'region' => 'USA', 'name' => 'Aloha' })).to eq(true)
      expect(c.get_feature_flag('complex-flag', 'some-distinct-id',
                                person_properties: { 'region' => 'USA', 'name' => 'Aloha' })).to eq(true)
      assert_not_requested :post, flags_endpoint

      # this distinctIDs hash is < rollout %
      expect(c.get_feature_flag('complex-flag', 'some-distinct-id_within_rollout?',
                                person_properties: { 'region' => 'USA', 'email' => 'a@b.com' })).to eq(true)
      assert_not_requested :post, flags_endpoint

      # will fall back on `/flags`, as all properties present for second group, but that group resolves to false
      expect(c.get_feature_flag(
               'complex-flag',
               'some-distinct-id_outside_rollout?',
               person_properties: { 'region' => 'USA',
                                    'email' => 'a@b.com' }
             )).to eq('flags-fallback-value')
      assert_requested :post, flags_endpoint, times: 1
      expect(WebMock).to have_requested(:post, flags_endpoint).with(
        body: {
          'distinct_id' => 'some-distinct-id_outside_rollout?',
          'groups' => {},
          'group_properties' => {},
          'person_properties' => { 'region' => 'USA',
                                   'email' => 'a@b.com' },
          'geoip_disable' => false, 'token' => 'testsecret'
        }
      )

      WebMock.reset_executed_requests!

      # same as above
      expect(c.get_feature_flag('complex-flag', 'some-distinct-id',
                                person_properties: { 'doesnt_matter' => '1' })).to eq('flags-fallback-value')
      assert_requested :post, flags_endpoint, times: 1

      expect(WebMock).to have_requested(:post, flags_endpoint).with(
        body: {
          'distinct_id' => 'some-distinct-id',
          'groups' => {},
          'group_properties' => {},
          'person_properties' => { 'doesnt_matter' => '1' },
          'geoip_disable' => false, 'token' => 'testsecret'
        }
      )

      WebMock.reset_executed_requests!

      expect(c.get_feature_flag(
               'complex-flag',
               'some-distinct-id',
               person_properties: { 'region' => 'USA' }
             )).to eq('flags-fallback-value')
      assert_requested :post, flags_endpoint, times: 1
      WebMock.reset_executed_requests!

      # won't need to fallback when all values are present, and resolves to False
      expect(c.get_feature_flag(
               'complex-flag',
               'some-distinct-id_outside_rollout?',
               person_properties: {
                 'region' => 'USA',
                 'email' => 'a@b.com',
                 'name' => 'X',
                 'doesnt_matter' => '1'
               }
             )).to eq(false)
      assert_not_requested :post, flags_endpoint
    end

    it 'falls back to server' do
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
                  'properties' => [{ 'key' => 'id', 'value' => 98, 'operator' => nil, 'type' => 'cohort' }],
                  'rollout_percentage' => 100
                }
              ]
            }
          },
          {
            'id' => 2,
            'name' => 'Beta Feature',
            'key' => 'beta-feature2',
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [
                    {
                      'key' => 'region',
                      'operator' => 'exact',
                      'value' => ['USA'],
                      'type' => 'person'
                    }
                  ],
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
        .to_return(status: 200, body: { 'featureFlags' => { 'beta-feature' => 'alakazam',
                                                            'beta-feature2' => 'alakazam2' } }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      # beta-feature fallbacks to server because property type is unknown
      expect(c.get_feature_flag('beta-feature', 'some-distinct-id')).to eq('alakazam')
      assert_requested :post, flags_endpoint, times: 1
      WebMock.reset_executed_requests!

      # beta-feature2 fallbacks to server because region property not given with call
      expect(c.get_feature_flag('beta-feature2', 'some-distinct-id')).to eq('alakazam2')
      assert_requested :post, flags_endpoint, times: 1
      WebMock.reset_executed_requests!
    end

    it 'dont fall back to server when local evaluation is set' do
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
                  'properties' => [{ 'key' => 'id', 'value' => 98, 'operator' => nil, 'type' => 'cohort' }],
                  'rollout_percentage' => 100
                }
              ]
            }
          },
          {
            'id' => 2,
            'name' => 'Beta Feature',
            'key' => 'beta-feature2',
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [
                    {
                      'key' => 'region',
                      'operator' => 'exact',
                      'value' => ['USA'],
                      'type' => 'person'
                    }
                  ],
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
        .to_return(status: 200, body: { 'featureFlags' => { 'beta-feature' => 'alakazam',
                                                            'beta-feature2' => 'alakazam2' } }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      # beta-feature should fallback to server because property type is unknown
      # but doesn't because only_evaluate_locally is true
      expect(c.get_feature_flag('beta-feature', 'some-distinct-id', only_evaluate_locally: true)).to be(nil)
      expect(c.is_feature_enabled('beta-feature', 'some-distinct-id', only_evaluate_locally: true)).to be(nil)
      assert_not_requested :post, flags_endpoint

      # beta-feature2 should fallback to server because region property not given with call
      # but doesn't because only_evaluate_locally is true
      expect(c.get_feature_flag('beta-feature2', 'some-distinct-id', only_evaluate_locally: true)).to be(nil)
      expect(c.is_feature_enabled('beta-feature2', 'some-distinct-id', only_evaluate_locally: true)).to be(nil)
      assert_not_requested :post, flags_endpoint
    end

    it "doesn't return undefined when flag is evaluated successfully" do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'beta-feature',
            'is_simple_flag' => true,
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [],
                  'rollout_percentage' => 0
                }
              ]
            }
          },
          {
            'id' => 2,
            'name' => 'Beta Feature2',
            'key' => 'beta-feature2',
            'is_simple_flag' => false,
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [{ 'key' => 'region', 'value' => 'US', 'operator' => 'exact',
                                     'type' => 'person' }],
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
        .to_return(status: 200, body: { 'featureFlags' => {} }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      # beta-feature resolves to False, so no matter the default, stays False
      expect(c.get_feature_flag('beta-feature', 'some-distinct-id')).to be(false)
      expect(c.is_feature_enabled('beta-feature', 'some-distinct-id')).to be(false)
      assert_not_requested :post, flags_endpoint

      # beta-feature2 falls back to server, and whatever server returns is the value
      expect(c.get_feature_flag('beta-feature2', 'some-distinct-id')).to be(false)
      expect(c.is_feature_enabled('beta-feature2', 'some-distinct-id')).to be(false)
      assert_requested :post, flags_endpoint, times: 2
      WebMock.reset_executed_requests!
    end

    it 'returns undefined when `/flags` errors out' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'beta-feature',
            'is_simple_flag' => true,
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [],
                  'rollout_percentage' => 0
                }
              ]
            }
          },
          {
            'id' => 2,
            'name' => 'Beta Feature2',
            'key' => 'beta-feature2',
            'is_simple_flag' => false,
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [{ 'key' => 'region', 'value' => 'US', 'operator' => 'exact',
                                     'type' => 'person' }],
                  'rollout_percentage' => 100
                }
              ]
            }
          }
        ]
      }
      # We don't go to `/flags` if local eval is enabled and the flag is not in list of all flag definitions
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: api_feature_flag_res.to_json)

      stub_request(:post, flags_endpoint)
        .to_return(status: 400, body: { 'error' => 'went wrong!' }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      # beta-feature2 falls back to server, which on error returns default
      expect(c.get_feature_flag('beta-feature2', 'some-distinct-id')).to be(nil)
      expect(c.is_feature_enabled('beta-feature2', 'some-distinct-id')).to be(nil)
      assert_requested :post, flags_endpoint, times: 2
      WebMock.reset_executed_requests!
    end

    it 'returns undefined when `/flags` or `/local_evaluation` times out' do
      # TRICKY: Pretty hard to simulate a timeout using sleep with WebMock, so we'll just raise an error
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_raise(Net::ReadTimeout)

      stub_request(:post, flags_endpoint)
        .to_raise(Net::ReadTimeout)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)
      # Transient timeouts are retried, so each `/flags` call makes one extra
      # request. Avoid real backoff sleeps in the test.
      allow_any_instance_of(PostHog::FeatureFlagsPoller).to receive(:sleep)

      # beta-feature falls back to `/flags`, which on error (after a retry) returns default
      expect(c.get_feature_flag('beta-feature', 'some-distinct-id')).to be(nil)
      assert_requested :post, flags_endpoint, times: 2
      WebMock.reset_executed_requests!

      # beta-feature2 falls back to `/flags`, which on error (after a retry) returns default
      expect(c.get_feature_flag('beta-feature2', 'some-distinct-id')).to be(nil)
      expect(c.is_feature_enabled('beta-feature2', 'some-distinct-id')).to be(nil)
      assert_requested :post, flags_endpoint, times: 4
      WebMock.reset_executed_requests!

      expect(c.get_all_flags('some-distinct-id')).to eq({})
      assert_requested :post, flags_endpoint, times: 2
      WebMock.reset_executed_requests!
    end

    it 'experience continuity flags are not evaluated locally' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'beta-feature',
            'is_simple_flag' => true,
            'active' => true,
            'ensure_experience_continuity' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [],
                  'rollout_percentage' => 0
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
        .to_return(status: 200, body: { 'featureFlags' => { 'beta-feature' => 'flags-fallback-value' } }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      # beta-feature2 falls back to `/flags`, which on error returns default
      expect(c.get_feature_flag('beta-feature', 'some-distinct-id')).to eq('flags-fallback-value')
      assert_requested :post, flags_endpoint, times: 1
    end

    it 'get all flags with fallback' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'beta-feature',
            'is_simple_flag' => false,
            'active' => true,
            'rollout_percentage' => 100,
            'filters' => {
              'groups' => [
                {
                  'properties' => [],
                  'rollout_percentage' => 100
                }
              ]
            }
          },
          {
            'id' => 2,
            'name' => 'Beta Feature',
            'key' => 'disabled-feature',
            'is_simple_flag' => false,
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [],
                  'rollout_percentage' => 0
                }
              ]
            }
          },
          {
            'id' => 3,
            'name' => 'Beta Feature',
            'key' => 'beta-feature2',
            'is_simple_flag' => false,
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [{ 'key' => 'country', 'value' => 'US' }],
                  'rollout_percentage' => 0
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
        .to_return(
          status: 200,
          body: { 'featureFlags' => { 'beta-feature' => 'variant-1', 'beta-feature2' => 'variant-2',
                                      'disabled-feature' => false } }.to_json
        )

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      # beta-feature value overridden by `/flags`
      expect(c.get_all_flags('distinct-id')).to eq({ 'beta-feature' => 'variant-1', 'beta-feature2' => 'variant-2',
                                                     'disabled-feature' => false })
      assert_requested :post, flags_endpoint, times: 1
      WebMock.reset_executed_requests!
    end

    it 'get all flags with fallback but only_locally_evaluated set' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'beta-feature',
            'is_simple_flag' => false,
            'active' => true,
            'rollout_percentage' => 100,
            'filters' => {
              'groups' => [
                {
                  'properties' => [],
                  'rollout_percentage' => 100
                }
              ]
            }
          },
          {
            'id' => 2,
            'name' => 'Beta Feature',
            'key' => 'disabled-feature',
            'is_simple_flag' => false,
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [],
                  'rollout_percentage' => 0
                }
              ]
            }
          },
          {
            'id' => 3,
            'name' => 'Beta Feature',
            'key' => 'beta-feature2',
            'is_simple_flag' => false,
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [{ 'key' => 'country', 'value' => 'US' }],
                  'rollout_percentage' => 0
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
        .to_return(status: 200, body: { 'featureFlags' => { 'beta-feature' => 'variant-1',
                                                            'beta-feature2' => 'variant-2' } }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      # beta-feature2 has no value
      expect(c.get_all_flags('distinct-id',
                             only_evaluate_locally: true)).to eq({ 'beta-feature' => true,
                                                                   'disabled-feature' => false })
      assert_not_requested :post, flags_endpoint
    end

    it 'get all flags with fallback, with no local flags' do
      api_feature_flag_res = {
        'flags' => []
      }
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: api_feature_flag_res.to_json)

      stub_request(:post, flags_endpoint)
        .to_return(status: 200, body: { 'featureFlags' => { 'beta-feature' => 'variant-1',
                                                            'beta-feature2' => 'variant-2' } }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      expect(c.get_all_flags('distinct-id')).to eq({ 'beta-feature' => 'variant-1', 'beta-feature2' => 'variant-2' })
      assert_requested :post, flags_endpoint, times: 1
      WebMock.reset_executed_requests!
    end

    it 'get all flags with no fallback' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'beta-feature',
            'is_simple_flag' => false,
            'active' => true,
            'rollout_percentage' => 100,
            'filters' => {
              'groups' => [
                {
                  'properties' => [],
                  'rollout_percentage' => 100
                }
              ]
            }
          },
          {
            'id' => 2,
            'name' => 'Beta Feature',
            'key' => 'disabled-feature',
            'is_simple_flag' => false,
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [],
                  'rollout_percentage' => 0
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
        .to_return(status: 200, body: { 'featureFlags' => { 'beta-feature' => 'variant-1',
                                                            'beta-feature2' => 'variant-2' } }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      expect(c.get_all_flags('distinct-id')).to eq({ 'beta-feature' => true, 'disabled-feature' => false })
      assert_not_requested :post, flags_endpoint
    end

    it 'computes inactive flags locally as well' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'beta-feature',
            'is_simple_flag' => false,
            'active' => true,
            'rollout_percentage' => 100,
            'filters' => {
              'groups' => [
                {
                  'properties' => [],
                  'rollout_percentage' => 100
                }
              ]
            }
          },
          {
            'id' => 2,
            'name' => 'Beta Feature',
            'key' => 'disabled-feature',
            'is_simple_flag' => false,
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [],
                  'rollout_percentage' => 0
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
        .to_return(status: 200, body: { 'featureFlags' => { 'beta-feature' => 'variant-1',
                                                            'beta-feature2' => 'variant-2' } }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      expect(c.get_all_flags('distinct-id')).to eq({ 'beta-feature' => true, 'disabled-feature' => false })
      assert_not_requested :post, flags_endpoint

      # Now, after a poll interval, flag 1 is inactive, and flag 2 rollout is set to 100%.
      api_feature_flag_res_updated = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'beta-feature',
            'is_simple_flag' => false,
            'active' => false,
            'rollout_percentage' => 100,
            'filters' => {
              'groups' => [
                {
                  'properties' => [],
                  'rollout_percentage' => 100
                }
              ]
            }
          },
          {
            'id' => 2,
            'name' => 'Beta Feature',
            'key' => 'disabled-feature',
            'is_simple_flag' => false,
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [],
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
      ).to_return(status: 200, body: api_feature_flag_res_updated.to_json)

      # force reload to simulate poll interval
      c.reload_feature_flags

      expect(c.get_all_flags('distinct-id')).to eq({ 'beta-feature' => false, 'disabled-feature' => true })
      assert_not_requested :post, flags_endpoint
    end

    it 'gets feature flag with variant overrides' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'beta-feature',
            'is_simple_flag' => false,
            'active' => true,
            'rollout_percentage' => 100,
            'filters' => {
              'groups' => [
                {
                  'properties' => [
                    { 'key' => 'email', 'type' => 'person', 'value' => 'test@posthog.com',
                      'operator' => 'exact' }
                  ],
                  'rollout_percentage' => 100,
                  'variant' => 'second-variant'
                },
                { 'rollout_percentage' => 50, 'variant' => 'first-variant' }
              ],
              'multivariate' => {
                'variants' => [
                  { 'key' => 'first-variant', 'name' => 'First Variant', 'rollout_percentage' => 50 },
                  { 'key' => 'second-variant', 'name' => 'Second Variant', 'rollout_percentage' => 25 },
                  { 'key' => 'third-variant', 'name' => 'Third Variant', 'rollout_percentage' => 25 }
                ]
              }
            }
          }
        ]
      }
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: api_feature_flag_res.to_json)

      stub_request(:post, flags_endpoint)
        .to_return(status: 200, body: { 'featureFlags' => { 'beta-feature' => 'variant-1',
                                                            'beta-feature2' => 'variant-2' } }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      expect(c.get_feature_flag('beta-feature', 'test_id',
                                person_properties: { 'email' => 'test@posthog.com' })).to eq('second-variant')
      expect(c.get_feature_flag('beta-feature', 'example_id')).to eq('first-variant')
      assert_not_requested :post, flags_endpoint
    end

    it 'gets feature flag with clashing variant overrides' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'beta-feature',
            'is_simple_flag' => false,
            'active' => true,
            'rollout_percentage' => 100,
            'filters' => {
              'groups' => [
                {
                  'properties' => [
                    { 'key' => 'email', 'type' => 'person', 'value' => 'test@posthog.com',
                      'operator' => 'exact' }
                  ],
                  'rollout_percentage' => 100,
                  'variant' => 'second-variant'
                },
                # since second-variant comes first in the list, it will be the one that gets picked
                {
                  'properties' => [
                    { 'key' => 'email', 'type' => 'person', 'value' => 'test@posthog.com',
                      'operator' => 'exact' }
                  ],
                  'rollout_percentage' => 100,
                  'variant' => 'first-variant'
                },
                { 'rollout_percentage' => 50, 'variant' => 'first-variant' }
              ],
              'multivariate' => {
                'variants' => [
                  { 'key' => 'first-variant', 'name' => 'First Variant', 'rollout_percentage' => 50 },
                  { 'key' => 'second-variant', 'name' => 'Second Variant', 'rollout_percentage' => 25 },
                  { 'key' => 'third-variant', 'name' => 'Third Variant', 'rollout_percentage' => 25 }
                ]
              }
            }
          }
        ]
      }
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: api_feature_flag_res.to_json)

      stub_request(:post, flags_endpoint)
        .to_return(status: 200, body: { 'featureFlags' => { 'beta-feature' => 'variant-1',
                                                            'beta-feature2' => 'variant-2' } }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      expect(c.get_feature_flag('beta-feature', 'test_id',
                                person_properties: { 'email' => 'test@posthog.com' })).to eq('second-variant')
      expect(c.get_feature_flag('beta-feature', 'example_id',
                                person_properties: { 'email' => 'test@posthog.com' })).to eq('second-variant')
      assert_not_requested :post, flags_endpoint
    end

    it 'gets feature flag with invalid variant overrides' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'beta-feature',
            'is_simple_flag' => false,
            'active' => true,
            'rollout_percentage' => 100,
            'filters' => {
              'groups' => [
                {
                  'properties' => [
                    { 'key' => 'email', 'type' => 'person', 'value' => 'test@posthog.com',
                      'operator' => 'exact' }
                  ],
                  'rollout_percentage' => 100,
                  'variant' => 'second???'
                },
                { 'rollout_percentage' => 50, 'variant' => 'first??' }
              ],
              'multivariate' => {
                'variants' => [
                  { 'key' => 'first-variant', 'name' => 'First Variant', 'rollout_percentage' => 50 },
                  { 'key' => 'second-variant', 'name' => 'Second Variant', 'rollout_percentage' => 25 },
                  { 'key' => 'third-variant', 'name' => 'Third Variant', 'rollout_percentage' => 25 }
                ]
              }
            }
          }
        ]
      }
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: api_feature_flag_res.to_json)

      stub_request(:post, flags_endpoint)
        .to_return(status: 200, body: { 'featureFlags' => { 'beta-feature' => 'variant-1',
                                                            'beta-feature2' => 'variant-2' } }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      expect(c.get_feature_flag('beta-feature', 'test_id',
                                person_properties: { 'email' => 'test@posthog.com' })).to eq('third-variant')
      expect(c.get_feature_flag('beta-feature', 'example_id')).to eq('second-variant')
      assert_not_requested :post, flags_endpoint
    end

    it 'evaluates condition sets in original order' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Order Test',
            'key' => 'order-test',
            'is_simple_flag' => false,
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'rollout_percentage' => 100
                },
                {
                  'properties' => [
                    {
                      'key' => 'email',
                      'type' => 'person',
                      'value' => '@vip.com',
                      'operator' => 'icontains'
                    }
                  ],
                  'variant' => 'vip-variant'
                }
              ],
              'multivariate' => {
                'variants' => [
                  {
                    'key' => 'control',
                    'name' => 'Control',
                    'rollout_percentage' => 100
                  },
                  {
                    'key' => 'vip-variant',
                    'name' => 'VIP Variant',
                    'rollout_percentage' => 0
                  }
                ]
              }
            }
          }
        ]
      }

      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: api_feature_flag_res.to_json)

      stub_request(:post, flags_endpoint).to_return(status: 400)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      # Even for a user with a VIP email, the first condition (with 100% rollout) is evaluated,
      # resulting in the "control" variant, rather than sorting conditions with variant overrides to the top
      result = c.get_feature_flag('order-test', 'user123', person_properties: { 'email' => 'user@vip.com' })
      expect(result).to eq('control')

      assert_not_requested :post, flags_endpoint
    end

    context 'mixed targeting' do
      mixed_flag = {
        'id' => 1,
        'name' => 'Mixed Flag',
        'key' => 'mixed-flag',
        'active' => true,
        'filters' => {
          'aggregation_group_type_index' => nil,
          'groups' => [
            {
              'aggregation_group_type_index' => 0,
              'properties' => [{
                'key' => 'plan', 'operator' => 'exact', 'value' => ['enterprise'],
                'type' => 'group', 'group_type_index' => 0
              }],
              'rollout_percentage' => 100
            },
            {
              'aggregation_group_type_index' => nil,
              'properties' => [{
                'key' => 'email', 'operator' => 'exact', 'value' => ['test@example.com'],
                'type' => 'person'
              }],
              'rollout_percentage' => 100
            }
          ]
        }
      }
      mixed_flag_response = { 'flags' => [mixed_flag], 'group_type_mapping' => { '0' => 'company' } }

      only_group_flag = {
        'id' => 2,
        'name' => 'Only Group Flag',
        'key' => 'only-group-flag',
        'active' => true,
        'filters' => {
          'aggregation_group_type_index' => nil,
          'groups' => [
            {
              'aggregation_group_type_index' => 0,
              'properties' => [{
                'key' => 'plan', 'operator' => 'exact', 'value' => ['enterprise'],
                'type' => 'group', 'group_type_index' => 0
              }],
              'rollout_percentage' => 100
            }
          ]
        }
      }
      only_group_response = { 'flags' => [only_group_flag], 'group_type_mapping' => { '0' => 'company' } }

      [
        { name: 'person condition matches when no groups passed',
          flag_key: 'mixed-flag', response: mixed_flag_response,
          opts: { person_properties: { 'email' => 'test@example.com' } },
          expected: true },
        { name: 'group condition matches when group props match',
          flag_key: 'mixed-flag', response: mixed_flag_response,
          opts: { groups: { 'company' => 'acme' },
                  group_properties: { 'company' => { 'plan' => 'enterprise' } },
                  person_properties: { 'email' => 'nope@example.com' } },
          expected: true },
        { name: 'no match when both person and group fail',
          flag_key: 'mixed-flag', response: mixed_flag_response,
          opts: { groups: { 'company' => 'acme' },
                  group_properties: { 'company' => { 'plan' => 'free' } },
                  person_properties: { 'email' => 'nope@example.com' } },
          expected: false },
        { name: 'only group conditions, no groups passed: returns false without /flags fallback',
          flag_key: 'only-group-flag', response: only_group_response,
          opts: {},
          expected: false }
      ].each do |tc|
        it tc[:name] do
          stub_request(
            :get,
            'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
          ).to_return(status: 200, body: tc[:response].to_json)
          # Server fallback would return a different value if we ever reach it.
          stub_request(:post, flags_endpoint)
            .to_return(status: 200, body: { 'featureFlags' => { tc[:flag_key] => 'server-fallback' } }.to_json)

          c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

          expect(c.get_feature_flag(tc[:flag_key], 'test-distinct-id', **tc[:opts])).to eq(tc[:expected])
          assert_not_requested :post, flags_endpoint
        end
      end

      it 'rollout uses group bucketing for group conditions and resolves locally' do
        rollout_flag = {
          'id' => 3,
          'name' => 'Rollout Flag',
          'key' => 'rollout-flag',
          'active' => true,
          'filters' => {
            'aggregation_group_type_index' => nil,
            'groups' => [
              {
                'aggregation_group_type_index' => 0,
                'properties' => [],
                'rollout_percentage' => 50
              }
            ]
          }
        }
        response = { 'flags' => [rollout_flag], 'group_type_mapping' => { '0' => 'company' } }

        stub_request(
          :get,
          'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
        ).to_return(status: 200, body: response.to_json)
        stub_request(:post, flags_endpoint).to_return(status: 400)

        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

        poller = c.instance_variable_get(:@feature_flags_poller)
        allow(poller).to receive(:_hash).and_call_original
        allow(poller).to receive(:_hash).with('rollout-flag', 'acme').and_return(0.25)
        allow(poller).to receive(:_hash).with('rollout-flag', 'other').and_return(0.75)
        allow(poller).to receive(:_hash).with('rollout-flag', 'any-distinct-id').and_return(0.75)

        expect(c.get_feature_flag(
                 'rollout-flag', 'any-distinct-id',
                 groups: { 'company' => 'acme' },
                 group_properties: { 'company' => {} }
               )).to eq(true)
        expect(c.get_feature_flag(
                 'rollout-flag', 'any-distinct-id',
                 groups: { 'company' => 'other' },
                 group_properties: { 'company' => {} }
               )).to eq(false)
        assert_not_requested :post, flags_endpoint
      end
    end
  end

  describe 'property matching' do
    it 'with operator exact' do
      property_a = { 'key' => 'key', 'value' => 'value' }

      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'value' })).to be true

      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'value2' })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '' })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => nil })).to be false

      expect do
        FeatureFlagsPoller.match_property(property_a, { 'key2' => 'value' })
      end.to raise_error(InconclusiveMatchError)
      expect { FeatureFlagsPoller.match_property(property_a, {}) }.to raise_error(InconclusiveMatchError)

      property_b = { 'key' => 'key', 'value' => 'value', 'operator' => 'exact' }

      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => 'value' })).to be true
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => 'value2' })).to be false

      property_c = { 'key' => 'key', 'value' => %w[value1 value2 value3], 'operator' => 'exact' }
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'value1' })).to be true
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'value2' })).to be true
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'value3' })).to be true

      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'value4' })).to be false

      expect do
        FeatureFlagsPoller.match_property(property_c, { 'key2' => 'value' })
      end.to raise_error(InconclusiveMatchError)
    end

    it 'with operator is_not' do
      property_a = { 'key' => 'key', 'value' => 'value', 'operator' => 'is_not' }

      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'value' })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'value2' })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '' })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => nil })).to be true

      expect do
        FeatureFlagsPoller.match_property(property_a, { 'key2' => 'value' })
      end.to raise_error(InconclusiveMatchError)
      expect { FeatureFlagsPoller.match_property(property_a, {}) }.to raise_error(InconclusiveMatchError)

      property_c = { 'key' => 'key', 'value' => %w[value1 value2 value3], 'operator' => 'is_not' }
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'value1' })).to be false
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'value2' })).to be false
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'value3' })).to be false

      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'value4' })).to be true
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'value5' })).to be true
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => '' })).to be true
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => nil })).to be true

      expect do
        FeatureFlagsPoller.match_property(property_c, { 'key2' => 'value' })
      end.to raise_error(InconclusiveMatchError)
    end

    it 'with operator is_set' do
      property_a = { 'key' => 'key', 'value' => 'is_set', 'operator' => 'is_set' }

      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'value' })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'value2' })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => nil })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => false })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 0 })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '' })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => [] })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => {} })).to be true

      expect do
        FeatureFlagsPoller.match_property(property_a, { 'key2' => 'value' })
      end.to raise_error(InconclusiveMatchError)
      expect { FeatureFlagsPoller.match_property(property_a, {}) }.to raise_error(InconclusiveMatchError)
    end

    it 'with operator is_not_set' do
      property_a = { 'key' => 'key', 'value' => 'is_not_set', 'operator' => 'is_not_set' }

      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => nil })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => false })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 0 })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '' })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => [] })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => {} })).to be false

      expect { FeatureFlagsPoller.match_property(property_a, {}) }.to raise_error(InconclusiveMatchError)
    end

    it 'with operator icontains' do
      property_a = { 'key' => 'key', 'value' => 'vaLuE', 'operator' => 'icontains' }

      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'value' })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'value2' })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'vaLue3' })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '343tfvalUe5' })).to be true

      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '' })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => nil })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 1234 })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '1234' })).to be false

      expect do
        FeatureFlagsPoller.match_property(property_a, { 'key2' => 'value' })
      end.to raise_error(InconclusiveMatchError)
      expect { FeatureFlagsPoller.match_property(property_a, {}) }.to raise_error(InconclusiveMatchError)

      property_b = { 'key' => 'key', 'value' => '3', 'operator' => 'icontains' }

      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => '3' })).to be true
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => 323 })).to be true
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => 'val3' })).to be true

      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => 'three' })).to be false

      # Case folding is ASCII-only, mirroring the flags service: non-ASCII
      # characters do not match across case.
      property_c = { 'key' => 'key', 'value' => 'ä', 'operator' => 'icontains' }

      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'BÄC' })).to be false
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'bäc' })).to be true
    end

    it 'with operator starts_with' do
      property_a = { 'key' => 'key', 'value' => 'Val', 'operator' => 'starts_with' }

      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'value' })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'VALUE' })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'vaLue4' })).to be true

      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'prevalue' })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'Alakazam' })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '' })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => nil })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 123 })).to be false

      expect do
        FeatureFlagsPoller.match_property(property_a, { 'key2' => 'value' })
      end.to raise_error(InconclusiveMatchError)
      expect { FeatureFlagsPoller.match_property(property_a, {}) }.to raise_error(InconclusiveMatchError)

      property_b = { 'key' => 'key', 'value' => '3', 'operator' => 'starts_with' }

      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => '3' })).to be true
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => 323 })).to be true

      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => 123 })).to be false
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => 'val3' })).to be false

      # Case folding is ASCII-only, mirroring the flags service: non-ASCII
      # characters do not match across case.
      property_unicode = { 'key' => 'key', 'value' => 'ä', 'operator' => 'starts_with' }

      expect(FeatureFlagsPoller.match_property(property_unicode, { 'key' => 'ÄBC' })).to be false
      expect(FeatureFlagsPoller.match_property(property_unicode, { 'key' => 'äbc' })).to be true

      property_c = { 'key' => 'key', 'value' => 'Val', 'operator' => 'not_starts_with' }

      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'value' })).to be false
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'VALUE' })).to be false

      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'prevalue' })).to be true
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'Alakazam' })).to be true
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => nil })).to be true

      property_not_unicode = { 'key' => 'key', 'value' => 'ä', 'operator' => 'not_starts_with' }

      expect(FeatureFlagsPoller.match_property(property_not_unicode, { 'key' => 'ÄBC' })).to be true
      expect(FeatureFlagsPoller.match_property(property_not_unicode, { 'key' => 'äbc' })).to be false

      expect do
        FeatureFlagsPoller.match_property(property_c, { 'key2' => 'value' })
      end.to raise_error(InconclusiveMatchError)
      expect { FeatureFlagsPoller.match_property(property_c, {}) }.to raise_error(InconclusiveMatchError)
    end

    it 'with operator ends_with' do
      property_a = { 'key' => 'key', 'value' => 'lUe', 'operator' => 'ends_with' }

      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'value' })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'VALUE' })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '343tfvalue' })).to be true

      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'value2' })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'Alakazam' })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '' })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => nil })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 123 })).to be false

      expect do
        FeatureFlagsPoller.match_property(property_a, { 'key2' => 'value' })
      end.to raise_error(InconclusiveMatchError)
      expect { FeatureFlagsPoller.match_property(property_a, {}) }.to raise_error(InconclusiveMatchError)

      property_b = { 'key' => 'key', 'value' => '3', 'operator' => 'ends_with' }

      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => '3' })).to be true
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => 323 })).to be true
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => 13 })).to be true

      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => 321 })).to be false
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => '3val' })).to be false

      # Case folding is ASCII-only, mirroring the flags service: non-ASCII
      # characters do not match across case.
      property_unicode = { 'key' => 'key', 'value' => 'é', 'operator' => 'ends_with' }

      expect(FeatureFlagsPoller.match_property(property_unicode, { 'key' => 'CAFÉ' })).to be false
      expect(FeatureFlagsPoller.match_property(property_unicode, { 'key' => 'café' })).to be true

      property_c = { 'key' => 'key', 'value' => 'lUe', 'operator' => 'not_ends_with' }

      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'value' })).to be false
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'VALUE' })).to be false

      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'value2' })).to be true
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'Alakazam' })).to be true
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => nil })).to be true

      property_not_unicode = { 'key' => 'key', 'value' => 'é', 'operator' => 'not_ends_with' }

      expect(FeatureFlagsPoller.match_property(property_not_unicode, { 'key' => 'CAFÉ' })).to be true
      expect(FeatureFlagsPoller.match_property(property_not_unicode, { 'key' => 'café' })).to be false

      expect do
        FeatureFlagsPoller.match_property(property_c, { 'key2' => 'value' })
      end.to raise_error(InconclusiveMatchError)
      expect { FeatureFlagsPoller.match_property(property_c, {}) }.to raise_error(InconclusiveMatchError)
    end

    it 'with operator regex' do
      property_a = { 'key' => 'key', 'value' => '\.com$', 'operator' => 'regex' }

      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'value.com' })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'value2.com' })).to be true

      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'valuecom' })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'value\com' })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '.com343tfvalue5' })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => nil })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '' })).to be false

      expect do
        FeatureFlagsPoller.match_property(property_a, { 'key2' => 'value' })
      end.to raise_error(InconclusiveMatchError)
      expect { FeatureFlagsPoller.match_property(property_a, {}) }.to raise_error(InconclusiveMatchError)

      property_b = { 'key' => 'key', 'value' => '3', 'operator' => 'regex' }

      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => '3' })).to be true
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => 323 })).to be true
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => 'val3' })).to be true

      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => 'three' })).to be false

      # invalid regex
      property_c = { 'key' => 'key', 'value' => '?*', 'operator' => 'regex' }
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'value.com' })).to be false
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'value2' })).to be false

      # non string value
      property_d = { 'key' => 'key', 'value' => 4, 'operator' => 'regex' }
      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => '4' })).to be true
      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => 4 })).to be true

      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => 'value' })).to be false

      # non string value - not_regex
      property_d = { 'key' => 'key', 'value' => 4, 'operator' => 'not_regex' }
      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => '4' })).to be false
      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => 4 })).to be false

      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => 'value' })).to be true
    end

    it 'with math operators' do
      property_a = { 'key' => 'key', 'value' => 1, 'operator' => 'gt' }

      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 2 })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 3 })).to be true

      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 0 })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => -1 })).to be false
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '23' })).to be true

      property_b = { 'key' => 'key', 'value' => 1, 'operator' => 'lt' }
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => 0 })).to be true
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => -1 })).to be true
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => -3 })).to be true

      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => '3' })).to be false
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => '1' })).to be false
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => 1 })).to be false

      property_c = { 'key' => 'key', 'value' => 1, 'operator' => 'gte' }
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 2 })).to be true
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 1 })).to be true

      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 0 })).to be false
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => -1 })).to be false
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => -3 })).to be false
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => '3' })).to be true

      property_d = { 'key' => 'key', 'value' => '43', 'operator' => 'lte' }
      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => '43' })).to be true
      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => '42' })).to be true

      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => '44' })).to be false
      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => 44 })).to be false
      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => 42 })).to be true

      property_e = { 'key' => 'key', 'value' => '30', 'operator' => 'lt' }
      expect(FeatureFlagsPoller.match_property(property_e, { 'key' => '29' })).to be true

      expect(FeatureFlagsPoller.match_property(property_e, { 'key' => '100' })).to be false
      expect(FeatureFlagsPoller.match_property(property_e, { 'key' => 100 })).to be false

      property_f = { 'key' => 'key', 'value' => '123aloha', 'operator' => 'gt' }
      ['123', 122, 129].each do |actual|
        expect do
          FeatureFlagsPoller.match_property(property_f, { 'key' => actual })
        end.to raise_error(InconclusiveMatchError)
      end
    end

    describe 'numeric ordering' do
      [
        ['gt', 2, '10', true],
        ['lt', 30, '100', false],
        ['gte', '5', '10', true],
        ['lte', '5', '10', false]
      ].each do |operator, filter, actual, expected|
        it "compares #{actual.inspect} #{operator} #{filter.inspect} numerically" do
          property = { key: 'key', value: filter, operator: operator }
          expect(FeatureFlagsPoller.match_property(property, { key: actual })).to be(expected)
        end
      end

      {
        'gt' => [false, false, true],
        'gte' => [false, true, true],
        'lt' => [true, false, false],
        'lte' => [true, true, false]
      }.each do |operator, expected_results|
        [5, 5.0, '5'].each do |filter|
          [2, 5, 10, 2.0, 5.0, 10.0, '2', '5', '10',
           BigDecimal('2'), BigDecimal('5'), BigDecimal('10')].each_with_index do |actual, index|
            it "compares #{actual.inspect} #{operator} #{filter.inspect} numerically" do
              property = { key: 'key', value: filter, operator: operator }
              expect(FeatureFlagsPoller.match_property(property, { key: actual })).to be(expected_results[index % 3])
            end
          end
        end
      end

      [
        ['+10', 10], ['-10', -10], ['10.', 10], ['.5', 0.5], ['-.5', -0.5],
        ['+1.25e+2', 125], ['-1.25E-2', -0.0125], ['0010', 10], ['-0', 0],
        ['1e-400', 0], ['9007199254740993', 9_007_199_254_740_992],
        [9_007_199_254_740_993, 9_007_199_254_740_992]
      ].each do |string, number|
        it "converts #{string.inspect} on either side to finite binary64" do
          %w[gt gte lt lte].each do |operator|
            [[string, number], [number, string]].each do |actual, filter|
              property = { key: 'key', value: filter, operator: operator }
              expected = %w[gte lte].include?(operator)
              expect(FeatureFlagsPoller.match_property(property, { key: actual })).to be(expected)
            end
          end
        end
      end

      [
        [BigDecimal('10.5'), 10.5], [BigDecimal('-0.5'), -0.5],
        [BigDecimal('9007199254740993'), 9_007_199_254_740_992],
        [BigDecimal('1e-400'), 0], [BigDecimal('-1e-400'), 0]
      ].each do |actual, filter|
        it "converts BigDecimal #{actual.inspect} properties to finite binary64" do
          %w[gt gte lt lte].each do |operator|
            property = { key: 'key', value: filter, operator: operator }
            expected = %w[gte lte].include?(operator)
            expect(FeatureFlagsPoller.match_property(property, { key: actual })).to be(expected)
          end
        end
      end

      [
        '', ' 10', '10 ', "10\n", "\n10", "10\r\n", '10px', '1_0', '0x10', '1,5',
        '.', '+', '1e', 'NaN', 'Infinity', '-Infinity', '1e309', '１０',
        nil, true, false, [], [10], {}, Float::NAN, Float::INFINITY, -Float::INFINITY, 10**400,
        BigDecimal('NaN'), BigDecimal('Infinity'), BigDecimal('-Infinity'), BigDecimal('1e400')
      ].each do |invalid|
        it "rejects #{invalid.inspect} as a property and treats it as inconclusive as a filter" do
          %w[gt gte lt lte].each do |operator|
            [5, '5'].each do |valid|
              property = { key: 'key', value: valid, operator: operator }
              expect(FeatureFlagsPoller.match_property(property, { key: invalid })).to be(false)

              property = { key: 'key', value: invalid, operator: operator }
              [valid, nil].each do |actual|
                expect do
                  FeatureFlagsPoller.match_property(property, { key: actual })
                end.to raise_error(InconclusiveMatchError)
              end
            end
          end
        end
      end

      it 'preserves inconclusive matching for missing properties' do
        %w[gt gte lt lte].each do |operator|
          expect do
            FeatureFlagsPoller.match_property({ key: 'key', value: '5', operator: operator }, {})
          end.to raise_error(InconclusiveMatchError)
        end
      end
    end

    it 'with date operators' do
      # is date before
      property_a = { 'key' => 'key', 'value' => '2022-05-01', 'operator' => 'is_date_before' }
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '2022-03-01' })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '2022-04-30' })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => DateTime.new(2022, 4, 30) })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => DateTime.new(2022, 4, 30, 1, 2, 3) })).to be true
      expect(FeatureFlagsPoller.match_property(property_a,
                                               { 'key' => DateTime.new(2022, 4, 30, 1, 2, 3, '+2') })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => DateTime.parse('2022-04-30') })).to be true
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '2022-05-30' })).to be false

      # error handling
      expect { FeatureFlagsPoller.match_property(property_a, { 'key' => 1 }) }.to raise_error(InconclusiveMatchError)
      expect do
        FeatureFlagsPoller.match_property(property_a, { 'key' => 'abcdef' })
      end.to raise_error(InconclusiveMatchError)

      # is date after
      property_b = { 'key' => 'key', 'value' => '2022-05-01', 'operator' => 'is_date_after' }
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => '2022-05-02' })).to be true
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => '2022-05-30' })).to be true
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => DateTime.new(2022, 5, 30) })).to be true
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => DateTime.new(2022, 5, 1, 1, 2, 3) })).to be true
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => DateTime.parse('2022-05-30') })).to be true
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => '2022-04-30' })).to be false

      # invalid flag property
      property_c = { 'key' => 'key', 'value' => 1234, 'operator' => 'is_date_before' }
      expect do
        FeatureFlagsPoller.match_property(property_c, { 'key' => '2022-05-30' })
      end.to raise_error(InconclusiveMatchError)

      # timezone aware property
      property_d = { 'key' => 'key', 'value' => '2022-04-05T12:34:12+01:00', 'operator' => 'is_date_before' }
      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => '2022-05-30' })).to be false
      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => '2022-03-30' })).to be true
      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => '2022-04-05 12:34:11 +01:00' })).to be true
      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => '2022-04-05 12:34:13 +01:00' })).to be false
      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => '2022-04-05 11:34:11 +00:00' })).to be true
      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => '2022-04-05 11:34:13 +00:00' })).to be false
    end

    it 'with relative date operators - is_date_before' do
      Timecop.freeze(Time.gm(2022, 5, 1)) do
        property_a = { 'key' => 'key', 'value' => '-6h', 'operator' => 'is_date_before' }
        expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '2022-03-01' })).to be true
        expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '2022-04-30' })).to be true
        expect(FeatureFlagsPoller.match_property(property_a,
                                                 { 'key' => DateTime.new(2022, 4, 30, 1, 2, 3) })).to be true
        # false because date comparison, instead of datetime, so reduces to same date
        # we converts this to datetime for appropriate comparison anyway
        expect(FeatureFlagsPoller.match_property(property_a,
                                                 { 'key' => DateTime.new(2022, 4, 30, 19, 2, 3) })).to be false

        expect(FeatureFlagsPoller.match_property(property_a,
                                                 { 'key' => DateTime.new(2022, 4, 30, 1, 2, 3, '+2') })).to be true
        expect(FeatureFlagsPoller.match_property(property_a,
                                                 { 'key' => DateTime.new(2022, 4, 30, 20, 2, 3, '+2') })).to be false
        expect(FeatureFlagsPoller.match_property(property_a,
                                                 { 'key' => DateTime.new(2022, 4, 30, 19, 59, 3, '+2') })).to be true
        expect(FeatureFlagsPoller.match_property(property_a, { 'key' => DateTime.parse('2022-04-30') })).to be true
        expect(FeatureFlagsPoller.match_property(property_a, { 'key' => '2022-05-30' })).to be false

        # can't be a number
        expect { FeatureFlagsPoller.match_property(property_a, { 'key' => 1 }) }.to raise_error(InconclusiveMatchError)

        # can't be invalid string
        expect do
          FeatureFlagsPoller.match_property(property_a, { 'key' => 'abcdef' })
        end.to raise_error(InconclusiveMatchError)
      end
    end

    it 'with relative date operators - is_date_after' do
      Timecop.freeze(Time.gm(2022, 5, 1)) do
        property_b = { 'key' => 'key', 'value' => '1h', 'operator' => 'is_date_after' }
        expect(FeatureFlagsPoller.match_property(property_b, { 'key' => '2022-05-02' })).to be true
        expect(FeatureFlagsPoller.match_property(property_b, { 'key' => '2022-05-30' })).to be true
        expect(FeatureFlagsPoller.match_property(property_b, { 'key' => DateTime.new(2022, 5, 30) })).to be true
        expect(FeatureFlagsPoller.match_property(property_b, { 'key' => DateTime.parse('2022-05-30') })).to be true
        expect(FeatureFlagsPoller.match_property(property_b, { 'key' => '2022-04-30' })).to be false

        # can't be invalid string
        expect do
          FeatureFlagsPoller.match_property(property_b, { 'key' => 'abcdef' })
        end.to raise_error(InconclusiveMatchError)
        # invalid flag property
        property_c = { 'key' => 'key', 'value' => 1234, 'operator' => 'is_date_after' }
        expect { FeatureFlagsPoller.match_property(property_c, { 'key' => 1 }) }.to raise_error(InconclusiveMatchError)
        expect do
          FeatureFlagsPoller.match_property(property_c, { 'key' => '2022-05-30' })
        end.to raise_error(InconclusiveMatchError)
      end
    end

    it 'with relative date operators - all possible relative dates' do
      Timecop.freeze(Time.gm(2022, 5, 1)) do
        property_d = { 'key' => 'key', 'value' => '-12d', 'operator' => 'is_date_before' }
        expect(FeatureFlagsPoller.match_property(property_d, { 'key' => '2022-05-30' })).to be false

        expect(FeatureFlagsPoller.match_property(property_d, { 'key' => '2022-03-30' })).to be true
        expect(FeatureFlagsPoller.match_property(property_d, { 'key' => '2022-04-05 12:34:11+01:00' })).to be true
        expect(FeatureFlagsPoller.match_property(property_d, { 'key' => '2022-04-19 01:34:11+02:00' })).to be true
        expect(FeatureFlagsPoller.match_property(property_d, { 'key' => '2022-04-19 02:00:01+02:00' })).to be false

        # Try all possible relative dates
        property_e = { 'key' => 'key', 'value' => '1h', 'operator' => 'is_date_before' }
        expect(FeatureFlagsPoller.match_property(property_e, { 'key' => '2022-05-01 00:00:00' })).to be false
        expect(FeatureFlagsPoller.match_property(property_e, { 'key' => '2022-04-30 22:00:00' })).to be true

        property_f = { 'key' => 'key', 'value' => '1d', 'operator' => 'is_date_before' }
        expect(FeatureFlagsPoller.match_property(property_f, { 'key' => '2022-04-29 23:59:00' })).to be true
        expect(FeatureFlagsPoller.match_property(property_f, { 'key' => '2022-04-30 00:00:01' })).to be false

        property_g = { 'key' => 'key', 'value' => '1w', 'operator' => 'is_date_before' }
        expect(FeatureFlagsPoller.match_property(property_g, { 'key' => '2022-04-23 00:00:00' })).to be true
        expect(FeatureFlagsPoller.match_property(property_g, { 'key' => '2022-04-24 00:00:00' })).to be false
        expect(FeatureFlagsPoller.match_property(property_g, { 'key' => '2022-04-24 00:00:01' })).to be false

        property_h = { 'key' => 'key', 'value' => '1m', 'operator' => 'is_date_before' }
        expect(FeatureFlagsPoller.match_property(property_h, { 'key' => '2022-03-01 00:00:00' })).to be true
        expect(FeatureFlagsPoller.match_property(property_h, { 'key' => '2022-04-05 00:00:00' })).to be false

        property_i = { 'key' => 'key', 'value' => '1y', 'operator' => 'is_date_before' }
        expect(FeatureFlagsPoller.match_property(property_i, { 'key' => '2021-04-28 00:00:00' })).to be true
        expect(FeatureFlagsPoller.match_property(property_i, { 'key' => '2021-05-01 00:00:01' })).to be false

        property_j = { 'key' => 'key', 'value' => '122h', 'operator' => 'is_date_after' }
        expect(FeatureFlagsPoller.match_property(property_j, { 'key' => '2022-05-01 00:00:00' })).to be true
        expect(FeatureFlagsPoller.match_property(property_j, { 'key' => '2022-04-23 01:00:00' })).to be false

        property_k = { 'key' => 'key', 'value' => '-2d', 'operator' => 'is_date_after' }
        expect(FeatureFlagsPoller.match_property(property_k, { 'key' => '2022-05-01 00:00:00' })).to be true
        expect(FeatureFlagsPoller.match_property(property_k, { 'key' => '2022-04-29 00:00:01' })).to be true
        expect(FeatureFlagsPoller.match_property(property_k, { 'key' => '2022-04-29 00:00:00' })).to be false

        property_l = { 'key' => 'key', 'value' => '02w', 'operator' => 'is_date_after' }
        expect(FeatureFlagsPoller.match_property(property_l, { 'key' => '2022-05-01 00:00:00' })).to be true
        expect(FeatureFlagsPoller.match_property(property_l, { 'key' => '2022-04-16 00:00:00' })).to be false

        property_m = { 'key' => 'key', 'value' => '1m', 'operator' => 'is_date_after' }
        expect(FeatureFlagsPoller.match_property(property_m, { 'key' => '2022-04-01 00:00:01' })).to be true
        expect(FeatureFlagsPoller.match_property(property_m, { 'key' => '2022-04-01 00:00:00' })).to be false

        property_n = { 'key' => 'key', 'value' => '1y', 'operator' => 'is_date_after' }
        expect(FeatureFlagsPoller.match_property(property_n, { 'key' => '2022-05-01 00:00:00' })).to be true
        expect(FeatureFlagsPoller.match_property(property_n, { 'key' => '2021-05-01 00:00:01' })).to be true
        expect(FeatureFlagsPoller.match_property(property_n, { 'key' => '2021-05-01 00:00:00' })).to be false
        expect(FeatureFlagsPoller.match_property(property_n, { 'key' => '2021-04-30 00:00:00' })).to be false
        expect(FeatureFlagsPoller.match_property(property_n, { 'key' => '2021-03-01 12:13:00' })).to be false
      end
    end

    it 'with none property value with all operators' do
      property_a = { 'key' => 'key', 'value' => 'nil', 'operator' => 'is_not' }
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => nil })).to be true
      # nil to string here is an empty string, not "nil" so it's true because it doesn't match
      expect(FeatureFlagsPoller.match_property(property_a, { 'key' => 'ni' })).to be true

      property_b = { 'key' => 'key', 'value' => nil, 'operator' => 'is_set' }
      expect(FeatureFlagsPoller.match_property(property_b, { 'key' => nil })).to be true
      expect { FeatureFlagsPoller.match_property(property_b, {}) }.to raise_error(InconclusiveMatchError)

      property_c = { 'key' => 'key', 'value' => 'ni', 'operator' => 'icontains' }
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => nil })).to be false
      expect(FeatureFlagsPoller.match_property(property_c, { 'key' => 'smh' })).to be false

      property_d = { 'key' => 'key', 'value' => 'Ni', 'operator' => 'regex' }
      expect(FeatureFlagsPoller.match_property(property_d, { 'key' => nil })).to be false

      property_d_lower_case = { 'key' => 'key', 'value' => 'ni', 'operator' => 'regex' }
      expect(FeatureFlagsPoller.match_property(property_d_lower_case, { 'key' => nil })).to be false

      property_e = { 'key' => 'key', 'value' => 1, 'operator' => 'gt' }
      expect(FeatureFlagsPoller.match_property(property_e, { 'key' => nil })).to be false

      property_f = { 'key' => 'key', 'value' => 1, 'operator' => 'lt' }
      expect(FeatureFlagsPoller.match_property(property_f, { 'key' => nil })).to be false

      property_g = { 'key' => 'key', 'value' => 'xyz', 'operator' => 'gte' }
      expect do
        FeatureFlagsPoller.match_property(property_g, { 'key' => nil })
      end.to raise_error(InconclusiveMatchError)

      property_j = { 'key' => 'key', 'value' => '2022-05-01', 'operator' => 'is_date_after' }
      expect { FeatureFlagsPoller.match_property(property_j, { 'key' => nil }) }.to raise_error(InconclusiveMatchError)

      property_k = { 'key' => 'key', 'value' => '2022-05-01', 'operator' => 'is_date_before' }
      expect do
        FeatureFlagsPoller.match_property(property_k, { 'key' => 'random' })
      end.to raise_error(InconclusiveMatchError)
    end

    it 'with invalid operator' do
      property_a = { 'key' => 'key', 'value' => '2022-05-01', 'operator' => 'is_unknown' }
      begin
        expect do
          FeatureFlagsPoller.match_property(property_a, { 'key' => 'random' })
        end.to raise_error(InconclusiveMatchError)
        FeatureFlagsPoller.match_property(property_a, { 'key' => 'random' })
      rescue InconclusiveMatchError => e
        expect(e.message).to eq('Unknown operator: is_unknown')
      end
    end

    # Semver operator tests
    it 'with semver_eq operator' do
      property = { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_eq' }
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.3' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.4' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.2' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '2.0.0' })).to be false
    end

    it 'with semver_neq operator' do
      property = { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_neq' }
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.3' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.4' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.2' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '2.0.0' })).to be true
      # Invalid property versions are definitive no-matches even for semver_neq
      expect(FeatureFlagsPoller.match_property(property, { 'version' => 'not-a-version' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => -5 })).to be false
    end

    it 'with semver_gt operator' do
      property = { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_gt' }
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.4' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.3.0' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '2.0.0' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.3' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.2' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '0.9.9' })).to be false

      # Build metadata participates in direct ordering
      build_prop = { 'key' => 'version', 'value' => '1.2.3+build.1', 'operator' => 'semver_gt' }
      expect(FeatureFlagsPoller.match_property(build_prop, { 'version' => '1.2.3+build.2' })).to be true
      expect(FeatureFlagsPoller.match_property(build_prop, { 'version' => '1.2.3' })).to be false
    end

    it 'with semver_gte operator' do
      property = { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_gte' }
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.3' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.4' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.3.0' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '2.0.0' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.2' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '0.9.9' })).to be false
    end

    it 'with semver_lt operator' do
      property = { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_lt' }
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.2' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.1.0' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '0.9.9' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.3' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.4' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '2.0.0' })).to be false
    end

    it 'with semver_lte operator' do
      property = { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_lte' }
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.3' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.2' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.1.0' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '0.9.9' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.4' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '2.0.0' })).to be false
    end

    it 'with semver_tilde operator' do
      # ~1.2.3 means >=1.2.3 <1.3.0
      property = { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_tilde' }
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.3' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.4' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.99' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.2' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.3.0' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.3.1' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '2.0.0' })).to be false

      # Test boundary values
      property2 = { 'key' => 'version', 'value' => '1.0.0', 'operator' => 'semver_tilde' }
      expect(FeatureFlagsPoller.match_property(property2, { 'version' => '1.0.0' })).to be true
      expect(FeatureFlagsPoller.match_property(property2, { 'version' => '1.0.99' })).to be true
      expect(FeatureFlagsPoller.match_property(property2, { 'version' => '1.1.0' })).to be false

      # Major-only tilde pads to ~1.0.0 (>=1.0.0 <1.1.0), matching the flags service
      property3 = { 'key' => 'version', 'value' => '1', 'operator' => 'semver_tilde' }
      expect(FeatureFlagsPoller.match_property(property3, { 'version' => '1.0.0' })).to be true
      expect(FeatureFlagsPoller.match_property(property3, { 'version' => '1.0.9' })).to be true
      expect(FeatureFlagsPoller.match_property(property3, { 'version' => '1.1.0' })).to be false
      expect(FeatureFlagsPoller.match_property(property3, { 'version' => '0.9.9' })).to be false
      expect(FeatureFlagsPoller.match_property(property3, { 'version' => '2.0.0' })).to be false

      # Range matching ignores build metadata and accepts numeric properties
      build_tilde = { 'key' => 'version', 'value' => '1.2.3+build.7', 'operator' => 'semver_tilde' }
      expect(FeatureFlagsPoller.match_property(build_tilde, { 'version' => '1.2.4+other' })).to be true
      numeric_tilde = { 'key' => 'version', 'value' => '1.2.0', 'operator' => 'semver_tilde' }
      expect(FeatureFlagsPoller.match_property(numeric_tilde, { 'version' => 1.2 })).to be true
    end

    it 'with semver_caret operator' do
      # ^1.2.3 means >=1.2.3 <2.0.0 (major > 0)
      property = { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_caret' }
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.3' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.4' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.3.0' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.99.99' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.2' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '2.0.0' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '0.9.9' })).to be false

      # ^0.2.3 means >=0.2.3 <0.3.0 (major == 0, minor > 0)
      property2 = { 'key' => 'version', 'value' => '0.2.3', 'operator' => 'semver_caret' }
      expect(FeatureFlagsPoller.match_property(property2, { 'version' => '0.2.3' })).to be true
      expect(FeatureFlagsPoller.match_property(property2, { 'version' => '0.2.4' })).to be true
      expect(FeatureFlagsPoller.match_property(property2, { 'version' => '0.2.99' })).to be true
      expect(FeatureFlagsPoller.match_property(property2, { 'version' => '0.2.2' })).to be false
      expect(FeatureFlagsPoller.match_property(property2, { 'version' => '0.3.0' })).to be false
      expect(FeatureFlagsPoller.match_property(property2, { 'version' => '1.0.0' })).to be false

      # ^0.0.3 means >=0.0.3 <0.0.4 (major == 0, minor == 0)
      property3 = { 'key' => 'version', 'value' => '0.0.3', 'operator' => 'semver_caret' }
      expect(FeatureFlagsPoller.match_property(property3, { 'version' => '0.0.3' })).to be true
      expect(FeatureFlagsPoller.match_property(property3, { 'version' => '0.0.2' })).to be false
      expect(FeatureFlagsPoller.match_property(property3, { 'version' => '0.0.4' })).to be false
      expect(FeatureFlagsPoller.match_property(property3, { 'version' => '0.1.0' })).to be false

      # ^0 pads to ^0.0.0 (matches 0.0.0 only)
      property4 = { 'key' => 'version', 'value' => '0', 'operator' => 'semver_caret' }
      expect(FeatureFlagsPoller.match_property(property4, { 'version' => '0.0.0' })).to be true
      expect(FeatureFlagsPoller.match_property(property4, { 'version' => '0.0.1' })).to be false
    end

    it 'with semver_wildcard operator' do
      # 1.2.* means >=1.2.0 <1.3.0
      property = { 'key' => 'version', 'value' => '1.2.*', 'operator' => 'semver_wildcard' }
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.0' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.3' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.99' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.1.9' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.3.0' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '2.0.0' })).to be false

      # 1.*, 1.*.*, 1.x, 1.X mean >=1.0.0 <2.0.0
      %w[1.* 1.*.* 1.x 1.X].each do |pattern|
        property2 = { 'key' => 'version', 'value' => pattern, 'operator' => 'semver_wildcard' }
        expect(FeatureFlagsPoller.match_property(property2, { 'version' => '1.0.0' })).to be true
        expect(FeatureFlagsPoller.match_property(property2, { 'version' => '1.2.3' })).to be true
        expect(FeatureFlagsPoller.match_property(property2, { 'version' => '1.99.99' })).to be true
        expect(FeatureFlagsPoller.match_property(property2, { 'version' => '0.9.9' })).to be false
        expect(FeatureFlagsPoller.match_property(property2, { 'version' => '2.0.0' })).to be false
      end

      # Bare wildcard (*, x, X) matches any non-prerelease version
      %w[* x X].each do |pattern|
        any_prop = { 'key' => 'version', 'value' => pattern, 'operator' => 'semver_wildcard' }
        expect(FeatureFlagsPoller.match_property(any_prop, { 'version' => '0.0.0' })).to be true
        expect(FeatureFlagsPoller.match_property(any_prop, { 'version' => '9.8.7' })).to be true
        expect(FeatureFlagsPoller.match_property(any_prop, { 'version' => '1.2.3-beta.1' })).to be false
      end

      # Without a wildcard token, uses caret semantics without padding
      bare_prop = { 'key' => 'version', 'value' => '1.2', 'operator' => 'semver_wildcard' }
      expect(FeatureFlagsPoller.match_property(bare_prop, { 'version' => '1.9.0' })).to be true
      expect(FeatureFlagsPoller.match_property(bare_prop, { 'version' => '1.1.0' })).to be false

      bare_zero = { 'key' => 'version', 'value' => '0', 'operator' => 'semver_wildcard' }
      expect(FeatureFlagsPoller.match_property(bare_zero, { 'version' => '0.5.0' })).to be true
      expect(FeatureFlagsPoller.match_property(bare_zero, { 'version' => '1.0.0' })).to be false

      bare_zero_minor = { 'key' => 'version', 'value' => '0.2', 'operator' => 'semver_wildcard' }
      expect(FeatureFlagsPoller.match_property(bare_zero_minor, { 'version' => '0.2.5' })).to be true
      expect(FeatureFlagsPoller.match_property(bare_zero_minor, { 'version' => '0.3.0' })).to be false

      bare_pre = { 'key' => 'version', 'value' => '1.2.3-beta.1', 'operator' => 'semver_wildcard' }
      expect(FeatureFlagsPoller.match_property(bare_pre, { 'version' => '1.2.3-beta.2' })).to be true
      expect(FeatureFlagsPoller.match_property(bare_pre, { 'version' => '1.3.0' })).to be true
      expect(FeatureFlagsPoller.match_property(bare_pre, { 'version' => '1.3.0-alpha.1' })).to be false
    end

    it 'with semver operators and v-prefix' do
      property = { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_eq' }
      expect(FeatureFlagsPoller.match_property(property, { 'version' => 'v1.2.3' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => 'v 1.2.3' })).to be true
      # Only one leading lowercase v is removed before trimming whitespace
      expect(FeatureFlagsPoller.match_property(property, { 'version' => ' v1.2.3 ' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => 'V1.2.3' })).to be false

      property2 = { 'key' => 'version', 'value' => 'v1.2.3', 'operator' => 'semver_eq' }
      expect(FeatureFlagsPoller.match_property(property2, { 'version' => '1.2.3' })).to be true
      expect(FeatureFlagsPoller.match_property(property2, { 'version' => 'v1.2.3' })).to be true
    end

    it 'with semver operators and pre-release/build metadata precedence' do
      eq_prop = { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_eq' }
      expect(FeatureFlagsPoller.match_property(eq_prop, { 'version' => '1.2.3-alpha' })).to be false
      expect(FeatureFlagsPoller.match_property(eq_prop, { 'version' => '1.2.3+build.7' })).to be false
      expect(FeatureFlagsPoller.match_property(eq_prop, { 'version' => '1.2.3-alpha+build' })).to be false

      gt_pre = { 'key' => 'version', 'value' => '1.2.3-beta.1', 'operator' => 'semver_gt' }
      expect(FeatureFlagsPoller.match_property(gt_pre, { 'version' => '1.2.3' })).to be true
      expect(FeatureFlagsPoller.match_property(gt_pre, { 'version' => '1.2.3-beta.2' })).to be true
      expect(FeatureFlagsPoller.match_property(gt_pre, { 'version' => '1.2.3-beta.10' })).to be true
      expect(FeatureFlagsPoller.match_property(gt_pre, { 'version' => '1.2.3-alpha.9' })).to be false

      # Range prerelease admission: prerelease matches only when range names a prerelease
      # with the same major.minor.patch tuple
      expect(FeatureFlagsPoller.match_property(
               { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_tilde' },
               { 'version' => '1.2.4-beta.1' }
             )).to be false
      expect(FeatureFlagsPoller.match_property(
               { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_caret' },
               { 'version' => '1.3.0-beta.1' }
             )).to be false
      expect(FeatureFlagsPoller.match_property(
               { 'key' => 'version', 'value' => '1.2.*', 'operator' => 'semver_wildcard' },
               { 'version' => '1.2.4-beta.1' }
             )).to be false
      expect(FeatureFlagsPoller.match_property(
               { 'key' => 'version', 'value' => '1.2.3-beta.1', 'operator' => 'semver_tilde' },
               { 'version' => '1.2.3-beta.2' }
             )).to be true
      expect(FeatureFlagsPoller.match_property(
               { 'key' => 'version', 'value' => '1.2.3-beta.1', 'operator' => 'semver_tilde' },
               { 'version' => '1.2.4-beta.1' }
             )).to be false
      expect(FeatureFlagsPoller.match_property(
               { 'key' => 'version', 'value' => '1.2.3-beta.1', 'operator' => 'semver_caret' },
               { 'version' => '1.2.3-beta.2' }
             )).to be true
      expect(FeatureFlagsPoller.match_property(
               { 'key' => 'version', 'value' => '0.2.3-alpha.1', 'operator' => 'semver_caret' },
               { 'version' => '0.2.3-alpha.2' }
             )).to be true
      expect(FeatureFlagsPoller.match_property(
               { 'key' => 'version', 'value' => '0.0.3-alpha.1', 'operator' => 'semver_caret' },
               { 'version' => '0.0.3-alpha.2' }
             )).to be true

      # Build metadata total ordering (numeric before non-numeric, tie-broken by length)
      ordered_builds = %w[1.0.0 1.0.0+0 1.0.0+00 1.0.0+1 1.0.0+01 1.0.0+2 1.0.0+10 1.0.0+a]
      ordered_builds.each_cons(2) do |lower, higher|
        gt_build = { 'key' => 'version', 'value' => lower, 'operator' => 'semver_gt' }
        expect(FeatureFlagsPoller.match_property(gt_build, { 'version' => higher })).to be true
      end
      expect(FeatureFlagsPoller.match_property(
               { 'key' => 'version', 'value' => '1.2.3+build.7', 'operator' => 'semver_eq' },
               { 'version' => '1.2.3+build.7' }
             )).to be true
    end

    it 'with semver operators and whitespace handling' do
      property = { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_eq' }
      expect(FeatureFlagsPoller.match_property(property, { 'version' => ' 1.2.3 ' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '  1.2.3' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => "\u00A01.2.3\u3000" })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => "\x001.2.3" })).to be false

      property2 = { 'key' => 'version', 'value' => ' 1.2.3 ', 'operator' => 'semver_eq' }
      expect(FeatureFlagsPoller.match_property(property2, { 'version' => '1.2.3' })).to be true
    end

    it 'with semver operators normalizes leading zeros in override values' do
      property = { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_eq' }

      ['01.2.3', '1.02.3', '1.2.03', '001.2.3', '01.02.03', '001.002.003', 'v1.02.03'].each do |version|
        expect(FeatureFlagsPoller.match_property(property, { 'version' => version }))
          .to be(true), "expected #{version.inspect} to normalize to 1.2.3"
      end

      gte_prop = { 'key' => 'version', 'value' => '3.8.0', 'operator' => 'semver_gte' }
      expect(FeatureFlagsPoller.match_property(gte_prop, { 'version' => '3.08' })).to be true
    end

    it 'with semver operators normalizes leading zeros in flag values' do
      gt = { 'key' => 'version', 'value' => '1.07.3', 'operator' => 'semver_gt' }
      expect(FeatureFlagsPoller.match_property(gt, { 'version' => '2.0.0' })).to be true
      expect(FeatureFlagsPoller.match_property(gt, { 'version' => '1.7.0' })).to be false

      caret = { 'key' => 'version', 'value' => '01.2.3', 'operator' => 'semver_caret' }
      expect(FeatureFlagsPoller.match_property(caret, { 'version' => '1.2.3' })).to be true

      tilde = { 'key' => 'version', 'value' => '1.02.3', 'operator' => 'semver_tilde' }
      expect(FeatureFlagsPoller.match_property(tilde, { 'version' => '1.2.3' })).to be true

      wildcard = { 'key' => 'version', 'value' => '01.*', 'operator' => 'semver_wildcard' }
      expect(FeatureFlagsPoller.match_property(wildcard, { 'version' => '1.2.3' })).to be true
    end

    it 'with semver operators accepts literal zero components' do
      eq_zero = { 'key' => 'version', 'value' => '0.1.0', 'operator' => 'semver_eq' }
      expect(FeatureFlagsPoller.match_property(eq_zero, { 'version' => '0.1.0' })).to be true

      eq_zero_zero = { 'key' => 'version', 'value' => '0.0.0', 'operator' => 'semver_eq' }
      expect(FeatureFlagsPoller.match_property(eq_zero_zero, { 'version' => '0.0.0' })).to be true

      eq_major_zero = { 'key' => 'version', 'value' => '1.0.0', 'operator' => 'semver_eq' }
      expect(FeatureFlagsPoller.match_property(eq_major_zero, { 'version' => '1.0.0' })).to be true
    end

    it 'with semver operators and partial or numeric versions' do
      # "1.2" and JSON numeric 1.2 equal "1.2.0"
      property = { 'key' => 'version', 'value' => '1.2.0', 'operator' => 'semver_eq' }
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2' })).to be true
      expect(FeatureFlagsPoller.match_property(property, { 'version' => 1.2 })).to be true

      property2 = { 'key' => 'version', 'value' => '1.2', 'operator' => 'semver_eq' }
      expect(FeatureFlagsPoller.match_property(property2, { 'version' => '1.2.0' })).to be true

      # "1" and integer 1 equal "1.0.0"
      property3 = { 'key' => 'version', 'value' => '1.0.0', 'operator' => 'semver_eq' }
      expect(FeatureFlagsPoller.match_property(property3, { 'version' => '1' })).to be true
      expect(FeatureFlagsPoller.match_property(property3, { 'version' => 1 })).to be true

      property4 = { 'key' => 'version', 'value' => '1', 'operator' => 'semver_eq' }
      expect(FeatureFlagsPoller.match_property(property4, { 'version' => '1.0.0' })).to be true
    end

    it 'with semver operators and Symbol property values' do
      [
        ['semver_eq', '2.0.0', :v2, true],
        ['semver_eq', '1.2.3', :'1.2.3', true],
        ['semver_neq', '1.2.3', :'1.2.5', true],
        ['semver_gt', '1.2.3', :'1.2.5', true],
        ['semver_gte', '2.0.0', :v2, true],
        ['semver_lt', '1.2.5', :'1.2.3', true],
        ['semver_lte', '1.2.3', :'1.2.5', false],
        ['semver_tilde', '1.2.3', :'1.2.5', true],
        ['semver_tilde', '1.2.3', :v2, false],
        ['semver_caret', '1.2.3', :'1.2.5', true],
        ['semver_caret', '2.0.0', :v2, true],
        ['semver_wildcard', '1.2.*', :'1.2.5', true],
        ['semver_wildcard', '2.*', :v2, true]
      ].each do |operator, filter_value, sym_value, expected|
        property = { 'key' => 'version', 'value' => filter_value, 'operator' => operator }
        expect(FeatureFlagsPoller.match_property(property, { 'version' => sym_value })).to be(expected)
        expect(FeatureFlagsPoller.match_property(property, { 'version' => sym_value.name })).to be(expected)
      end

      invalid_symbols = [:'-beta', "1.2.\xFF".b.to_sym]
      %w[semver_eq semver_neq semver_gt semver_tilde semver_caret semver_wildcard].each do |operator|
        filter_value = operator == 'semver_wildcard' ? '1.2.*' : '1.2.3'
        property = { 'key' => 'version', 'value' => filter_value, 'operator' => operator }
        invalid_symbols.each do |bad_symbol|
          expect(FeatureFlagsPoller.match_property(property, { 'version' => bad_symbol })).to be(false)
        end
      end
    end

    it 'with semver operators and custom objects implementing #to_s' do
      custom_version = Struct.new(:text) do
        def to_s
          text
        end
      end

      eq_prop = { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_eq' }
      gte_prop = { 'key' => 'version', 'value' => '1.2.0', 'operator' => 'semver_gte' }

      expect(FeatureFlagsPoller.match_property(eq_prop, { 'version' => Gem::Version.new('1.2.3') })).to be true
      expect(FeatureFlagsPoller.match_property(gte_prop, { 'version' => Gem::Version.new('1.2.3') })).to be true
      expect(FeatureFlagsPoller.match_property(eq_prop, { 'version' => custom_version.new('v1.2.3') })).to be true
      expect(FeatureFlagsPoller.match_property(eq_prop, { 'version' => custom_version.new('-beta') })).to be false
      expect(FeatureFlagsPoller.match_property(eq_prop, { 'version' => custom_version.new("1.2.\xFF".b) })).to be false
      expect(FeatureFlagsPoller.match_property(eq_prop, { 'version' => Object.new })).to be false
      expect(FeatureFlagsPoller.match_property(eq_prop, { 'version' => ['1.2.3'] })).to be false
      expect(FeatureFlagsPoller.match_property(eq_prop, { 'version' => { version: '1.2.3' } })).to be false
      expect(FeatureFlagsPoller.match_property(eq_prop, { 'version' => true })).to be false
    end

    it 'with semver operators rejects 4-part versions' do
      property = { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_eq' }
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.3.4' })).to be false
      expect(FeatureFlagsPoller.match_property(property, { 'version' => '1.2.3.999' })).to be false

      property2 = { 'key' => 'version', 'value' => '1.2.3.4', 'operator' => 'semver_eq' }
      expect do
        FeatureFlagsPoller.match_property(property2, { 'version' => '1.2.3' })
      end.to raise_error(InconclusiveMatchError)
    end

    it 'with semver operators and invalid values' do
      property = { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_eq' }

      # Invalid property versions resolve locally to false (including leading -/+, non-ASCII digits, u64 overflow)
      [
        'not-a-version', '', '.1.2.3', '1.2.', 'abc.def.ghi', '1.2.3-', '1.2.3+', '1.2.3-rc.01',
        -5, '-1', '-beta', '+build', '+', '+-1', 'v-1', 'v+',
        "\u0661\u0662.0.0", "1.2.\uff13", '18446744073709551616.0.0',
        Float::NAN, Float::INFINITY, "-\xFF".b, "\xFF".dup.force_encoding('UTF-8'),
        '1.2.3'.dup.force_encoding(Encoding::UTF_7)
      ].each do |bad|
        expect(FeatureFlagsPoller.match_property(property, { 'version' => bad }))
          .to be(false), "expected #{bad.inspect} to return false"
      end

      # u64::MAX is accepted
      u64_max_prop = { 'key' => 'version', 'value' => '18446744073709551615.0.0', 'operator' => 'semver_eq' }
      expect(FeatureFlagsPoller.match_property(u64_max_prop, { 'version' => '18446744073709551615.0.0' })).to be true

      # Invalid flag condition values stay inconclusive
      ['invalid', '1.2.3-', '1.2.3+', '-1.0.0', '+', "\u0661\u0662.0.0", '18446744073709551616.0.0'].each do |bad|
        invalid_property = { 'key' => 'version', 'value' => bad, 'operator' => 'semver_eq' }
        expect do
          FeatureFlagsPoller.match_property(invalid_property, { 'version' => '1.2.3' })
        end.to raise_error(InconclusiveMatchError)
      end
    end

    it 'with semver operators and missing property key' do
      property = { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_eq' }
      expect do
        FeatureFlagsPoller.match_property(property, { 'other_key' => '1.2.3' })
      end.to raise_error(InconclusiveMatchError)

      expect do
        FeatureFlagsPoller.match_property(property, {})
      end.to raise_error(InconclusiveMatchError)
    end

    it 'with semver operators and null property value' do
      property = { 'key' => 'version', 'value' => '1.2.3', 'operator' => 'semver_eq' }
      expect(FeatureFlagsPoller.match_property(property, { 'version' => nil })).to be false
    end

    it 'with semver_wildcard invalid patterns' do
      ['*.*', '1.*.3', '1x.*', '-1.*', '+'].each do |bad_pattern|
        property = { 'key' => 'version', 'value' => bad_pattern, 'operator' => 'semver_wildcard' }
        expect do
          FeatureFlagsPoller.match_property(property, { 'version' => '1.2.3' })
        end.to raise_error(InconclusiveMatchError)
      end
    end
  end

  describe 'relative date parsing' do
    it 'invalid input' do
      Timecop.freeze(Time.gm(2022, 5, 1)) do
        expect(FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1')).to be_nil
        expect(FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1x')).to be_nil
        expect(FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1.2y')).to be_nil
        expect(FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1z')).to be_nil
        expect(FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1s')).to be_nil
        expect(FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('123344000.134m')).to be_nil
        expect(FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('bazinga')).to be_nil
        expect(FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('000bello')).to be_nil
        expect(FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('000hello')).to be_nil

        expect(FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('000h')).not_to be_nil
        expect(FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1000h')).not_to be_nil
      end
    end

    it 'test overflow' do
      expect(FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1000000h')).to be_nil
      expect(FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('100000000000000000y')).to be_nil
    end

    it 'test hour parsing' do
      Timecop.freeze(Time.gm(2020, 1, 1, 12, 1, 20, 134_000, 0)) do
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1h')
        ).to eq(DateTime.new(2020, 1, 1,
                             11, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('2h')
        ).to eq(DateTime.new(2020, 1, 1,
                             10, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('24h')
        ).to eq(DateTime.new(2019, 12,
                             31, 12, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('30h')
        ).to eq(DateTime.new(2019, 12,
                             31, 6, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('48h')
        ).to eq(DateTime.new(2019, 12,
                             30, 12, 1, 20, Rational(0, 24)))

        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('24h')
        ).to eq(FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1d'))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('48h')
        ).to eq(FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('2d'))
      end
    end

    it 'test day parsing' do
      Timecop.freeze(Time.gm(2020, 1, 1, 12, 1, 20, 134_000, 0)) do
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1d')
        ).to eq(DateTime.new(2019, 12, 31,
                             12, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('2d')
        ).to eq(DateTime.new(2019, 12, 30,
                             12, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('7d')
        ).to eq(DateTime.new(2019, 12, 25,
                             12, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('14d')
        ).to eq(DateTime.new(2019, 12,
                             18, 12, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('30d')
        ).to eq(DateTime.new(2019, 12, 2,
                             12, 1, 20, Rational(0, 24)))

        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('7d')
        ).to eq(FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1w'))
      end
    end

    it 'test week parsing' do
      Timecop.freeze(Time.gm(2020, 1, 1, 12, 1, 20, 134_000, 0)) do
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1w')
        ).to eq(DateTime.new(2019, 12, 25,
                             12, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('2w')
        ).to eq(DateTime.new(2019, 12, 18,
                             12, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('4w')
        ).to eq(DateTime.new(2019, 12, 4,
                             12, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('8w')
        ).to eq(DateTime.new(2019, 11, 6,
                             12, 1, 20, Rational(0, 24)))

        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1m')
        ).to eq(DateTime.new(2019, 12, 1,
                             12, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('4w')
        ).not_to eq(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1m')
        )
      end
    end

    it 'test month parsing' do
      Timecop.freeze(Time.gm(2020, 1, 1, 12, 1, 20, 134_000, 0)) do
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1m')
        ).to eq(DateTime.new(2019, 12, 1,
                             12, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('2m')
        ).to eq(DateTime.new(2019, 11, 1,
                             12, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('4m')
        ).to eq(DateTime.new(2019, 9, 1,
                             12, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('8m')
        ).to eq(DateTime.new(2019, 5, 1,
                             12, 1, 20, Rational(0, 24)))

        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1y')
        ).to eq(DateTime.new(2019, 1, 1,
                             12, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('12m')
        ).to eq(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1y')
        )
      end

      Timecop.freeze(Time.gm(2020, 4, 3, 0, 0, 0, 0, 0)) do
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1m')
        ).to eq(DateTime.new(2020, 3, 3,
                             0, 0, 0, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('2m')
        ).to eq(DateTime.new(2020, 2, 3,
                             0, 0, 0, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('4m')
        ).to eq(DateTime.new(2019, 12, 3,
                             0, 0, 0, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('8m')
        ).to eq(DateTime.new(2019, 8, 3,
                             0, 0, 0, Rational(0, 24)))

        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1y')
        ).to eq(DateTime.new(2019, 4, 3,
                             0, 0, 0, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('12m')
        ).to eq(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1y')
        )
      end
    end

    it 'clamps month and year lookbacks after every step' do
      [
        [[2025, 3, 31], '1m', [2025, 2, 28]],
        [[2025, 5, 31], '1m', [2025, 4, 30]],
        [[2024, 3, 31], '1m', [2024, 2, 29]],
        [[2025, 3, 31], '2m', [2025, 1, 28]],
        [[2025, 3, 31], '13m', [2024, 2, 28]],
        [[2025, 12, 31], '10m', [2025, 2, 28]],
        [[2019, 1, 29], '12m', [2018, 1, 28]],
        [[2019, 1, 29], '1y', [2018, 1, 29]],
        [[2025, 3, 31], '0m', [2025, 3, 31]],
        [[2024, 2, 29], '1y', [2023, 2, 28]],
        [[2024, 2, 29], '4y', [2020, 2, 28]],
        [[2024, 2, 29], '0y', [2024, 2, 29]]
      ].each do |now, value, expected|
        Timecop.freeze(Time.gm(*now, 12, 0, 0)) do
          expect(
            FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching(value)
          ).to eq(DateTime.new(*expected, 12, 0, 0, Rational(0, 24))), "#{value} from #{now.join('-')}"
        end
      end
    end

    it 'test year parsing' do
      Timecop.freeze(Time.gm(2020, 1, 1, 12, 1, 20, 134_000, 0)) do
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('1y')
        ).to eq(DateTime.new(2019, 1, 1,
                             12, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('2y')
        ).to eq(DateTime.new(2018, 1, 1,
                             12, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('4y')
        ).to eq(DateTime.new(2016, 1, 1,
                             12, 1, 20, Rational(0, 24)))
        expect(
          FeatureFlagsPoller.relative_date_parse_for_feature_flag_matching('8y')
        ).to eq(DateTime.new(2012, 1, 1,
                             12, 1, 20, Rational(0, 24)))
      end
    end
  end

  describe 'consistency tests' do
    # These tests are the same across all libraries
    # See https://github.com/PostHog/posthog/blob/master/posthog/test/test_feature_flag.py#L627
    # where this test has directly been copied from.
    # They ensure that the server and library hash calculations are in sync.

    it 'is consistent for simple flags' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => '',
            'key' => 'simple-flag',
            'active' => true,
            'is_simple_flag' => false,
            'filters' => {
              'groups' => [{ 'properties' => [], 'rollout_percentage' => 45 }]
            }
          }
        ]
      }

      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: api_feature_flag_res.to_json)

      # shouldn't call `/flags`
      stub_request(:post, flags_endpoint)
        .to_return(status: 400)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      # This is the order of results we expect from the server
      # TODO: Extract this into a JSON file
      results = [ # rubocop:disable Metrics/CollectionLiteralLength
        false,
        true,
        true,
        false,
        true,
        false,
        false,
        true,
        false,
        true,
        false,
        true,
        true,
        false,
        true,
        false,
        false,
        false,
        true,
        true,
        false,
        true,
        false,
        false,
        true,
        false,
        true,
        true,
        false,
        false,
        false,
        true,
        true,
        true,
        true,
        false,
        false,
        false,
        false,
        false,
        false,
        true,
        true,
        false,
        true,
        true,
        false,
        false,
        false,
        true,
        true,
        false,
        false,
        false,
        false,
        true,
        false,
        true,
        false,
        true,
        false,
        true,
        true,
        false,
        true,
        false,
        true,
        false,
        true,
        true,
        false,
        false,
        true,
        false,
        false,
        true,
        false,
        true,
        false,
        false,
        true,
        false,
        false,
        false,
        true,
        true,
        false,
        true,
        true,
        false,
        true,
        true,
        true,
        true,
        true,
        false,
        true,
        true,
        false,
        false,
        true,
        true,
        true,
        true,
        false,
        false,
        true,
        false,
        true,
        true,
        true,
        false,
        false,
        false,
        false,
        false,
        true,
        false,
        false,
        true,
        true,
        true,
        false,
        false,
        true,
        false,
        true,
        false,
        false,
        true,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        true,
        true,
        false,
        false,
        true,
        false,
        false,
        true,
        true,
        false,
        false,
        true,
        false,
        true,
        false,
        true,
        true,
        true,
        false,
        false,
        false,
        true,
        false,
        false,
        false,
        false,
        true,
        true,
        false,
        true,
        true,
        false,
        true,
        false,
        true,
        true,
        false,
        true,
        false,
        true,
        true,
        true,
        false,
        true,
        false,
        false,
        true,
        true,
        false,
        true,
        false,
        true,
        true,
        false,
        false,
        true,
        true,
        true,
        true,
        false,
        true,
        true,
        false,
        false,
        true,
        false,
        true,
        false,
        false,
        true,
        true,
        false,
        true,
        false,
        true,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        true,
        false,
        true,
        true,
        false,
        false,
        true,
        false,
        true,
        false,
        false,
        false,
        true,
        false,
        true,
        false,
        false,
        false,
        true,
        false,
        false,
        true,
        false,
        true,
        true,
        false,
        false,
        false,
        false,
        true,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        true,
        true,
        false,
        true,
        false,
        true,
        true,
        false,
        true,
        false,
        true,
        false,
        false,
        false,
        true,
        true,
        true,
        true,
        false,
        false,
        false,
        false,
        false,
        true,
        true,
        true,
        false,
        false,
        true,
        true,
        false,
        false,
        false,
        false,
        false,
        true,
        false,
        true,
        true,
        true,
        true,
        false,
        true,
        true,
        true,
        false,
        false,
        true,
        false,
        true,
        false,
        false,
        true,
        true,
        true,
        false,
        true,
        false,
        false,
        false,
        true,
        true,
        false,
        true,
        false,
        true,
        false,
        true,
        true,
        true,
        true,
        true,
        false,
        false,
        true,
        false,
        true,
        false,
        true,
        true,
        true,
        false,
        true,
        false,
        true,
        true,
        false,
        true,
        true,
        true,
        true,
        true,
        false,
        false,
        false,
        false,
        false,
        true,
        false,
        true,
        false,
        false,
        true,
        true,
        false,
        false,
        false,
        true,
        false,
        true,
        true,
        true,
        true,
        false,
        false,
        false,
        false,
        true,
        true,
        false,
        false,
        true,
        true,
        false,
        true,
        true,
        true,
        true,
        false,
        true,
        true,
        true,
        false,
        false,
        true,
        true,
        false,
        false,
        true,
        false,
        false,
        true,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        true,
        true,
        false,
        false,
        true,
        false,
        false,
        true,
        false,
        true,
        false,
        false,
        true,
        false,
        false,
        false,
        false,
        false,
        false,
        true,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        true,
        true,
        true,
        false,
        false,
        false,
        true,
        false,
        true,
        false,
        false,
        false,
        true,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        true,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        true,
        false,
        true,
        false,
        true,
        true,
        true,
        false,
        false,
        false,
        true,
        true,
        true,
        false,
        true,
        false,
        true,
        true,
        false,
        false,
        false,
        true,
        false,
        false,
        false,
        false,
        true,
        false,
        true,
        false,
        true,
        true,
        false,
        true,
        false,
        false,
        false,
        true,
        false,
        false,
        true,
        true,
        false,
        true,
        false,
        false,
        false,
        false,
        false,
        false,
        true,
        true,
        false,
        false,
        true,
        false,
        false,
        true,
        true,
        true,
        false,
        false,
        false,
        true,
        false,
        false,
        false,
        false,
        true,
        false,
        true,
        false,
        false,
        false,
        true,
        false,
        true,
        true,
        false,
        true,
        false,
        true,
        false,
        true,
        false,
        false,
        true,
        false,
        false,
        true,
        false,
        true,
        false,
        true,
        false,
        true,
        false,
        false,
        true,
        true,
        true,
        true,
        false,
        true,
        false,
        false,
        false,
        false,
        false,
        true,
        false,
        false,
        true,
        false,
        false,
        true,
        true,
        false,
        false,
        false,
        false,
        true,
        true,
        true,
        false,
        false,
        true,
        false,
        false,
        true,
        true,
        true,
        true,
        false,
        false,
        false,
        true,
        false,
        false,
        false,
        true,
        false,
        false,
        true,
        true,
        true,
        true,
        false,
        false,
        true,
        true,
        false,
        true,
        false,
        true,
        false,
        false,
        true,
        true,
        false,
        true,
        true,
        true,
        true,
        false,
        false,
        true,
        false,
        false,
        true,
        true,
        false,
        true,
        false,
        true,
        false,
        false,
        true,
        false,
        false,
        false,
        false,
        true,
        true,
        true,
        false,
        true,
        false,
        false,
        true,
        false,
        false,
        true,
        false,
        false,
        false,
        false,
        true,
        false,
        true,
        false,
        true,
        true,
        false,
        false,
        true,
        false,
        true,
        true,
        true,
        false,
        false,
        false,
        false,
        true,
        true,
        false,
        true,
        false,
        false,
        false,
        true,
        false,
        false,
        false,
        false,
        true,
        true,
        true,
        false,
        false,
        false,
        true,
        true,
        true,
        true,
        false,
        true,
        true,
        false,
        true,
        true,
        true,
        false,
        true,
        false,
        false,
        true,
        false,
        true,
        true,
        true,
        true,
        false,
        true,
        false,
        true,
        false,
        true,
        false,
        false,
        true,
        true,
        false,
        false,
        true,
        false,
        true,
        false,
        false,
        false,
        false,
        true,
        false,
        true,
        false,
        false,
        false,
        true,
        true,
        true,
        false,
        false,
        false,
        true,
        false,
        true,
        true,
        false,
        false,
        false,
        false,
        false,
        true,
        false,
        true,
        false,
        false,
        true,
        true,
        false,
        true,
        true,
        true,
        true,
        false,
        false,
        true,
        false,
        false,
        true,
        false,
        true,
        false,
        true,
        true,
        false,
        false,
        false,
        true,
        false,
        true,
        true,
        false,
        false,
        false,
        true,
        false,
        true,
        false,
        true,
        true,
        false,
        true,
        false,
        false,
        true,
        false,
        false,
        false,
        true,
        true,
        true,
        false,
        false,
        false,
        false,
        false,
        true,
        false,
        false,
        true,
        true,
        true,
        true,
        true,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        true,
        true,
        true,
        false,
        false,
        true,
        true,
        false,
        true,
        true,
        false,
        true,
        false,
        true,
        false,
        false,
        false,
        true,
        false,
        false,
        true,
        false,
        false,
        true,
        true,
        true,
        true,
        false,
        false,
        true,
        false,
        true,
        true,
        false,
        false,
        true,
        false,
        false,
        true,
        true,
        false,
        true,
        false,
        false,
        true,
        true,
        true,
        false,
        false,
        false,
        false,
        false,
        true,
        false,
        true,
        false,
        false,
        false,
        false,
        false,
        true,
        true,
        false,
        true,
        true,
        true,
        false,
        false,
        false,
        false,
        true,
        true,
        true,
        true,
        false,
        true,
        true,
        false,
        true,
        false,
        true,
        false,
        true,
        false,
        false,
        false,
        false,
        true,
        true,
        true,
        true,
        false,
        false,
        true,
        false,
        true,
        true,
        false,
        false,
        false,
        false,
        false,
        false,
        true,
        false,
        true,
        false,
        true,
        true,
        false,
        false,
        true,
        true,
        true,
        true,
        false,
        false,
        true,
        false,
        true,
        true,
        false,
        false,
        true,
        true,
        true,
        false,
        true,
        false,
        false,
        true,
        true,
        false,
        false,
        false,
        true,
        false,
        false,
        true,
        false,
        false,
        false,
        true,
        true,
        true,
        true,
        false,
        true,
        false,
        true,
        false,
        true,
        false,
        true,
        false,
        false,
        true,
        false,
        false,
        true,
        false,
        true,
        true
      ]

      1000.times do |i|
        feature_flag_match = c.is_feature_enabled('simple-flag', "distinct_id_#{i}")
        expect(feature_flag_match).to eq results[i]
      end
    end

    it 'is consistent for multivariate flags' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'multivariate-flag',
            'is_simple_flag' => false,
            'active' => true,
            'filters' => {
              'groups' => [{ 'properties' => [], 'rollout_percentage' => 55 }],
              'multivariate' => {
                'variants' => [
                  { 'key' => 'first-variant', 'name' => 'First Variant', 'rollout_percentage' => 50 },
                  { 'key' => 'second-variant', 'name' => 'Second Variant', 'rollout_percentage' => 20 },
                  { 'key' => 'third-variant', 'name' => 'Third Variant', 'rollout_percentage' => 20 },
                  { 'key' => 'fourth-variant', 'name' => 'Fourth Variant', 'rollout_percentage' => 5 },
                  { 'key' => 'fifth-variant', 'name' => 'Fifth Variant', 'rollout_percentage' => 5 }
                ]
              }
            }
          }
        ]
      }

      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: api_feature_flag_res.to_json)

      # shouldn't call `/flags`
      stub_request(:post, flags_endpoint)
        .to_return(status: 400)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      # This is the order of results we expect from the server
      # TODO: Extract this into a JSON file
      results = [ # rubocop:disable Metrics/CollectionLiteralLength
        'second-variant',
        'second-variant',
        'first-variant',
        false,
        false,
        'second-variant',
        'first-variant',
        false,
        false,
        false,
        'first-variant',
        'third-variant',
        false,
        'first-variant',
        'second-variant',
        'first-variant',
        false,
        false,
        'fourth-variant',
        'first-variant',
        false,
        'third-variant',
        false,
        false,
        false,
        'first-variant',
        'first-variant',
        'first-variant',
        'first-variant',
        'first-variant',
        'first-variant',
        'third-variant',
        false,
        'third-variant',
        'second-variant',
        'first-variant',
        false,
        'third-variant',
        false,
        false,
        'first-variant',
        'second-variant',
        false,
        'first-variant',
        'first-variant',
        'second-variant',
        false,
        'first-variant',
        false,
        false,
        'first-variant',
        'first-variant',
        'first-variant',
        'second-variant',
        'first-variant',
        false,
        'second-variant',
        'second-variant',
        'third-variant',
        'second-variant',
        'first-variant',
        false,
        'first-variant',
        'second-variant',
        'fourth-variant',
        false,
        'first-variant',
        'first-variant',
        'first-variant',
        false,
        'first-variant',
        'second-variant',
        false,
        'third-variant',
        false,
        false,
        false,
        false,
        false,
        false,
        'first-variant',
        'fifth-variant',
        false,
        'second-variant',
        'first-variant',
        'second-variant',
        false,
        'third-variant',
        'third-variant',
        false,
        false,
        false,
        false,
        'third-variant',
        false,
        false,
        'first-variant',
        'first-variant',
        false,
        'third-variant',
        'third-variant',
        false,
        'third-variant',
        'second-variant',
        'third-variant',
        false,
        false,
        'second-variant',
        'first-variant',
        false,
        false,
        'first-variant',
        false,
        false,
        false,
        false,
        'first-variant',
        'first-variant',
        'first-variant',
        false,
        false,
        false,
        'first-variant',
        'first-variant',
        false,
        'first-variant',
        'first-variant',
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        'first-variant',
        'first-variant',
        'first-variant',
        'first-variant',
        'second-variant',
        'first-variant',
        'first-variant',
        'first-variant',
        'second-variant',
        false,
        'second-variant',
        'first-variant',
        'second-variant',
        'first-variant',
        false,
        'second-variant',
        'second-variant',
        false,
        'first-variant',
        false,
        false,
        false,
        'third-variant',
        'first-variant',
        false,
        false,
        'first-variant',
        false,
        false,
        false,
        false,
        'first-variant',
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        'first-variant',
        'first-variant',
        'third-variant',
        'first-variant',
        'first-variant',
        false,
        false,
        'first-variant',
        false,
        false,
        'fifth-variant',
        'second-variant',
        false,
        'second-variant',
        false,
        'first-variant',
        'third-variant',
        'first-variant',
        'fifth-variant',
        'third-variant',
        false,
        false,
        'fourth-variant',
        false,
        false,
        false,
        false,
        'third-variant',
        false,
        false,
        'third-variant',
        false,
        'first-variant',
        'second-variant',
        'second-variant',
        'second-variant',
        false,
        'first-variant',
        'third-variant',
        'first-variant',
        'first-variant',
        false,
        false,
        false,
        false,
        false,
        'first-variant',
        'first-variant',
        'first-variant',
        'second-variant',
        false,
        false,
        false,
        'second-variant',
        false,
        false,
        'first-variant',
        false,
        'first-variant',
        false,
        false,
        'first-variant',
        'first-variant',
        'first-variant',
        'first-variant',
        'third-variant',
        'first-variant',
        'third-variant',
        'first-variant',
        'first-variant',
        'second-variant',
        'third-variant',
        'third-variant',
        false,
        'second-variant',
        'first-variant',
        false,
        'second-variant',
        'first-variant',
        false,
        'first-variant',
        false,
        false,
        'first-variant',
        'fifth-variant',
        'first-variant',
        false,
        false,
        false,
        false,
        'first-variant',
        'first-variant',
        'second-variant',
        false,
        'second-variant',
        'third-variant',
        'third-variant',
        false,
        'first-variant',
        'third-variant',
        false,
        false,
        'first-variant',
        false,
        'third-variant',
        'first-variant',
        false,
        'third-variant',
        'first-variant',
        'first-variant',
        false,
        'first-variant',
        'second-variant',
        'second-variant',
        'first-variant',
        false,
        false,
        false,
        'second-variant',
        false,
        false,
        'first-variant',
        'first-variant',
        false,
        'third-variant',
        false,
        'first-variant',
        false,
        'third-variant',
        false,
        'third-variant',
        'second-variant',
        'first-variant',
        false,
        false,
        'first-variant',
        'third-variant',
        'first-variant',
        'second-variant',
        'fifth-variant',
        false,
        false,
        'first-variant',
        false,
        false,
        false,
        'third-variant',
        false,
        'second-variant',
        'first-variant',
        false,
        false,
        false,
        false,
        'third-variant',
        false,
        false,
        'third-variant',
        false,
        false,
        'first-variant',
        'third-variant',
        false,
        false,
        'first-variant',
        false,
        false,
        'fourth-variant',
        'fourth-variant',
        'third-variant',
        'second-variant',
        'first-variant',
        'third-variant',
        'fifth-variant',
        false,
        'first-variant',
        'fifth-variant',
        false,
        'first-variant',
        'first-variant',
        'first-variant',
        false,
        false,
        false,
        'second-variant',
        'fifth-variant',
        'second-variant',
        'first-variant',
        'first-variant',
        'second-variant',
        false,
        false,
        'third-variant',
        false,
        'second-variant',
        'fifth-variant',
        false,
        'third-variant',
        'first-variant',
        false,
        false,
        'fourth-variant',
        false,
        false,
        'second-variant',
        false,
        false,
        'first-variant',
        'fourth-variant',
        'first-variant',
        'second-variant',
        false,
        false,
        false,
        'first-variant',
        'third-variant',
        'third-variant',
        false,
        'first-variant',
        'first-variant',
        'first-variant',
        false,
        'first-variant',
        false,
        'first-variant',
        'third-variant',
        'third-variant',
        false,
        false,
        'first-variant',
        false,
        false,
        'second-variant',
        'second-variant',
        'first-variant',
        'first-variant',
        'first-variant',
        false,
        'fifth-variant',
        'first-variant',
        false,
        false,
        false,
        'second-variant',
        'third-variant',
        'first-variant',
        'fourth-variant',
        'first-variant',
        'third-variant',
        false,
        'first-variant',
        'first-variant',
        false,
        'third-variant',
        'first-variant',
        'first-variant',
        'third-variant',
        false,
        'fourth-variant',
        'fifth-variant',
        'first-variant',
        'first-variant',
        false,
        false,
        false,
        'first-variant',
        'first-variant',
        'first-variant',
        false,
        'first-variant',
        'first-variant',
        'second-variant',
        'first-variant',
        false,
        'first-variant',
        'second-variant',
        'first-variant',
        false,
        'first-variant',
        'second-variant',
        false,
        'first-variant',
        'first-variant',
        false,
        'first-variant',
        false,
        'first-variant',
        false,
        'first-variant',
        false,
        false,
        false,
        'third-variant',
        'third-variant',
        'first-variant',
        false,
        false,
        'second-variant',
        'third-variant',
        'first-variant',
        'first-variant',
        false,
        false,
        false,
        'second-variant',
        'first-variant',
        false,
        'first-variant',
        'third-variant',
        false,
        'first-variant',
        false,
        false,
        false,
        'first-variant',
        'third-variant',
        'third-variant',
        false,
        false,
        false,
        false,
        'third-variant',
        'fourth-variant',
        'fourth-variant',
        'first-variant',
        'second-variant',
        false,
        'first-variant',
        false,
        'second-variant',
        'first-variant',
        'third-variant',
        false,
        'third-variant',
        false,
        'first-variant',
        'first-variant',
        'third-variant',
        false,
        false,
        false,
        'fourth-variant',
        'second-variant',
        'first-variant',
        false,
        false,
        'first-variant',
        'fourth-variant',
        false,
        'first-variant',
        'third-variant',
        'first-variant',
        false,
        false,
        'third-variant',
        false,
        'first-variant',
        false,
        'first-variant',
        'first-variant',
        'third-variant',
        'second-variant',
        'fourth-variant',
        false,
        'first-variant',
        false,
        false,
        false,
        false,
        'second-variant',
        'first-variant',
        'second-variant',
        false,
        'first-variant',
        false,
        'first-variant',
        'first-variant',
        false,
        'first-variant',
        'first-variant',
        'second-variant',
        'third-variant',
        'first-variant',
        'first-variant',
        'first-variant',
        false,
        false,
        false,
        'third-variant',
        false,
        'first-variant',
        'first-variant',
        'first-variant',
        'third-variant',
        'first-variant',
        'first-variant',
        'second-variant',
        'first-variant',
        'fifth-variant',
        'fourth-variant',
        'first-variant',
        'second-variant',
        false,
        'fourth-variant',
        false,
        false,
        false,
        'fourth-variant',
        false,
        false,
        'third-variant',
        false,
        false,
        false,
        'first-variant',
        'third-variant',
        'third-variant',
        'second-variant',
        'first-variant',
        'second-variant',
        'first-variant',
        false,
        'first-variant',
        false,
        false,
        false,
        false,
        false,
        'first-variant',
        'first-variant',
        false,
        'second-variant',
        false,
        false,
        'first-variant',
        false,
        'second-variant',
        'first-variant',
        'first-variant',
        'first-variant',
        'third-variant',
        'second-variant',
        false,
        false,
        'fifth-variant',
        'third-variant',
        false,
        false,
        'first-variant',
        false,
        false,
        false,
        'first-variant',
        'second-variant',
        'third-variant',
        'third-variant',
        false,
        false,
        'first-variant',
        false,
        'third-variant',
        'first-variant',
        false,
        false,
        false,
        false,
        'fourth-variant',
        'first-variant',
        false,
        false,
        false,
        'third-variant',
        false,
        false,
        'second-variant',
        'first-variant',
        false,
        false,
        'second-variant',
        'third-variant',
        'first-variant',
        'first-variant',
        false,
        'first-variant',
        'first-variant',
        false,
        false,
        'second-variant',
        'third-variant',
        'second-variant',
        'third-variant',
        false,
        false,
        'first-variant',
        false,
        false,
        'first-variant',
        false,
        'second-variant',
        false,
        false,
        false,
        false,
        'first-variant',
        false,
        'third-variant',
        false,
        'first-variant',
        false,
        false,
        'second-variant',
        'third-variant',
        'second-variant',
        'fourth-variant',
        'first-variant',
        'first-variant',
        'first-variant',
        false,
        'first-variant',
        false,
        'second-variant',
        false,
        false,
        false,
        false,
        false,
        'first-variant',
        false,
        false,
        false,
        false,
        false,
        'first-variant',
        false,
        'second-variant',
        false,
        false,
        false,
        false,
        'second-variant',
        false,
        'first-variant',
        false,
        'third-variant',
        false,
        false,
        'first-variant',
        'third-variant',
        false,
        'third-variant',
        false,
        false,
        'second-variant',
        false,
        'first-variant',
        'second-variant',
        'first-variant',
        false,
        false,
        false,
        false,
        false,
        'second-variant',
        false,
        false,
        'first-variant',
        'third-variant',
        false,
        'first-variant',
        false,
        false,
        false,
        false,
        false,
        'first-variant',
        'second-variant',
        false,
        false,
        false,
        'first-variant',
        'first-variant',
        'fifth-variant',
        false,
        false,
        false,
        'first-variant',
        false,
        'third-variant',
        false,
        false,
        'second-variant',
        false,
        false,
        false,
        false,
        false,
        'fourth-variant',
        'second-variant',
        'first-variant',
        'second-variant',
        false,
        'second-variant',
        false,
        'second-variant',
        false,
        'first-variant',
        false,
        'first-variant',
        'first-variant',
        false,
        'second-variant',
        false,
        'first-variant',
        false,
        'fifth-variant',
        false,
        'first-variant',
        'first-variant',
        false,
        false,
        false,
        'first-variant',
        false,
        'first-variant',
        'third-variant',
        false,
        false,
        'first-variant',
        'first-variant',
        false,
        false,
        'fifth-variant',
        false,
        false,
        'third-variant',
        false,
        'third-variant',
        'first-variant',
        'first-variant',
        'third-variant',
        'third-variant',
        false,
        'first-variant',
        false,
        false,
        false,
        false,
        false,
        'first-variant',
        false,
        false,
        false,
        false,
        'second-variant',
        'first-variant',
        'second-variant',
        'first-variant',
        false,
        'fifth-variant',
        'first-variant',
        false,
        false,
        'fourth-variant',
        'first-variant',
        'first-variant',
        false,
        false,
        'fourth-variant',
        'first-variant',
        false,
        'second-variant',
        'third-variant',
        'third-variant',
        'first-variant',
        'first-variant',
        false,
        false,
        false,
        'first-variant',
        'first-variant',
        'first-variant',
        false,
        'third-variant',
        'third-variant',
        'third-variant',
        false,
        false,
        'first-variant',
        'first-variant',
        false,
        'second-variant',
        false,
        false,
        'second-variant',
        false,
        'third-variant',
        'first-variant',
        'second-variant',
        'fifth-variant',
        'first-variant',
        'first-variant',
        false,
        'first-variant',
        'fifth-variant',
        false,
        false,
        false,
        'third-variant',
        'first-variant',
        'first-variant',
        'second-variant',
        'fourth-variant',
        'first-variant',
        'second-variant',
        'first-variant',
        false,
        false,
        false,
        'second-variant',
        'third-variant',
        false,
        false,
        'first-variant',
        false,
        false,
        false,
        false,
        false,
        false,
        'first-variant',
        'first-variant',
        false,
        'third-variant',
        false,
        'first-variant',
        false,
        'third-variant',
        'third-variant',
        'first-variant',
        'first-variant',
        false,
        'second-variant',
        false,
        'second-variant',
        'first-variant',
        false,
        false,
        false,
        'second-variant',
        false,
        'third-variant',
        false,
        'first-variant',
        'fifth-variant',
        'first-variant',
        'first-variant',
        false,
        false,
        'first-variant',
        false,
        false,
        false,
        'first-variant',
        'fourth-variant',
        'first-variant',
        'first-variant',
        'first-variant',
        'fifth-variant',
        false,
        false,
        false,
        'second-variant',
        false,
        false,
        false,
        'first-variant',
        'first-variant',
        false,
        false,
        'first-variant',
        'first-variant',
        'second-variant',
        'first-variant',
        'first-variant',
        'first-variant',
        'first-variant',
        'first-variant',
        'third-variant',
        'first-variant',
        false,
        'second-variant',
        false,
        false,
        'third-variant',
        'second-variant',
        'third-variant',
        false,
        'first-variant',
        'third-variant',
        'second-variant',
        'first-variant',
        'third-variant',
        false,
        false,
        'first-variant',
        'first-variant',
        false,
        false,
        false,
        'first-variant',
        'third-variant',
        'second-variant',
        'first-variant',
        'first-variant',
        'first-variant',
        false,
        'third-variant',
        'second-variant',
        'third-variant',
        false,
        false,
        'third-variant',
        'first-variant',
        false,
        'first-variant'
      ]

      1000.times do |i|
        feature_flag_match = c.get_feature_flag('multivariate-flag', "distinct_id_#{i}")

        if results[i]
          expect(feature_flag_match).to eq(results[i])
        else
          expect(feature_flag_match).to be false
        end
      end
    end
  end

  describe 'associated payloads' do
    it 'get all flags and payloads with fallback' do
      flag_res = [
        {
          'id' => 1,
          'name' => 'Beta Feature',
          'key' => 'beta-feature',
          'is_simple_flag' => false,
          'active' => true,
          'rollout_percentage' => 100,
          'filters' => {
            'groups' => [
              {
                'properties' => [],
                'rollout_percentage' => 100
              }
            ],
            'payloads' => {
              'true' => 'some-payload'
            }
          }
        },
        {
          'id' => 2,
          'name' => 'Beta Feature',
          'key' => 'disabled-feature',
          'is_simple_flag' => false,
          'active' => true,
          'filters' => {
            'groups' => [
              {
                'properties' => [],
                'rollout_percentage' => 0
              }
            ],
            'payloads' => {
              'true' => 'another-payload'
            }
          }
        },
        {
          'id' => 3,
          'name' => 'Beta Feature',
          'key' => 'beta-feature2',
          'is_simple_flag' => false,
          'active' => true,
          'filters' => {
            'groups' => [
              {
                'properties' => [{ 'key' => 'country', 'value' => 'US' }],
                'rollout_percentage' => 0
              }
            ],
            'payloads' => {
              'true' => 'payload-3'
            }
          }
        }
      ]

      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: { 'flags' => flag_res }.to_json)

      stub_request(:post, flags_endpoint)
        .to_return(status: 200, body: {
          'featureFlags' => { 'beta-feature' => 'variant-1', 'beta-feature2' => 'variant-2',
                              'disabled-feature' => false },
          'featureFlagPayloads' => { 'beta-feature' => 100, 'beta-feature2' => 300 }
        }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)
      expect(c.get_all_flags_and_payloads('distinct_id')[:featureFlagPayloads]).to eq({ 'beta-feature' => 100,
                                                                                        'beta-feature2' => 300 })
      assert_requested :post, flags_endpoint, times: 1
    end

    it 'get all flags and payloads with fallback and empty local flags' do
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: { 'flags' => [] }.to_json)

      stub_request(:post, flags_endpoint)
        .to_return(status: 200, body: {
          'featureFlags' => { 'beta-feature' => 'variant-1', 'beta-feature2' => 'variant-2' },
          'featureFlagPayloads' => { 'beta-feature' => 100, 'beta-feature2' => 300 }
        }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      expect(c.get_all_flags_and_payloads('distinct_id')[:featureFlagPayloads]).to eq({ 'beta-feature' => 100,
                                                                                        'beta-feature2' => 300 })
      assert_requested :post, flags_endpoint, times: 1
    end

    it 'get all flags and payloads with fallback but only local eval is set' do
      flag_res = [
        {
          'id' => 1,
          'name' => 'Beta Feature',
          'key' => 'beta-feature',
          'is_simple_flag' => false,
          'active' => true,
          'rollout_percentage' => 100,
          'filters' => {
            'groups' => [
              {
                'properties' => [],
                'rollout_percentage' => 100
              }
            ],
            'payloads' => {
              'true' => 'some-payload'
            }
          }
        },
        {
          'id' => 2,
          'name' => 'Beta Feature',
          'key' => 'disabled-feature',
          'is_simple_flag' => false,
          'active' => true,
          'filters' => {
            'groups' => [
              {
                'properties' => [],
                'rollout_percentage' => 0
              }
            ],
            'payloads' => {
              'true' => 'another-payload'
            }
          }
        },
        {
          'id' => 3,
          'name' => 'Beta Feature',
          'key' => 'beta-feature2',
          'is_simple_flag' => false,
          'active' => true,
          'filters' => {
            'groups' => [
              {
                'properties' => [{ 'key' => 'country', 'value' => 'US' }],
                'rollout_percentage' => 0
              }
            ],
            'payloads' => {
              'true' => 'payload-3'
            }
          }
        }
      ]

      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: { 'flags' => flag_res }.to_json)

      stub_request(:post, flags_endpoint)
        .to_return(status: 200, body: {
          'featureFlags' => { 'beta-feature' => 'variant-1', 'beta-feature2' => 'variant-2' },
          'featureFlagPayloads' => { 'beta-feature' => 100, 'beta-feature2' => 300 }
        }.to_json)
      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      expect(c.get_all_flags_and_payloads(
        'distinct_id',
        only_evaluate_locally: true
      )[:featureFlagPayloads]).to eq({ 'beta-feature' => 'some-payload' })
    end

    it 'get all flags and payloads with no fallback' do
      basic_flag = {
        'id' => 1,
        'name' => 'Beta Feature',
        'key' => 'beta-feature',
        'is_simple_flag' => false,
        'active' => true,
        'rollout_percentage' => 100,
        'filters' => {
          'groups' => [
            {
              'properties' => [],
              'rollout_percentage' => 100
            }
          ],
          'payloads' => {
            'true' => 'new'
          }
        }
      }
      disabled_flag = {
        'id' => 2,
        'name' => 'Beta Feature',
        'key' => 'disabled-feature',
        'is_simple_flag' => false,
        'active' => true,
        'filters' => {
          'groups' => [
            {
              'properties' => [],
              'rollout_percentage' => 0
            }
          ],
          'payloads' => {
            'true' => 'some-payload'
          }
        }
      }
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: { 'flags' => [basic_flag, disabled_flag] }.to_json)

      stub_request(:post, flags_endpoint)
        .to_return(status: 200, body: {
          'featureFlags' => { 'beta-feature' => 'variant-1', 'beta-feature2' => 'variant-2' }
        }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      expect(c.get_all_flags_and_payloads('distinct_id')[:featureFlagPayloads]).to eq({ 'beta-feature' => 'new' })
      assert_not_requested :post, flags_endpoint
    end

    it 'evaluates boolean feature flags locally' do
      basic_flag_res = {
        'id' => 1,
        'name' => 'Beta Feature',
        'key' => 'person-flag',
        'is_simple_flag' => true,
        'active' => true,
        'filters' => {
          'groups' => [
            {
              'properties' => [
                {
                  'key' => 'region',
                  'operator' => 'exact',
                  'value' => ['USA'],
                  'type' => 'person'
                }
              ],
              'rollout_percentage' => 100
            }
          ],
          'payloads' => { 'true' => 300 }
        }
      }
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: { 'flags' => [basic_flag_res] }.to_json)

      stub_request(:post, flags_endpoint)
        .to_return(status: 200, body: { 'featureFlags' => { 'person-flag' => 'person-flag-value' } }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)
      expect(c.get_feature_flag_payload('person-flag', 'some-distinct-id',
                                        person_properties: { 'region' => 'USA' })).to eq(300)
      expect(c.get_feature_flag_payload(
               'person-flag',
               'some-distinct-id',
               match_value: true,
               person_properties: { 'region' => 'USA' }
             )).to eq(300)
      assert_not_requested :post, flags_endpoint
    end

    it 'evaluates boolean feature flags with `/flags`' do
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: { 'flags' => [] }.to_json)
      stub_request(:post, flags_endpoint)
        .to_return(status: 200, body: { 'featureFlags' => {},
                                        'featureFlagPayloads' => { 'person-flag' => 300 } }.to_json)
      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)
      expect(c.get_feature_flag_payload('person-flag', 'some-distinct-id',
                                        person_properties: { 'region' => 'USA' })).to eq(300)
      expect(c.get_feature_flag_payload(
               'person-flag',
               'some-distinct-id',
               match_value: true,
               person_properties: { 'region' => 'USA' }
             )).to eq(300)
      assert_requested :post, flags_endpoint, times: 2
    end

    it 'with multivariate feature flag payloads' do
      multivariate_flag = {
        id: 1,
        name: 'Beta Feature',
        key: 'beta-feature',
        is_simple_flag: false,
        active: true,
        rollout_percentage: 100,
        filters: {
          groups: [
            {
              properties: [
                { key: 'email', type: 'person', value: 'test@posthog.com', operator: 'exact' }
              ],
              rollout_percentage: 100,
              variant: 'second???'
            },
            { rollout_percentage: 50, variant: 'first??' }
          ],
          multivariate: {
            variants: [
              { key: 'first-variant', name: 'First Variant', rollout_percentage: 50 },
              { key: 'second-variant', name: 'Second Variant', rollout_percentage: 25 },
              { key: 'third-variant', name: 'Third Variant', rollout_percentage: 25 }
            ]
          },
          payloads: { 'first-variant' => '"some-payload"', 'third-variant' => { 'a' => 'json' } }
        }
      }

      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: { flags: [multivariate_flag] }.to_json)
      stub_request(:post, flags_endpoint)
        .to_return(status: 200, body: { featureFlagPayloads: { 'first-variant' => { b: 'json' } } }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      expect(c.get_feature_flag_payload(
               'beta-feature', 'test_id',
               person_properties: { email: 'test@posthog.com' }
             )).to eq({ a: 'json' })
      expect(c.get_feature_flag_payload(
               'beta-feature',
               'test_id',
               match_value: 'third-variant',
               person_properties: { email: 'test@posthog.com' }
             )).to eq({ a: 'json' })
      # Force different match value
      expect(c.get_feature_flag_payload(
               'beta-feature',
               'test_id',
               match_value: 'first-variant',
               person_properties: { email: 'test@posthog.com' }
             )).to eq('"some-payload"')
      assert_not_requested :post, flags_endpoint
    end

    it 'with decrypted feature flag payloads' do
      encrypted_payload_flag_key = 'my_secret_key'
      mock_decrypted_payload = '"super secret payload in plaintext"'
      stub_request(
        :get,
        "https://us.i.posthog.com/api/projects/@current/feature_flags/#{encrypted_payload_flag_key}/remote_config?token=testsecret"
      ).to_return(status: 200, body: mock_decrypted_payload)
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: { flags: [] }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      expect(c.get_remote_config_payload(encrypted_payload_flag_key)).to eq('super secret payload in plaintext')
      expect(WebMock).to have_requested(
        :get,
        "https://us.i.posthog.com/api/projects/@current/feature_flags/#{encrypted_payload_flag_key}/remote_config?token=testsecret"
      ).once
      assert_not_requested :post, flags_endpoint
    end

    it 'handles quota limited response by unsetting all flags' do
      flag_res = [
        {
          'id' => 1,
          'name' => 'Beta Feature',
          'key' => 'beta-feature',
          'is_simple_flag' => false,
          'active' => true,
          'rollout_percentage' => 100,
          'filters' => {
            'groups' => [
              {
                'properties' => [{ 'key' => 'country', 'value' => 'US' }],
                'rollout_percentage' => 0
              }
            ],
            'payloads' => {
              'true' => 'payload-1'
            }
          }
        }
      ]

      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: { 'flags' => flag_res }.to_json)

      stub_request(:post, flags_endpoint)
        .to_return(status: 200, body: {
          'featureFlags' => { 'beta-feature' => true, 'other-flag' => false },
          'featureFlagPayloads' => { 'beta-feature' => 'some-payload' },
          'quotaLimited' => ['feature_flags']
        }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      result = c.get_all_flags_and_payloads('distinct_id')
      expect(result[:featureFlags]).to eq({})
      expect(result[:featureFlagPayloads]).to eq({})
      assert_requested :post, flags_endpoint, times: 1
    end
  end

  describe 'resiliency' do
    it 'does not override existing feature flags on local evaluation error' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'person-flag',
            'is_simple_flag' => true,
            'active' => true,
            'filters' => {
              'groups' => [
                {
                  'properties' => [
                    {
                      'key' => 'region',
                      'operator' => 'exact',
                      'value' => ['USA'],
                      'type' => 'person'
                    }
                  ],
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
        .to_return(status: 400)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      expect(c.get_feature_flag('person-flag', 'distinct_id', person_properties: { 'region' => 'USA' })).to eq(true)

      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 400, body: { 'error' => 'went_wrong!' }.to_json)

      # force reload to simulate poll interval
      c.reload_feature_flags

      expect(c.get_feature_flag('person-flag', 'distinct_id', person_properties: { 'region' => 'USA' })).to eq(true)
      assert_not_requested :post, flags_endpoint
    end

    it 'clears all flags when hitting quota limits (402 response)' do
      # First load flags successfully
      api_feature_flag_res = {
        flags: [
          {
            id: 1,
            name: 'Beta Feature',
            key: 'person-flag',
            is_simple_flag: true,
            active: true,
            filters: {
              groups: [
                {
                  properties: [
                    {
                      key: 'region',
                      operator: 'exact',
                      value: ['USA'],
                      type: 'person'
                    }
                  ],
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

      # Add the exact stub for the `/flags` endpoint as recommended in the error
      stub_request(:post, 'https://us.i.posthog.com/flags/?v=2').with(
        body: '{"distinct_id":"distinct_id","groups":{},"person_properties":{"region":"USA"},"group_properties":{},"geoip_disable":false,"token":"testsecret"}', # rubocop:disable Layout/LineLength
        headers: {
          'Accept' => '*/*',
          'Accept-Encoding' => 'gzip;q=1.0,deflate;q=0.6,identity;q=0.3',
          'Content-Type' => 'application/json',
          'Host' => 'us.i.posthog.com',
          'User-Agent' => "posthog-ruby/#{PostHog::VERSION}"
        }
      ).to_return(status: 200, body: '{"featureFlags": {}}', headers: {})

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      # Initial flag check should succeed
      expect(c.get_feature_flag('person-flag', 'distinct_id', person_properties: { region: 'USA' })).to eq(true)

      # Now simulate quota limit with 402 response
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 402, body: { error: 'quota_limit_exceeded' }.to_json)

      # Force reload to simulate poll interval
      c.reload_feature_flags

      # After quota limit, flag should return false (cleared)
      expect(c.get_feature_flag('person-flag', 'distinct_id', person_properties: { region: 'USA' })).to eq(false)
    end

    it 'falls back to API when flag has static cohort in multi-condition' do
      # When a flag has multiple conditions and one contains a static cohort,
      # the SDK should fallback to API for the entire flag, not just skip that
      # condition and evaluate the next one locally.
      #
      # This prevents returning wrong variants when later conditions could match
      # locally but the user is actually in the static cohort.

      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'key' => 'multi-condition-flag',
            'filters' => {
              'groups' => [
                {
                  'properties' => [
                    { 'key' => 'id', 'value' => 999, 'type' => 'cohort' }
                  ],
                  'rollout_percentage' => 100,
                  'variant' => 'set-1'
                },
                {
                  'properties' => [
                    {
                      'key' => '$geoip_country_code',
                      'operator' => 'exact',
                      'value' => ['DE'],
                      'type' => 'person'
                    }
                  ],
                  'rollout_percentage' => 100,
                  'variant' => 'set-8'
                }
              ],
              'multivariate' => {
                'variants' => [
                  { 'key' => 'set-1', 'rollout_percentage' => 50 },
                  { 'key' => 'set-8', 'rollout_percentage' => 50 }
                ]
              }
            },
            'active' => true
          }
        ],
        'cohorts' => {} # NOTE: cohort 999 is NOT here (it's a static cohort)
      }

      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: api_feature_flag_res.to_json)

      # Mock API response - user is in the static cohort
      stub_request(:post, 'https://us.i.posthog.com/flags/?v=2')
        .to_return(status: 200, body: {
          'featureFlags' => { 'multi-condition-flag' => 'set-1' }
        }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      result = c.get_feature_flag(
        'multi-condition-flag',
        'test-distinct-id',
        person_properties: { '$geoip_country_code' => 'DE' }
      )

      # Should return the API result (set-1), not local evaluation result (set-8)
      expect(result).to eq('set-1')
    end

    it 'falls back to API in get_feature_flag_payload when flag has static cohort' do
      # Test that get_feature_flag_payload falls back to API when evaluating
      # a flag with static cohorts, similar to get_feature_flag behavior.

      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'key' => 'multi-condition-flag',
            'filters' => {
              'groups' => [
                {
                  'properties' => [
                    { 'key' => 'id', 'value' => 999, 'type' => 'cohort' }
                  ],
                  'rollout_percentage' => 100,
                  'variant' => 'variant-1'
                }
              ],
              'multivariate' => {
                'variants' => [
                  { 'key' => 'variant-1', 'rollout_percentage' => 100 }
                ]
              },
              'payloads' => {
                'variant-1' => '{"message": "local-payload"}'
              }
            },
            'active' => true
          }
        ],
        'cohorts' => {} # NOTE: cohort 999 is NOT here (it's a static cohort)
      }

      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: api_feature_flag_res.to_json)

      # Mock API response - user is in the static cohort
      stub_request(:post, 'https://us.i.posthog.com/flags/?v=2')
        .to_return(status: 200, body: {
          'featureFlags' => { 'multi-condition-flag' => 'variant-1' },
          'featureFlagPayloads' => { 'multi-condition-flag' => '{"message": "from-api"}' }
        }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      # Call get_feature_flag_payload without match_value to trigger evaluation
      result = c.get_feature_flag_payload(
        'multi-condition-flag',
        'test-distinct-id'
      )

      # Should return the API payload, not local payload
      expect(result).to eq('{"message": "from-api"}')
    end
  end

  describe 'get_feature_flag_result' do
    let(:flags_endpoint) { 'https://us.i.posthog.com/flags/?v=2' }

    it 'returns a FeatureFlagResult with flag value and payload' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'test-flag',
            'active' => true,
            'filters' => {
              'groups' => [{ 'rollout_percentage' => 100 }],
              'payloads' => { 'true' => '{"discount": 10}' }
            }
          }
        ]
      }
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: api_feature_flag_res.to_json)

      stub_request(:post, flags_endpoint).to_return(status: 400)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      result = c.get_feature_flag_result('test-flag', 'some-distinct-id')

      expect(result).to be_a(FeatureFlagResult)
      expect(result.key).to eq('test-flag')
      expect(result.enabled?).to be true
      expect(result.variant).to be_nil
      expect(result.payload).to eq({ 'discount' => 10 })
      expect(result.value).to be true
    end

    it 'returns a FeatureFlagResult with variant and payload' do
      multivariate_flag = {
        'id' => 1,
        'name' => 'Multivariate Feature',
        'key' => 'multivariate-flag',
        'active' => true,
        'filters' => {
          'groups' => [{ 'rollout_percentage' => 100 }],
          'multivariate' => {
            'variants' => [
              { 'key' => 'control', 'rollout_percentage' => 100 }
            ]
          },
          'payloads' => { 'control' => '{"theme": "dark"}' }
        }
      }
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: { 'flags' => [multivariate_flag] }.to_json)

      stub_request(:post, flags_endpoint).to_return(status: 400)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      result = c.get_feature_flag_result('multivariate-flag', 'some-distinct-id')

      expect(result).to be_a(FeatureFlagResult)
      expect(result.key).to eq('multivariate-flag')
      expect(result.enabled?).to be true
      expect(result.variant).to eq('control')
      expect(result.payload).to eq({ 'theme' => 'dark' })
      expect(result.value).to eq('control')
    end

    it 'raises $feature_flag_called event' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'test-flag',
            'active' => true,
            'filters' => {
              'groups' => [{ 'rollout_percentage' => 100 }],
              'payloads' => { 'true' => '{"discount": 10}' }
            }
          }
        ]
      }
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: api_feature_flag_res.to_json)

      stub_request(:post, flags_endpoint).to_return(status: 400)
      stub_const('PostHog::VERSION', '2.8.0')

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      c.get_feature_flag_result('test-flag', 'some-distinct-id')

      captured_message = c.dequeue_last_message
      expect(captured_message[:event]).to eq('$feature_flag_called')
      expect(captured_message[:properties]['$feature_flag']).to eq('test-flag')
      expect(captured_message[:properties]['$feature_flag_response']).to be true
      expect(captured_message[:properties]['locally_evaluated']).to be true
    end

    it 'does not raise event when send_feature_flag_events is false' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'test-flag',
            'active' => true,
            'filters' => {
              'groups' => [{ 'rollout_percentage' => 100 }],
              'payloads' => { 'true' => '{"discount": 10}' }
            }
          }
        ]
      }
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: api_feature_flag_res.to_json)

      stub_request(:post, flags_endpoint).to_return(status: 400)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      result = c.get_feature_flag_result('test-flag', 'some-distinct-id', send_feature_flag_events: false)

      expect(result).to be_a(FeatureFlagResult)
      expect(result.value).to be true
      expect(c.queued_messages).to eq(0)
    end

    it 'only sends event once per distinct_id and flag combo' do
      api_feature_flag_res = {
        'flags' => [
          {
            'id' => 1,
            'name' => 'Beta Feature',
            'key' => 'test-flag',
            'active' => true,
            'filters' => {
              'groups' => [{ 'rollout_percentage' => 100 }],
              'payloads' => { 'true' => '{"discount": 10}' }
            }
          }
        ]
      }
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: api_feature_flag_res.to_json)

      stub_request(:post, flags_endpoint).to_return(status: 400)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      # First call should send event
      c.get_feature_flag_result('test-flag', 'some-distinct-id')
      expect(c.queued_messages).to eq(1)

      # Second call with same distinct_id should not send event
      c.get_feature_flag_result('test-flag', 'some-distinct-id')
      expect(c.queued_messages).to eq(1)

      # Call with different distinct_id should send event
      c.get_feature_flag_result('test-flag', 'other-distinct-id')
      expect(c.queued_messages).to eq(2)
    end

    it 'returns nil when flag evaluation returns nil' do
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: { 'flags' => [] }.to_json)

      stub_request(:post, flags_endpoint)
        .to_return(status: 200, body: { 'featureFlags' => {} }.to_json)

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      result = c.get_feature_flag_result('non-existent-flag', 'some-distinct-id', only_evaluate_locally: true)

      expect(result).to be_nil
    end

    it 'falls back to remote evaluation when needed' do
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: { 'flags' => [] }.to_json)

      stub_request(:post, flags_endpoint)
        .to_return(
          status: 200,
          body: {
            'featureFlags' => { 'remote-flag' => 'variant-a' },
            'featureFlagPayloads' => { 'remote-flag' => '{"remote": "payload"}' },
            'requestId' => 'test-request-id',
            'evaluatedAt' => 1_704_067_200_000
          }.to_json
        )

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      result = c.get_feature_flag_result('remote-flag', 'some-distinct-id')

      expect(result).to be_a(FeatureFlagResult)
      expect(result.key).to eq('remote-flag')
      expect(result.enabled?).to be true
      expect(result.variant).to eq('variant-a')
      expect(result.payload).to eq({ 'remote' => 'payload' })
      expect(result.value).to eq('variant-a')
    end

    it 'includes request_id and evaluated_at from remote evaluation in event' do
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: { 'flags' => [] }.to_json)

      stub_request(:post, flags_endpoint)
        .to_return(
          status: 200,
          body: {
            'featureFlags' => { 'remote-flag' => true },
            'featureFlagPayloads' => { 'remote-flag' => '{"test": 123}' },
            'requestId' => 'test-request-id',
            'evaluatedAt' => 1_704_067_200_000
          }.to_json
        )

      stub_const('PostHog::VERSION', '2.8.0')

      c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

      c.get_feature_flag_result('remote-flag', 'some-distinct-id')

      captured_message = c.dequeue_last_message
      expect(captured_message[:event]).to eq('$feature_flag_called')
      expect(captured_message[:properties]['$feature_flag']).to eq('remote-flag')
      expect(captured_message[:properties]['$feature_flag_response']).to be true
      expect(captured_message[:properties]['$feature_flag_request_id']).to eq('test-request-id')
      expect(captured_message[:properties]['$feature_flag_evaluated_at']).to eq(1_704_067_200_000)
      expect(captured_message[:properties]['locally_evaluated']).to be false
    end

    describe '$feature_flag_has_experiment' do
      def local_definition(has_experiment: nil)
        flag = {
          'id' => 1,
          'name' => 'Beta Feature',
          'key' => 'test-flag',
          'active' => true,
          'filters' => { 'groups' => [{ 'rollout_percentage' => 100 }] }
        }
        flag['has_experiment'] = has_experiment unless has_experiment.nil?
        { 'flags' => [flag] }
      end

      def stub_definitions(body)
        stub_request(
          :get,
          'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
        ).to_return(status: 200, body: body.to_json)
      end

      def flag_called_properties(client, key)
        client.get_feature_flag_result(key, 'some-distinct-id')
        captured_message = client.dequeue_last_message
        expect(captured_message[:event]).to eq('$feature_flag_called')
        captured_message[:properties]
      end

      it 'is true when the local definition reports has_experiment' do
        stub_definitions(local_definition(has_experiment: true))
        stub_request(:post, flags_endpoint).to_return(status: 400)
        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

        expect(flag_called_properties(c, 'test-flag')['$feature_flag_has_experiment']).to be true
      end

      it 'is false when the local definition reports has_experiment false' do
        stub_definitions(local_definition(has_experiment: false))
        stub_request(:post, flags_endpoint).to_return(status: 400)
        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

        expect(flag_called_properties(c, 'test-flag')['$feature_flag_has_experiment']).to be false
      end

      it 'is omitted when the local definition omits has_experiment' do
        stub_definitions(local_definition)
        stub_request(:post, flags_endpoint).to_return(status: 400)
        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

        expect(flag_called_properties(c, 'test-flag')).not_to have_key('$feature_flag_has_experiment')
      end

      it 'sources has_experiment from the /flags response metadata on remote evaluation' do
        stub_definitions('flags' => [])
        stub_request(:post, flags_endpoint)
          .to_return(status: 200, body: {
            'flags' => {
              'remote-flag' => {
                'key' => 'remote-flag', 'enabled' => true, 'variant' => nil,
                'metadata' => { 'id' => 7, 'version' => 3, 'has_experiment' => true }
              }
            },
            'requestId' => 'test-request-id'
          }.to_json)
        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

        expect(flag_called_properties(c, 'remote-flag')['$feature_flag_has_experiment']).to be true
      end

      it 'is omitted when the /flags response omits has_experiment' do
        stub_definitions('flags' => [])
        stub_request(:post, flags_endpoint)
          .to_return(status: 200, body: {
            'featureFlags' => { 'remote-flag' => true },
            'requestId' => 'test-request-id'
          }.to_json)
        c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

        expect(flag_called_properties(c, 'remote-flag')).not_to have_key('$feature_flag_has_experiment')
      end
    end

    describe 'minimal $feature_flag_called events' do
      def local_definitions(has_experiment: false, minimal_flag_called_events: true)
        flag = {
          'id' => 1,
          'name' => 'Beta Feature',
          'key' => 'test-flag',
          'active' => true,
          'filters' => { 'groups' => [{ 'rollout_percentage' => 100 }] }
        }
        flag['has_experiment'] = has_experiment unless has_experiment.nil?
        definitions = { 'flags' => [flag] }
        definitions['minimal_flag_called_events'] = minimal_flag_called_events unless minimal_flag_called_events.nil?
        definitions
      end

      def remote_flags_response(has_experiment: false, minimal_flag_called_events: true)
        metadata = { 'id' => 7, 'version' => 3 }
        metadata['has_experiment'] = has_experiment unless has_experiment.nil?
        response = {
          'flags' => {
            'remote-flag' => { 'key' => 'remote-flag', 'enabled' => true, 'variant' => nil, 'metadata' => metadata }
          },
          'requestId' => 'test-request-id'
        }
        response['minimalFlagCalledEvents'] = minimal_flag_called_events unless minimal_flag_called_events.nil?
        response
      end

      def stub_definitions(body)
        stub_request(
          :get,
          'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
        ).to_return(status: 200, body: body.to_json)
      end

      def flag_called_properties(client, key, groups: {})
        Internal::Context.with_context(session_id: 'session-abc', properties: { 'custom_context_prop' => 'value' }) do
          client.get_feature_flag_result(key, 'some-distinct-id', groups: groups)
        end
        captured_message = client.dequeue_last_message
        expect(captured_message[:event]).to eq('$feature_flag_called')
        captured_message[:properties]
      end

      context 'with local evaluation' do
        it 'sends only the allowlisted properties when gated and the flag has no experiment' do
          stub_definitions(local_definitions)
          c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

          properties = flag_called_properties(c, 'test-flag')
          expect(properties.keys).to match_array(
            %w[$feature_flag $feature_flag_response $feature_flag_has_experiment $groups $session_id
               $is_server locally_evaluated $lib $lib_version]
          )
          expect(properties['$feature_flag_response']).to be true
          expect(properties['$feature_flag_has_experiment']).to be false
          expect(properties['locally_evaluated']).to be true
          expect(properties['$session_id']).to eq('session-abc')
          expect(properties['$is_server']).to be true
        end

        it 'keeps $groups on minimal events' do
          stub_definitions(local_definitions)
          c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

          properties = flag_called_properties(c, 'test-flag', groups: { 'company' => 'id_5' })
          expect(properties['$groups']).to eq(company: 'id_5')
        end

        it 'keeps $release_id from POSTHOG_RELEASE_ID on minimal events' do
          allow(ENV).to receive(:fetch).and_call_original
          allow(ENV).to receive(:fetch).with('POSTHOG_RELEASE_ID', nil).and_return('release-abc')
          stub_definitions(local_definitions)
          c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

          expect(flag_called_properties(c, 'test-flag')['$release_id']).to eq('release-abc')
        end

        it 'sends the full event when the flag has an experiment' do
          stub_definitions(local_definitions(has_experiment: true))
          c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

          properties = flag_called_properties(c, 'test-flag')
          expect(properties['$feature_flag_has_experiment']).to be true
          expect(properties['custom_context_prop']).to eq('value')
        end

        it 'sends the full event when the definitions payload omits the gate' do
          stub_definitions(local_definitions(minimal_flag_called_events: nil))
          c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

          expect(flag_called_properties(c, 'test-flag')['custom_context_prop']).to eq('value')
        end

        it 'sends the full event when the flag does not report has_experiment' do
          stub_definitions(local_definitions(has_experiment: nil))
          c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

          expect(flag_called_properties(c, 'test-flag')['custom_context_prop']).to eq('value')
        end
      end

      context 'with remote evaluation' do
        before { stub_definitions('flags' => []) }

        it 'sends only the allowlisted properties when the /flags response gates and reports no experiment' do
          stub_request(:post, flags_endpoint).to_return(status: 200, body: remote_flags_response.to_json)
          c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

          properties = flag_called_properties(c, 'remote-flag')
          expect(properties.keys).to match_array(
            %w[$feature_flag $feature_flag_response $feature_flag_has_experiment $feature_flag_request_id
               $groups $session_id $is_server locally_evaluated $lib $lib_version]
          )
          expect(properties['$feature_flag_has_experiment']).to be false
          expect(properties['locally_evaluated']).to be false
        end

        it 'sends the full event when the /flags response reports an experiment' do
          stub_request(:post, flags_endpoint)
            .to_return(status: 200, body: remote_flags_response(has_experiment: true).to_json)
          c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

          properties = flag_called_properties(c, 'remote-flag')
          expect(properties['$feature_flag_has_experiment']).to be true
          expect(properties['custom_context_prop']).to eq('value')
        end

        it 'sends the full event when the /flags response omits the gate' do
          stub_request(:post, flags_endpoint)
            .to_return(status: 200, body: remote_flags_response(minimal_flag_called_events: nil).to_json)
          c = Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)

          expect(flag_called_properties(c, 'remote-flag')['custom_context_prop']).to eq('value')
        end
      end
    end
  end

  describe 'definitions polling interval' do
    before do
      stub_request(
        :get,
        'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true'
      ).to_return(status: 200, body: { flags: [] }.to_json)
    end

    # Clients left running keep polling and leak definitions requests into later examples.
    after { @clients&.each(&:shutdown) }

    def track(client)
      (@clients ||= []) << client
      client
    end

    def timer_task_interval(client)
      track(client)
      poller = client.instance_variable_get(:@feature_flags_poller)
      poller.instance_variable_get(:@task).execution_interval
    end

    it 'defaults to the documented 30 seconds' do
      client = Client.new(api_key: API_KEY, secret_key: API_KEY, test_mode: true)

      expect(timer_task_interval(client)).to eq(30)
    end

    it 'uses feature_flags_polling_interval when provided' do
      client = Client.new(
        api_key: API_KEY, secret_key: API_KEY, test_mode: true,
        feature_flags_polling_interval: 15
      )

      expect(timer_task_interval(client)).to eq(15)
    end

    it 'raises a positive interval below the minimum to 5 seconds with a warning' do
      expect(PostHog::Logging.logger).to receive(:warn).with(/below the minimum; raised to 5 seconds/).once

      client = Client.new(
        api_key: API_KEY, secret_key: API_KEY, test_mode: true,
        feature_flags_polling_interval: 1
      )

      expect(timer_task_interval(client)).to eq(5)
    end

    it 'raises a negative interval to 5 seconds with a warning' do
      expect(PostHog::Logging.logger).to receive(:warn).with(/below the minimum; raised to 5 seconds/).once

      client = Client.new(
        api_key: API_KEY, secret_key: API_KEY, test_mode: true,
        feature_flags_polling_interval: -10
      )

      expect(timer_task_interval(client)).to eq(5)
    end

    it 'coerces a numeric string interval like the 30-second default' do
      client = Client.new(
        api_key: API_KEY, secret_key: API_KEY, test_mode: true,
        feature_flags_polling_interval: '30'
      )

      expect(timer_task_interval(client)).to eq(30.0)
    end

    it 'applies the minimum to a numeric string interval' do
      expect(PostHog::Logging.logger).to receive(:warn).with(/below the minimum; raised to 5 seconds/).once

      client = Client.new(
        api_key: API_KEY, secret_key: API_KEY, test_mode: true,
        feature_flags_polling_interval: '1'
      )

      expect(timer_task_interval(client)).to eq(5)
    end

    it "disables polling for '0' and 0.0 like 0" do
      expect(Concurrent::TimerTask).not_to receive(:new)

      ['0', 0.0].each do |value|
        client = track(Client.new(api_key: API_KEY, secret_key: API_KEY, test_mode: true,
                                  feature_flags_polling_interval: value))

        expect(client.instance_variable_get(:@feature_flags_poller).instance_variable_get(:@task)).to be_nil
      end
    end

    it 'uses the 30-second default for false without a warning' do
      expect(PostHog::Logging.logger).not_to receive(:warn)

      client = Client.new(
        api_key: API_KEY, secret_key: API_KEY, test_mode: true,
        feature_flags_polling_interval: false
      )

      expect(timer_task_interval(client)).to eq(30)
    end

    it 'uses the 30-second default with a warning for a non-numeric string' do
      expect(PostHog::Logging.logger).to receive(:warn)
        .with(/"soon" is not a number; using the default 30 seconds/).once

      client = Client.new(
        api_key: API_KEY, secret_key: API_KEY, test_mode: true,
        feature_flags_polling_interval: 'soon'
      )

      expect(timer_task_interval(client)).to eq(30)
    end

    it 'does not raise for a string or false interval without local evaluation' do
      ['30', 'soon', false].each do |value|
        client = track(Client.new(api_key: API_KEY, test_mode: true, feature_flags_polling_interval: value))

        expect(client).to be_a(Client)
      end
    end

    it 'does not warn about the interval when local evaluation is disabled' do
      expect(PostHog::Logging.logger).not_to receive(:warn)

      [1, 'soon'].each do |value|
        track(Client.new(api_key: API_KEY, test_mode: true, feature_flags_polling_interval: value))
      end
    end

    it 'keeps the minimum interval without a warning' do
      expect(PostHog::Logging.logger).not_to receive(:warn)

      client = Client.new(
        api_key: API_KEY, secret_key: API_KEY, test_mode: true,
        feature_flags_polling_interval: 5
      )

      expect(timer_task_interval(client)).to eq(5)
    end

    [0, nil].each do |disable_value|
      context "when set to #{disable_value.inspect}" do
        let(:definitions_endpoint) { 'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true' }
        let(:polling_interval) { disable_value }

        def build_client(**opts)
          track(
            Client.new(
              api_key: API_KEY, secret_key: API_KEY, test_mode: true,
              feature_flags_polling_interval: polling_interval, **opts
            )
          )
        end

        it 'loads definitions once without scheduling a polling task' do
          expect(Concurrent::TimerTask).not_to receive(:new)

          client = build_client

          expect(client.instance_variable_get(:@feature_flags_poller).instance_variable_get(:@task)).to be_nil
          expect(client.feature_flags_loaded?).to be(true)
          expect(WebMock).to have_requested(:get, definitions_endpoint).once
          client.shutdown
        end

        it 'still fetches on manual reload' do
          client = build_client

          client.reload_feature_flags

          expect(WebMock).to have_requested(:get, definitions_endpoint).twice
          client.shutdown
        end

        it 'evaluates locally and keeps definitions after a failed manual reload without starting a timer' do
          beta_flag = {
            id: 1, key: 'beta-ui', active: true,
            filters: { groups: [{ properties: [], rollout_percentage: 100 }] }
          }
          stub_request(:get, definitions_endpoint).to_return(status: 200, body: { flags: [beta_flag] }.to_json)

          client = build_client
          expect(client.get_feature_flag('beta-ui', 'user-1', only_evaluate_locally: true)).to be(true)

          stub_request(:get, definitions_endpoint).to_return(status: 503, body: 'error')
          expect(Concurrent::TimerTask).not_to receive(:new)
          client.reload_feature_flags

          expect(client.get_feature_flag('beta-ui', 'user-1', only_evaluate_locally: true)).to be(true)
          expect(client.instance_variable_get(:@feature_flags_poller).instance_variable_get(:@task)).to be_nil
          client.shutdown
        end

        it 'does not schedule a polling task after a quota-limited load' do
          stub_request(:get, definitions_endpoint).to_return(status: 402, body: { error: 'quota' }.to_json)
          expect(Concurrent::TimerTask).not_to receive(:new)

          client = build_client
          client.reload_feature_flags

          expect(client.feature_flags_loaded?).to be(false)
          expect(WebMock).to have_requested(:get, definitions_endpoint).twice
          client.shutdown
        end

        it 'logs once that polling is disabled and names reload_feature_flags' do
          expect(PostHog::Logging.logger).to receive(:warn)
            .with(/automatic flag definition polling is disabled.*reload_feature_flags/i).once

          build_client.shutdown
        end

        context 'when the initial load fails' do
          let(:now) { [1000.0] }

          before do
            allow(Process).to receive(:clock_gettime).and_call_original
            allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { now[0] }
            stub_request(:get, definitions_endpoint).to_return(status: 500, body: 'error')
          end

          let(:beta_flag) do
            { id: 1, key: 'beta-ui', active: true, filters: { groups: [{ properties: [], rollout_percentage: 100 }] } }
          end

          def read_flag(client)
            client.get_feature_flag('beta-feature', 'some-user', only_evaluate_locally: true)
          end

          def advance(seconds)
            now[0] += seconds
          end

          # The monotonic clock is stubbed here, so `eventually` cannot time out; poll a bounded number of times.
          def wait_until
            200.times do
              return if yield

              sleep 0.01
            end
            raise 'condition not met within 2 seconds'
          end

          it 'retries on flag reads with a 5s backoff that doubles up to 60s' do
            client = build_client

            20.times { read_flag(client) }
            expect(WebMock).to have_requested(:get, definitions_endpoint).once

            # Each pair is [seconds to advance, total requests expected after one read].
            [[4.9, 1], [0.1, 2], [9.9, 2], [0.1, 3], [20, 4], [40, 5], [59.9, 5], [0.1, 6], [60, 7]]
              .each do |seconds, requests|
                advance(seconds)
                read_flag(client)
                expect(WebMock).to have_requested(:get, definitions_endpoint).times(requests)
              end
            client.shutdown
          end

          it 'does not limit manual reloads by the backoff, and a successful load ends read retries' do
            client = build_client

            client.reload_feature_flags
            expect(WebMock).to have_requested(:get, definitions_endpoint).twice

            stub_request(:get, definitions_endpoint).to_return(status: 200, body: { flags: [] }.to_json)
            client.reload_feature_flags
            expect(client.feature_flags_loaded?).to be(true)

            stub_request(:get, definitions_endpoint).to_return(status: 402, body: { error: 'quota' }.to_json)
            client.reload_feature_flags
            expect(client.feature_flags_loaded?).to be(false)

            advance(3600)
            read_flag(client)
            expect(WebMock).to have_requested(:get, definitions_endpoint).times(4)
            client.shutdown
          end

          it 'does not start a second retry while one is already in flight' do
            client = build_client
            started = Queue.new
            release = Queue.new
            stub_request(:get, definitions_endpoint).to_return do
              started << true
              release.pop
              { status: 500, body: 'error' }
            end

            advance(5)
            in_flight_read = Thread.new { read_flag(client) }
            started.pop
            read_flag(client)
            release << true
            in_flight_read.join

            expect(WebMock).to have_requested(:get, definitions_endpoint).twice
            client.shutdown
          end

          it 'retries a failed background initial load on reads with async_load, without blocking the read' do
            attempts = Concurrent::AtomicFixnum.new(0)
            release = Queue.new
            stub_request(:get, definitions_endpoint).to_return do
              if attempts.increment == 1
                { status: 503, body: 'unavailable' }
              else
                release.pop
                { status: 200, body: { flags: [] }.to_json }
              end
            end

            client = build_client(feature_flags_async_load: true)
            wait_until { attempts.value == 1 }
            poller = client.instance_variable_get(:@feature_flags_poller)
            retry_mutex = poller.instance_variable_get(:@initial_load_retry_mutex)
            wait_until { retry_mutex.synchronize { poller.instance_variable_get(:@loads_in_flight).zero? } }
            expect(client.feature_flags_loaded?).to be(false)

            advance(4.9)
            read_flag(client)
            expect(attempts.value).to eq(1)

            advance(0.1)
            expect(Timeout.timeout(2) { read_flag(client) }).to be_nil
            wait_until { attempts.value == 2 }
            release << true
            wait_until { client.feature_flags_loaded? }

            advance(3600)
            read_flag(client)
            expect(attempts.value).to eq(2)
            client.shutdown
          end

          it 'retries on evaluate_flags reads and evaluates locally once a retry succeeds' do
            client = build_client
            expect(client.evaluate_flags('user-1', only_evaluate_locally: true).get_flag('beta-ui')).to be_nil

            stub_request(:get, definitions_endpoint).to_return(status: 200, body: { flags: [beta_flag] }.to_json)
            advance(5)

            expect(client.evaluate_flags('user-1', only_evaluate_locally: true).get_flag('beta-ui')).to be(true)
            expect(WebMock).to have_requested(:get, definitions_endpoint).twice
            client.shutdown
          end

          it 'retries after a quota-limited initial load and recovers via get_all_flags once quota is restored' do
            stub_request(:get, definitions_endpoint).to_return(status: 402, body: { error: 'quota' }.to_json)
            client = build_client
            expect(client.get_all_flags('user-1', only_evaluate_locally: true)).to eq({})

            stub_request(:get, definitions_endpoint).to_return(status: 200, body: { flags: [beta_flag] }.to_json)
            advance(5)

            expect(client.get_all_flags('user-1', only_evaluate_locally: true)).to eq({ 'beta-ui' => true })
            expect(WebMock).to have_requested(:get, definitions_endpoint).twice
            client.shutdown
          end

          it 'resets an in-flight load inherited from a forked parent so reads in the child retry' do
            parent_pid = Process.pid
            client = build_client
            poller = client.instance_variable_get(:@feature_flags_poller)
            # A fork while the parent's load is in flight leaves the counter set with no thread to clear it.
            poller.instance_variable_get(:@initial_load_retry_mutex).synchronize do
              poller.instance_variable_set(:@loads_in_flight, 1)
            end
            allow(Process).to receive(:pid).and_return(parent_pid + 1)

            stub_request(:get, definitions_endpoint).to_return(status: 200, body: { flags: [beta_flag] }.to_json)
            advance(5)

            expect(client.evaluate_flags('user-1', only_evaluate_locally: true).get_flag('beta-ui')).to be(true)
            expect(WebMock).to have_requested(:get, definitions_endpoint).twice
            client.shutdown
          end

          it 'stops retrying on reads once a read-triggered retry succeeds' do
            client = build_client

            stub_request(:get, definitions_endpoint).to_return(status: 200, body: { flags: [] }.to_json)
            advance(5)
            read_flag(client)
            expect(client.feature_flags_loaded?).to be(true)
            expect(WebMock).to have_requested(:get, definitions_endpoint).twice

            advance(3600)
            read_flag(client)
            expect(WebMock).to have_requested(:get, definitions_endpoint).twice
            client.shutdown
          end
        end

        it 'skips the background initial load when shutdown runs before it starts' do
          queued = []
          allow(Concurrent::Promises).to receive(:future) do |&block|
            queued << block
            Concurrent::Promises.fulfilled_future(nil)
          end

          client = build_client(feature_flags_async_load: true)
          client.shutdown
          expect(queued.size).to eq(1)
          queued.each(&:call)

          expect(WebMock).not_to have_requested(:get, definitions_endpoint)
        end

        it 'loads definitions once in the background with async_load' do
          expect(Concurrent::TimerTask).not_to receive(:new)

          client = build_client(feature_flags_async_load: true)

          eventually { expect(client.feature_flags_loaded?).to be(true) }
          expect(WebMock).to have_requested(:get, definitions_endpoint).once
          client.shutdown
        end
      end
    end
  end
end
