# frozen_string_literal: true

require 'spec_helper'

module PostHog
  describe FeatureFlagsPoller, 'feature enrollment' do
    let(:poller) { described_class.new(60, nil, API_KEY, 'https://us.i.posthog.com', 3) }
    let(:enrollment_key) { :'$feature_enrollment/beta' }
    let(:region_is_usa) { { key: 'region', value: 'USA', operator: 'exact', type: 'person' } }
    let(:static_cohort) { { key: 'id', value: 42, type: 'cohort' } }

    after { poller.shutdown_poller }

    def flag(key: 'beta', properties: [], rollout_percentage: 100, enrollment: true, **overrides)
      filters = { groups: [{ properties: properties, rollout_percentage: rollout_percentage }] }
      filters[:feature_enrollment] = enrollment unless enrollment == :absent
      { id: 1, key: key, active: true, filters: filters }.merge(overrides)
    end

    def depends_on(key, value = true)
      { key: key, type: 'flag', value: value, operator: 'flag_evaluates_to', dependency_chain: [key] }
    end

    def load(*flags, group_type_mapping: {}, cohorts: {})
      poller._apply_flag_definitions({ flags: flags, group_type_mapping: group_type_mapping, cohorts: cohorts })
      poller._evaluation_snapshot
    end

    def compute(flag_key, person_properties = {}, groups: {}, group_properties: {})
      snapshot = poller._evaluation_snapshot
      poller._compute_flag_locally(snapshot[:flags_by_key][flag_key], 'user-1', groups, person_properties,
                                   group_properties, snapshot: snapshot)
    end

    def expect_unresolved(reason, error_class = InconclusiveMatchError, &block)
      expect(&block).to raise_error(error_class) { |error| expect(error.reason).to eq(reason) }
    end

    describe 'enrolled values' do
      [true, 'true'].each do |value|
        it "resolves to true for #{value.inspect} with no matching condition" do
          load(flag(properties: [region_is_usa], rollout_percentage: 0))

          expect(compute('beta', { enrollment_key => value, region: 'Canada' })).to be(true)
        end
      end

      it 'reads a string property key' do
        load(flag(rollout_percentage: 0))

        expect(compute('beta', { '$feature_enrollment/beta' => true })).to be(true)
      end
    end

    describe 'opted-out values' do
      [false, 'false', 1, 0, nil, 'True', '', [], {}].each do |value|
        it "resolves to false for #{value.inspect} even when targeting matches" do
          load(flag(properties: [region_is_usa]))

          expect(compute('beta', { enrollment_key => value, region: 'USA' })).to be(false)
        end
      end
    end

    describe 'enablement' do
      [:absent, nil, false, 'true', 1].each do |enrollment|
        it "keeps ordinary evaluation when feature_enrollment is #{enrollment.inspect}" do
          load(flag(rollout_percentage: 100, enrollment: enrollment))

          expect(compute('beta', { enrollment_key => false })).to be(true)
          expect(compute('beta', {})).to be(true)
        end
      end
    end

    describe 'precedence' do
      it 'beats a 100% holdout' do
        load(flag.tap { |f| f[:filters][:holdout] = { id: 727, exclusion_percentage: 100 } })

        expect(compute('beta', { enrollment_key => true })).to be(true)
        expect(compute('beta', { enrollment_key => false })).to be(false)
      end

      it 'keeps an inactive flag false' do
        load(flag(active: false))

        expect(compute('beta', { enrollment_key => true })).to be(false)
        expect(compute('beta', {})).to be(false)
      end

      it 'keeps targeting when the enrollment marker is not true' do
        load(flag(properties: [region_is_usa], enrollment: false))

        expect(compute('beta', { enrollment_key => true, region: 'USA' })).to be(true)
        expect(compute('beta', { enrollment_key => true, region: 'Canada' })).to be(false)
      end

      it 'lets experience continuity win' do
        load(flag(ensure_experience_continuity: true))

        [{}, { enrollment_key => true }, { enrollment_key => false }].each do |person_properties|
          expect_unresolved(UnresolvedFlagReason::EXPERIENCE_CONTINUITY, RequiresServerEvaluation) do
            compute('beta', person_properties)
          end
        end
      end
    end

    describe 'missing enrollment' do
      it 'is missing_context and does not inspect release conditions' do
        load(flag(properties: [static_cohort]))

        expect_unresolved(UnresolvedFlagReason::MISSING_CONTEXT) { compute('beta', { region: 'USA' }) }
      end

      it 'bypasses a static-cohort condition when enrollment is known' do
        load(flag(properties: [static_cohort]))

        expect(compute('beta', { enrollment_key => 'true' })).to be(true)
        expect(compute('beta', { enrollment_key => false })).to be(false)
      end

      it 'reports a dependent as unresolved_dependency' do
        load(flag, flag(key: 'dependent', properties: [depends_on('beta')], enrollment: :absent))

        expect_unresolved(UnresolvedFlagReason::UNRESOLVED_DEPENDENCY) { compute('dependent', {}) }
      end
    end

    describe 'bulk and dependency evaluation' do
      it 'uses the enrollment value for the flag and its dependents' do
        load(flag(properties: [region_is_usa], rollout_percentage: 0),
             flag(key: 'dependent', properties: [depends_on('beta')], enrollment: :absent))

        enrolled = poller.get_all_flags('user-1', {}, { enrollment_key => true }, {}, true)
        expect(enrolled).to eq({ 'beta' => true, 'dependent' => true })

        opted_out = poller.get_all_flags('user-1', {}, { enrollment_key => 'false', region: 'USA' }, {}, true)
        expect(opted_out).to eq({ 'beta' => false, 'dependent' => false })
      end

      it 'evaluates an enrollment dependency that is not yet cached' do
        load(flag(key: 'dependent', properties: [depends_on('beta')], enrollment: :absent),
             flag(properties: [region_is_usa], rollout_percentage: 0))

        expect(compute('dependent', { enrollment_key => true })).to be(true)
        expect(compute('dependent', { enrollment_key => nil, region: 'USA' })).to be(false)
      end

      it 'compares only the referenced flag when an earlier flag in the chain is false' do
        base = flag(key: 'base', enrollment: :absent).merge(active: false)
        beta = flag(properties: [depends_on('base')])
        dependent_on_beta = depends_on('beta').merge(dependency_chain: %w[base beta])
        load(base, beta, flag(key: 'dependent', properties: [dependent_on_beta], enrollment: :absent))

        expect(compute('beta', { enrollment_key => true })).to be(true)
        expect(compute('dependent', { enrollment_key => true })).to be(true)
        expect(compute('dependent', { enrollment_key => false })).to be(false)
      end
    end

    describe 'group-aggregated flags' do
      let(:group_flag) { flag.tap { |f| f[:filters][:aggregation_group_type_index] = 0 } }

      it 'reads the person property without a group key' do
        load(group_flag, group_type_mapping: { '0' => 'company' })

        expect(compute('beta', { enrollment_key => true })).to be(true)
        expect(compute('beta', { enrollment_key => false })).to be(false)
        expect_unresolved(UnresolvedFlagReason::MISSING_CONTEXT) { compute('beta', {}) }
      end

      it "ignores the group's enrollment property" do
        load(group_flag, group_type_mapping: { '0' => 'company' })

        result = compute('beta', { enrollment_key => false }, groups: { company: 'acme' },
                                                              group_properties: { company: { enrollment_key => true } })
        expect(result).to be(false)
        expect_unresolved(UnresolvedFlagReason::MISSING_CONTEXT) do
          compute('beta', {}, groups: { company: 'acme' }, group_properties: { company: { enrollment_key => true } })
        end
      end

      it 'is decided by enrollment with an unknown group type index' do
        load(group_flag.tap { |f| f[:filters][:aggregation_group_type_index] = 9 })

        expect(compute('beta', { enrollment_key => 'true' })).to be(true)
        expect_unresolved(UnresolvedFlagReason::MISSING_CONTEXT) { compute('beta', {}) }
      end
    end

    describe 'skipped targeting dependencies' do
      def chained(key, chain, value = true)
        depends_on(key, value).merge(dependency_chain: chain)
      end

      def base_flag(**overrides)
        flag(key: 'base', enrollment: :absent, properties: [region_is_usa]).merge(overrides)
      end

      def beta_on_base
        flag(properties: [depends_on('base')])
      end

      it 'resolves a dependent when the skipped ancestor needs a missing property' do
        load(base_flag, beta_on_base, flag(key: 'dependent', properties: [chained('beta', %w[base beta])],
                                           enrollment: :absent))

        expect(compute('dependent', { enrollment_key => true })).to be(true)
      end

      it 'resolves a dependent when the skipped ancestor has experience continuity' do
        load(base_flag(ensure_experience_continuity: true), beta_on_base,
             flag(key: 'dependent', properties: [chained('beta', %w[base beta])], enrollment: :absent))

        expect(compute('dependent', { enrollment_key => true })).to be(true)
      end

      it 'keeps a fallback condition when the skipped ancestor has a static cohort' do
        dependent = flag(key: 'dependent', enrollment: :absent)
        dependent[:filters][:groups] = [
          { properties: [chained('beta', %w[base beta])], rollout_percentage: 100 },
          { properties: [], rollout_percentage: 100 }
        ]
        load(flag(key: 'base', enrollment: :absent, properties: [static_cohort]), beta_on_base, dependent)

        expect(compute('beta', { enrollment_key => false })).to be(false)
        expect(compute('dependent', { enrollment_key => false })).to be(true)
      end

      it 'resolves transitive dependents of an enrollment flag' do
        load(base_flag, beta_on_base,
             flag(key: 'child', properties: [chained('beta', %w[base beta])], enrollment: :absent),
             flag(key: 'grandchild', properties: [chained('child', %w[base beta child])], enrollment: :absent))

        expect(compute('child', { enrollment_key => true })).to be(true)
        expect(compute('grandchild', { enrollment_key => true })).to be(true)
      end

      it 'still reports a missing dependency definition anywhere in the chain' do
        load(beta_on_base, flag(key: 'dependent', properties: [chained('beta', %w[base beta])], enrollment: :absent))

        expect_unresolved(UnresolvedFlagReason::UNSUPPORTED_DEFINITION) do
          compute('dependent', { enrollment_key => true })
        end
      end

      it 'reads person enrollment, not group properties, for a group-aggregated dependent flag' do
        group_dependent = flag(key: 'group_dependent', properties: [depends_on('beta')], enrollment: :absent)
        group_dependent[:filters][:aggregation_group_type_index] = 0
        load(flag(rollout_percentage: 0), group_dependent, group_type_mapping: { '0' => 'company' })
        groups = { company: 'acme' }

        opted_out = compute('group_dependent', { enrollment_key => false },
                            groups: groups, group_properties: { company: { enrollment_key => true } })
        expect(opted_out).to be(false)
        enrolled = compute('group_dependent', { enrollment_key => true },
                           groups: groups, group_properties: { company: { enrollment_key => false } })
        expect(enrolled).to be(true)
        expect_unresolved(UnresolvedFlagReason::UNRESOLVED_DEPENDENCY) do
          compute('group_dependent', {}, groups: groups, group_properties: { company: { enrollment_key => true } })
        end
      end
    end

    describe 'deep dependency chains' do
      it 'are inconclusive instead of exhausting the stack' do
        depth = 20_000
        flags = (0..depth).map do |i|
          properties = i.zero? ? [] : [depends_on("flag-#{i - 1}")]
          flag(key: "flag-#{i}", properties: properties, enrollment: :absent)
        end
        load(*flags)

        expect_unresolved(UnresolvedFlagReason::UNRESOLVED_DEPENDENCY) { compute("flag-#{depth}") }
      end

      it 'lets a shallower reference resolve a flag a too-deep chain also reaches' do
        chain = (1..99).map do |i|
          flag(key: "c#{i}", properties: [depends_on(i == 1 ? 'shared' : "c#{i - 1}")], enrollment: :absent)
        end
        top = flag(key: 'top', enrollment: :absent)
        top[:filters][:groups] = [
          { properties: [depends_on('c99')], rollout_percentage: 100 },
          { properties: [depends_on('shared')], rollout_percentage: 100 }
        ]
        load(flag(key: 'leaf', enrollment: :absent),
             flag(key: 'shared', properties: [depends_on('leaf')], enrollment: :absent), *chain, top)

        expect(compute('top')).to be(true)
      end

      it 'keeps the work linear when a too-deep chain reaches the same flags again from shorter paths' do
        count = 160
        flags = [flag(key: 'flag-0', enrollment: :absent),
                 flag(key: 'flag-1', properties: [depends_on('flag-0')], enrollment: :absent)]
        (2...count).each do |i|
          two_way = flag(key: "flag-#{i}", enrollment: :absent)
          two_way[:filters][:groups] = [
            { properties: [depends_on("flag-#{i - 1}")], rollout_percentage: 100 },
            { properties: [depends_on("flag-#{i - 2}")], rollout_percentage: 100 }
          ]
          flags << two_way
        end
        load(*flags)
        calls = 0
        allow(poller).to receive(:evaluate_uncached_flag_dependency).and_wrap_original do |original, *args, **kwargs|
          calls += 1
          original.call(*args, **kwargs)
        end

        expect(compute("flag-#{count - 1}")).to be(true)
        # A flag that ran out of depth is evaluated again only from a shallower path, not once per path.
        expect(calls).to be <= 5_000
      end

      it "doesn't reuse a fallback value a dependency took because of the depth limit on a deeper path" do
        stub_const("#{described_class}::MAX_FLAG_DEPENDENCY_DEPTH", 2)
        x = flag(key: 'x', enrollment: :absent)
        x[:filters][:multivariate] = { variants: [{ key: 'a', rollout_percentage: 50 },
                                                  { key: 'b', rollout_percentage: 50 }] }
        x[:filters][:groups] = [
          { properties: [depends_on('d')], rollout_percentage: 100, variant: 'a' },
          { properties: [], rollout_percentage: 100, variant: 'b' }
        ]
        t = flag(key: 't', enrollment: :absent)
        t[:filters][:groups] = [
          { properties: [depends_on('p1')], rollout_percentage: 100 },
          { properties: [depends_on('x', 'a')], rollout_percentage: 100 }
        ]
        load(flag(key: 'd', enrollment: :absent),
             flag(key: 'p1', properties: [depends_on('x', 'a')], enrollment: :absent), x, t)

        expect(compute('x')).to eq('a')
        # From t, x reached through p1 is too deep to evaluate d, so it falls back to 'b'. Its second condition
        # reaches x at a shallower depth, where x is 'a'.
        expect(compute('t')).to be(true)
      end

      it 'evaluates a too-deep chain again once another condition has resolved its tail' do
        stub_const("#{described_class}::MAX_FLAG_DEPENDENCY_DEPTH", 2)
        root = flag(key: 'root', enrollment: :absent)
        root[:filters][:groups] = [
          { properties: [depends_on('c1')], rollout_percentage: 100 },
          { properties: [depends_on('c2', false)], rollout_percentage: 100 },
          { properties: [depends_on('c1')], rollout_percentage: 100 }
        ]
        load(flag(key: 'leaf', enrollment: :absent),
             flag(key: 'c2', properties: [depends_on('leaf')], enrollment: :absent),
             flag(key: 'c1', properties: [depends_on('c2')], enrollment: :absent), root)

        # The first condition runs out of depth at leaf. The second resolves and caches c2 from a shallower path,
        # so the third reaches c1 at the same depth as the first and now resolves.
        expect(compute('root')).to be(true)
      end

      def fallback_variant_flag(key, first_condition_properties, *other_conditions)
        variant_flag = flag(key: key, enrollment: :absent)
        variant_flag[:filters][:multivariate] = { variants: [{ key: 'a', rollout_percentage: 50 },
                                                             { key: 'b', rollout_percentage: 50 }] }
        variant_flag[:filters][:groups] = [
          { properties: first_condition_properties, rollout_percentage: 100, variant: 'a' },
          *other_conditions,
          { properties: [], rollout_percentage: 100, variant: 'b' }
        ]
        variant_flag
      end

      it "doesn't reuse a value a dependency took because of the depth limit at a deeper depth" do
        stub_const("#{described_class}::MAX_FLAG_DEPENDENCY_DEPTH", 2)
        root = flag(key: 'root', enrollment: :absent)
        root[:filters][:groups] = [
          { properties: [depends_on('m')], rollout_percentage: 100 },
          { properties: [depends_on('q')], rollout_percentage: 100 }
        ]
        load(flag(key: 'y', enrollment: :absent),
             fallback_variant_flag('x', [depends_on('y')]),
             flag(key: 'm', properties: [depends_on('x', 'a')], enrollment: :absent),
             flag(key: 'q', properties: [depends_on('m', false)], enrollment: :absent), root)

        # At depth 1, m is false because x ran out of depth for y and fell back to 'b'. Through q, m is at depth
        # 2, where x itself is too deep, so m and q are inconclusive.
        expect_unresolved(UnresolvedFlagReason::UNRESOLVED_DEPENDENCY) { compute('root') }
      end

      it "doesn't reuse a value a dependency took because of the depth limit past the limit" do
        stub_const("#{described_class}::MAX_FLAG_DEPENDENCY_DEPTH", 2)
        root = flag(key: 'root', enrollment: :absent)
        root[:filters][:groups] = [
          { properties: [depends_on('a')], rollout_percentage: 100 },
          { properties: [depends_on('c')], rollout_percentage: 100 }
        ]
        load(flag(key: 'y', enrollment: :absent),
             fallback_variant_flag('x', [depends_on('y')]),
             flag(key: 'a', properties: [depends_on('x', 'a')], enrollment: :absent),
             flag(key: 'd', properties: [depends_on('x', 'b')], enrollment: :absent),
             flag(key: 'c', properties: [depends_on('d')], enrollment: :absent), root)

        # x falls back to 'b' at depth 2, the limit. Through c and d, x is at depth 3, past the limit.
        expect_unresolved(UnresolvedFlagReason::UNRESOLVED_DEPENDENCY) { compute('root') }
      end

      it 'evaluates a fallback value again once its own later condition has resolved the tail it ran out of' do
        stub_const("#{described_class}::MAX_FLAG_DEPENDENCY_DEPTH", 2)
        root = flag(key: 'root', enrollment: :absent)
        root[:filters][:groups] = [
          { properties: [depends_on('x', 'a')], rollout_percentage: 100 },
          { properties: [depends_on('x', 'a')], rollout_percentage: 100 }
        ]
        x = fallback_variant_flag('x', [depends_on('middle')],
                                  { properties: [depends_on('tail', false)], rollout_percentage: 100 })
        load(flag(key: 'tail', enrollment: :absent),
             flag(key: 'middle', properties: [depends_on('tail')], enrollment: :absent), x, root)

        # x's first condition runs out of depth at tail, its second caches tail, and it falls back to 'b'. Reached
        # again at the same depth, middle resolves through the cached tail, so x is 'a'.
        expect(compute('root')).to be(true)
      end

      it 'keeps resolving other dependencies when unrelated flags are cached between references to a too-deep chain' do
        chain = (1..(described_class::MAX_FLAG_DEPENDENCY_DEPTH + 2)).map do |i|
          flag(key: "c#{i}", properties: [depends_on(i == 1 ? 'leaf' : "c#{i - 1}")], enrollment: :absent)
        end
        top_of_chain = chain.last[:key]
        unrelated = (1..120).map { |i| flag(key: "u#{i}", enrollment: :absent) }
        root = flag(key: 'root', enrollment: :absent)
        root[:filters][:groups] = unrelated.flat_map do |u|
          [{ properties: [depends_on(top_of_chain)], rollout_percentage: 100 },
           { properties: [depends_on(u[:key], false)], rollout_percentage: 100 }]
        end
        root[:filters][:groups] << { properties: [depends_on('healthy')], rollout_percentage: 100 }
        load(root, *unrelated.reverse, flag(key: 'healthy', properties: [depends_on('leaf')], enrollment: :absent),
             *chain.reverse, flag(key: 'leaf', enrollment: :absent))

        expect(compute('root')).to be(true)
      end

      it 'evaluates a fallback value again once a key it ran out of depth for requires the server' do
        stub_const("#{described_class}::MAX_FLAG_DEPENDENCY_DEPTH", 2)
        root = flag(key: 'root', enrollment: :absent)
        root[:filters][:groups] = [
          { properties: [depends_on('p1', false)], rollout_percentage: 100 },
          # region is missing, so this condition is inconclusive and evaluation continues after s requires the server.
          { properties: [region_is_usa, depends_on('s')], rollout_percentage: 100 },
          { properties: [depends_on('p1')], rollout_percentage: 100 }
        ]
        load(flag(key: 's', properties: [static_cohort], enrollment: :absent),
             fallback_variant_flag('x', [depends_on('s')]),
             flag(key: 'p1', properties: [depends_on('x', 'b')], enrollment: :absent), root)

        # p1 is true at first because x ran out of depth for s and fell back to 'b'. Once s requires the server,
        # so do x and p1.
        expect_unresolved(UnresolvedFlagReason::UNRESOLVED_DEPENDENCY, RequiresServerEvaluation) { compute('root') }
      end

      it 'keeps the work linear when a too-deep fallback chain is reached alternately from two depths' do
        length = described_class::MAX_FLAG_DEPENDENCY_DEPTH + 2
        chain = (1..length).map do |i|
          link = flag(key: "x-#{i}", enrollment: :absent)
          link[:filters][:groups] = [
            { properties: [depends_on(i == 1 ? 'leaf' : "x-#{i - 1}")], rollout_percentage: 100 },
            { properties: [], rollout_percentage: 100 }
          ]
          link
        end
        top_of_chain = chain.last[:key]
        wrappers = (1..60).map do |i|
          flag(key: "pad-#{i}", properties: [depends_on(top_of_chain)], enrollment: :absent)
        end
        root = flag(key: 'root', enrollment: :absent)
        # Each pair reaches the top of the chain directly at depth 1, then through a wrapper at depth 2.
        root[:filters][:groups] = wrappers.flat_map do |wrapper|
          [{ properties: [depends_on(top_of_chain, false)], rollout_percentage: 100 },
           { properties: [depends_on(wrapper[:key], false)], rollout_percentage: 100 }]
        end
        root[:filters][:groups] << { properties: [depends_on('healthy')], rollout_percentage: 100 }
        load(root, *wrappers, flag(key: 'healthy', properties: [depends_on('leaf')], enrollment: :absent),
             *chain.reverse, flag(key: 'leaf', enrollment: :absent))
        calls = 0
        allow(poller).to receive(:evaluate_uncached_flag_dependency).and_wrap_original do |original, *args, **kwargs|
          calls += 1
          original.call(*args, **kwargs)
        end

        expect(compute('root')).to be(true)
        # The chain is walked once from each depth, not once per reference.
        expect(calls).to be <= 1_000
      end

      it 'reuses a server-requiring failure deeper when a deeper cut-off would hide it' do
        stub_const("#{described_class}::MAX_FLAG_DEPENDENCY_DEPTH", 2)
        s = flag(key: 's', enrollment: :absent)
        s[:filters][:groups] = [{ properties: [depends_on('t')], rollout_percentage: 100 },
                                { properties: [static_cohort], rollout_percentage: 100 }]
        root = flag(key: 'root', enrollment: :absent)
        root[:filters][:groups] = [
          { properties: [region_is_usa, depends_on('x')], rollout_percentage: 100 },
          { properties: [depends_on('unrelated', false)], rollout_percentage: 100 },
          { properties: [depends_on('q')], rollout_percentage: 100 }
        ]
        load(flag(key: 'z', enrollment: :absent, active: false),
             flag(key: 't', properties: [depends_on('z')], enrollment: :absent), s,
             fallback_variant_flag('x', [depends_on('s')]),
             flag(key: 'q', properties: [depends_on('x', 'b')], enrollment: :absent),
             flag(key: 'unrelated', enrollment: :absent), root)

        # t is false, so s needs the static cohort. Reached deeper, s is cut off and x falls back to 'b', hiding that.
        expect { compute('root') }.to raise_error(RequiresServerEvaluation)
      end

      it 'stops evaluating dependencies after the evaluation budget' do
        stub_const("#{described_class}::MAX_FLAG_DEPENDENCY_EVALUATIONS", 2)
        chain = (1..3).map do |i|
          flag(key: "f#{i}", properties: [depends_on(i == 1 ? 'leaf' : "f#{i - 1}")], enrollment: :absent)
        end
        load(flag(key: 'leaf', enrollment: :absent), *chain)

        expect(compute('f2')).to be(true)
        expect_unresolved(UnresolvedFlagReason::UNRESOLVED_DEPENDENCY) { compute('f3') }
      end
    end

    describe 'circular dependencies' do
      def cyclic_flags
        [flag(key: 'self-cycle', properties: [depends_on('self-cycle')], enrollment: :absent),
         flag(key: 'b', properties: [depends_on('c').merge(dependency_chain: %w[b c])], enrollment: :absent),
         flag(key: 'c', properties: [depends_on('b').merge(dependency_chain: %w[c b])], enrollment: :absent),
         flag(key: 'on-cycle', properties: [depends_on('b').merge(dependency_chain: %w[c b])], enrollment: :absent)]
      end

      it 'reports flags on a cycle as unsupported_definition' do
        load(*cyclic_flags)

        %w[self-cycle b c].each do |key|
          expect_unresolved(UnresolvedFlagReason::UNSUPPORTED_DEFINITION) { compute(key) }
        end
      end

      it 'reports a flag that depends on a cycle as unresolved_dependency' do
        load(*cyclic_flags)

        expect_unresolved(UnresolvedFlagReason::UNRESOLVED_DEPENDENCY) { compute('on-cycle') }
      end

      it 'uses a fallback condition of a flag on a cycle' do
        b = flag(key: 'b', enrollment: :absent)
        b[:filters][:groups] = [
          { properties: [depends_on('c').merge(dependency_chain: %w[b c])], rollout_percentage: 100 },
          { properties: [], rollout_percentage: 100 }
        ]
        load(b, flag(key: 'c', properties: [depends_on('b').merge(dependency_chain: %w[c b])], enrollment: :absent))

        expect(compute('b')).to be(true)
        expect(compute('c')).to be(true)
      end
    end

    describe 'diamond dependency graphs' do
      it 'evaluates a shared static-cohort dependency once instead of exponentially' do
        depth = 15
        flags = [flag(key: 'f0', properties: [static_cohort], enrollment: :absent)]
        chain = ['f0']
        (1..depth).each do |level|
          if level == 1
            %w[a b].each { |s| flags << flag(key: "f1_#{s}", properties: [depends_on('f0')], enrollment: :absent) }
          else
            pa = "f#{level - 1}_a"
            pb = "f#{level - 1}_b"
            %w[a b].each do |s|
              flags << flag(
                key: "f#{level}_#{s}",
                properties: [
                  depends_on(pa).merge(dependency_chain: chain - [pb]),
                  depends_on(pb).merge(dependency_chain: chain - [pa])
                ],
                enrollment: :absent
              )
            end
          end
          chain += ["f#{level}_a", "f#{level}_b"]
        end
        flags << flag(
          key: 'top',
          properties: [
            depends_on("f#{depth}_a").merge(dependency_chain: chain - ["f#{depth}_b"]),
            depends_on("f#{depth}_b").merge(dependency_chain: chain - ["f#{depth}_a"])
          ],
          enrollment: :absent
        )
        load(*flags)
        calls = 0
        allow(poller).to receive(:evaluate_flag_dependency).and_wrap_original do |original, *args, **kwargs|
          calls += 1
          original.call(*args, **kwargs)
        end

        expect_unresolved(UnresolvedFlagReason::UNRESOLVED_DEPENDENCY, RequiresServerEvaluation) { compute('top') }
        expect(calls).to be <= flags.size * 4
      end
    end

    describe '.definition_unresolved_reason' do
      it 'returns no reason for an enrollment flag with an unknown group or static cohort' do
        unknown_group = flag(properties: [static_cohort]).tap { |f| f[:filters][:aggregation_group_type_index] = 9 }

        expect(described_class.definition_unresolved_reason(unknown_group, {}, {}, {})).to be_nil
        expect(described_class.definition_unresolved_reason(unknown_group.merge(ensure_experience_continuity: true),
                                                            {}, {}, {}))
          .to eq(UnresolvedFlagReason::EXPERIENCE_CONTINUITY)
        expect(described_class.definition_unresolved_reason(flag(properties: [static_cohort], enrollment: false),
                                                            {}, {}, {}))
          .to eq(UnresolvedFlagReason::UNSUPPORTED_DEFINITION)
      end
    end
  end

  describe Client, 'feature enrollment' do
    let(:definitions_endpoint) { 'https://us.i.posthog.com/flags/definitions?token=testsecret&send_cohorts=true' }
    let(:flags_endpoint) { 'https://us.i.posthog.com/flags/?v=2' }
    let(:beta) do
      { id: 1, key: 'beta', active: true,
        filters: { feature_enrollment: true, groups: [{ properties: [], rollout_percentage: 100 }] } }
    end
    let(:dependent) do
      { id: 2, key: 'dependent', active: true,
        filters: { groups: [{ properties: [{ key: 'beta', type: 'flag', value: true, operator: 'flag_evaluates_to',
                                             dependency_chain: ['beta'] }], rollout_percentage: 100 }] } }
    end

    def local_client
      stub_request(:get, definitions_endpoint).to_return(status: 200, body: { flags: [beta, dependent] }.to_json)
      Client.new(api_key: API_KEY, personal_api_key: API_KEY, test_mode: true)
    end

    it 'leaves missing enrollment unresolved in local-only evaluation without a request' do
      c = local_client

      snapshot = c.evaluate_flags('user-1', only_evaluate_locally: true)

      expect(snapshot.unresolved_flags).to eq(
        'beta' => UnresolvedFlagReason::MISSING_CONTEXT,
        'dependent' => UnresolvedFlagReason::UNRESOLVED_DEPENDENCY
      )
      expect(WebMock).not_to have_requested(:post, flags_endpoint)
    end

    it 'falls back to /flags when enrollment is missing' do
      c = local_client
      stub_request(:post, flags_endpoint)
        .to_return(status: 200, body: { featureFlags: { 'beta' => 'server' } }.to_json)

      expect(c.get_feature_flag('beta', 'user-1')).to eq('server')
      expect(WebMock).to have_requested(:post, flags_endpoint).once
    end

    it 'resolves locally from a passed JSON-decoded enrollment value' do
      c = local_client
      person_properties = JSON.parse('{"$feature_enrollment/beta": "true"}')

      snapshot = c.evaluate_flags('user-1', person_properties: person_properties, only_evaluate_locally: true)

      expect(snapshot.get_flag('beta')).to be(true)
      expect(snapshot.get_flag('dependent')).to be(true)
      expect(WebMock).not_to have_requested(:post, flags_endpoint)
    end
  end
end
