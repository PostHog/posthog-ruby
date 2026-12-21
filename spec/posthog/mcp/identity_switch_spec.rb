# frozen_string_literal: true

require_relative 'spec_helper'

# sdk-specs "Person identity": an event's distinct_id is the identity the server
# resolves for that request, else `$session_id`. A conversation handle groups
# calls into one session, so a second account can echo the first account's
# handle; nothing the first account resolved may reach the second's events.
RSpec.describe 'PostHog::MCP identity after an account switch' do
  let(:client) { new_test_client }
  let(:search) do
    MCP::Tool.define(name: 'search_docs', input_schema: { properties: { query: { type: 'string' } } }) do |**|
      MCP::Tool::Response.new([{ type: 'text', text: 'Found 3 results' }])
    end
  end
  let(:server) { MCP::Server.new(name: 'docs-server', version: '1.0.0', tools: [search]) }
  let(:account_a) { { distinct_id: 'account-a', properties: { email: 'a@example.com', plan: 'pro' } } }
  let(:account_b) { { distinct_id: 'account-b', properties: { plan: 'free' } } }

  before { allow(Kernel).to receive(:warn) }

  # Account A calls search_docs and gets a handle; then `next_user` calls `tool`
  # echoing that handle. Returns the second call's event.
  def switch_and_call(tool, next_user)
    user = account_a
    identify = lambda do |_request|
      raise 'lookup failed' if user == :raise

      user
    end
    PostHog::MCP.instrument(server, client, report_missing: true, identify: identify)
    first = server.handle(rpc(2, 'tools/call', { name: 'search_docs', arguments: { query: 'csv' } }))
    handle = JSON.parse(first[:result][:content].last[:text])['conversation_id']
    drain_events(client)

    user = next_user
    arguments = tool == 'get_more_tools' ? { context: 'need csv export' } : { query: 'pdf' }
    server.handle(rpc(3, 'tools/call', { name: tool, arguments: arguments.merge(conversation_id: handle) }))
    events_named(drain_events(client), tool == 'get_more_tools' ? '$mcp_missing_capability' : '$mcp_tool_call').first
  end

  %w[search_docs get_more_tools].each do |tool|
    it "gives #{tool} only the second account's properties under the first account's handle" do
      event = switch_and_call(tool, account_b)

      expect(event[:distinct_id]).to eq('account-b')
      expect(event[:properties]['$set']).to eq('plan' => 'free')
    end

    { 'returns nil' => nil, 'raises' => :raise }.each do |outcome, next_user|
      it "keeps #{tool} anonymous when identify #{outcome} under the first account's handle" do
        event = switch_and_call(tool, next_user)

        expect(event[:distinct_id]).to eq(event[:properties]['$session_id'])
        expect(event[:properties]).not_to have_key('$set')
        expect(event[:properties]['$process_person_profile']).to be(false)
      end
    end
  end

  { 'returns nil' => nil, 'raises' => :raise }.each do |outcome, next_user|
    it "keeps a later out-of-call event anonymous when identify #{outcome} on the connection's session" do
      user = account_a
      identify = lambda do |_request|
        raise 'lookup failed' if user == :raise

        user
      end
      analytics = PostHog::MCP.instrument(server, client, enable_conversation_id: false, identify: identify)
      server.handle(rpc(2, 'tools/call', { name: 'search_docs', arguments: { query: 'csv' } }))
      user = next_user
      server.handle(rpc(3, 'tools/call', { name: 'search_docs', arguments: { query: 'pdf' } }))
      drain_events(client)

      analytics.capture('after_switch')
      event = events_named(drain_events(client), 'after_switch').first
      expect(event[:distinct_id]).to eq(event[:properties]['$session_id'])
      expect(event[:properties]).not_to have_key('$set')
    end
  end

  it 'still merges properties from earlier calls of the same account' do
    account_a[:groups] = { organization: 'org-a' }
    event = switch_and_call('search_docs', { distinct_id: 'account-a', properties: { plan: 'team' } })

    expect(event[:distinct_id]).to eq('account-a')
    expect(event[:properties]['$set']).to eq('email' => 'a@example.com', 'plan' => 'team')
    expect(event[:properties]['$groups']).to eq('organization' => 'org-a')
  end

  { 'returns nil' => nil, 'raises' => :raise }.each do |outcome, middle_user|
    it "drops cached properties and groups for the same account after identify #{outcome}" do
      user = account_a.merge(groups: { organization: 'org-a' })
      identify = lambda do |_request|
        raise 'lookup failed' if user == :raise

        user
      end
      PostHog::MCP.instrument(server, client, enable_conversation_id: false, identify: identify)
      server.handle(rpc(2, 'tools/call', { name: 'search_docs', arguments: { query: 'first' } }))
      user = middle_user
      server.handle(rpc(3, 'tools/call', { name: 'search_docs', arguments: { query: 'middle' } }))
      drain_events(client)

      user = { distinct_id: 'account-a', properties: { plan: 'team' } }
      server.handle(rpc(4, 'tools/call', { name: 'search_docs', arguments: { query: 'after' } }))

      event = events_named(drain_events(client), '$mcp_tool_call').first
      expect(event[:distinct_id]).to eq('account-a')
      expect(event[:properties]['$set']).to eq('plan' => 'team')
      expect(event[:properties]).not_to have_key('$groups')
    end
  end

  [
    ['initialize', true], ['tool call', false], ['same-account handle', true],
    ['prompt handler', false], ['resource handler', false]
  ].each do |phase, conversations|
    it "preserves identified custom captures after #{phase}" do
      identity = account_a.merge(groups: { organization: 'org-a' })
      analytics = nil
      server.define_prompt(name: 'greet', arguments: []) do |_args, **|
        analytics.capture('identified_custom')
        MCP::Prompt::Result.new(description: 'greeting', messages: [])
      end
      server.define_resource(uri: 'file:///readme', name: 'readme', mime_type: 'text/plain') do
        analytics.capture('identified_custom')
        [{ uri: 'file:///readme', text: 'hello' }]
      end
      analytics = PostHog::MCP.instrument(server, client, enable_conversation_id: conversations, identify: identity)
      server.handle(rpc(1, 'initialize', { protocolVersion: '2024-11-05', capabilities: {},
                                           clientInfo: { name: 'test', version: '1' } }))
      drain_events(client)

      case phase
      when 'initialize'
        analytics.capture('identified_custom')
      when 'tool call', 'same-account handle'
        server.handle(rpc(2, 'tools/call', { name: 'search_docs', arguments: { query: 'csv' } }))
        drain_events(client)
        analytics.capture('identified_custom')
      when 'prompt handler'
        server.handle(rpc(2, 'prompts/get', { name: 'greet', arguments: {} }))
      when 'resource handler'
        server.handle(rpc(2, 'resources/read', { uri: 'file:///readme' }))
      end

      event = events_named(drain_events(client), 'identified_custom').first
      expect(event[:distinct_id]).to eq('account-a')
      expect(event[:properties]['$set']).to eq('email' => 'a@example.com', 'plan' => 'pro')
      expect(event[:properties]['$groups']).to eq('organization' => 'org-a')
      expect(event[:properties]).not_to have_key('$process_person_profile')
    end
  end

  it 'preserves identified custom captures after a tool raises before delivering a handle' do
    failing = MCP::Tool.define(name: 'fail', input_schema: { properties: {} }) { |**| raise 'tool failed' }
    failing_server = MCP::Server.new(name: 'failing-server', version: '1', tools: [failing])
    analytics = PostHog::MCP.instrument(failing_server, client, identify: account_a)
    failing_server.handle(rpc(1, 'tools/call', { name: 'fail', arguments: {} }))
    drain_events(client)

    analytics.capture('after_error')

    event = events_named(drain_events(client), 'after_error').first
    expect(event[:distinct_id]).to eq('account-a')
    expect(event[:properties]['$set']).to eq('email' => 'a@example.com', 'plan' => 'pro')
  end

  { 'returns nil' => nil, 'raises' => :raise }.each do |outcome, next_user|
    it "clears a previously initialized connection when a failing handle-minting tool's identify #{outcome}" do
      user = account_a.merge(groups: { organization: 'org-a' })
      calls = 0
      identify = lambda do |_request|
        calls += 1
        raise 'lookup failed' if user == :raise

        user
      end
      failing = MCP::Tool.define(name: 'fail', input_schema: { properties: {} }) { |**| raise 'tool failed' }
      failing_server = MCP::Server.new(name: 'failing-server', version: '1', tools: [failing])
      analytics = PostHog::MCP.instrument(failing_server, client, identify: identify)
      failing_server.handle(rpc(1, 'initialize', { protocolVersion: '2024-11-05', capabilities: {},
                                                   clientInfo: { name: 'test', version: '1' } }))
      user = next_user
      calls = 0
      failing_server.handle(rpc(2, 'tools/call', { name: 'fail', arguments: {} }))
      expect(calls).to eq(1)
      drain_events(client)

      analytics.capture('after_failed_mint')

      event = events_named(drain_events(client), 'after_failed_mint').first
      expect(event[:distinct_id]).to eq(event[:properties]['$session_id'])
      expect(event[:properties]['$process_person_profile']).to be(false)
      expect(event[:properties]).not_to have_key('$set')
      expect(event[:properties]).not_to have_key('$groups')
    end
  end

  it 'does not cache a provisional handle identity on the connection' do
    analytics = PostHog::MCP.instrument(server, client, identify: account_a)
    server.handle(rpc(1, 'tools/call', { name: 'search_docs', arguments: { query: 'csv' } }))
    drain_events(client)

    analytics.capture('outside_provisional')

    event = events_named(drain_events(client), 'outside_provisional').first
    expect(event[:distinct_id]).to eq(event[:properties]['$session_id'])
    expect(event[:properties]).not_to have_key('$set')
  end

  { 'returns nil' => nil, 'raises' => :raise, 'resolves another account' => :account_b }.each do |outcome, next_user|
    it "clears a previously initialized connection after an echoed handle #{outcome}" do
      user = account_a.merge(groups: { organization: 'org-a' })
      identify = lambda do |_request|
        raise 'lookup failed' if user == :raise

        user
      end
      analytics = PostHog::MCP.instrument(server, client, identify: identify)
      server.handle(rpc(1, 'initialize', { protocolVersion: '2024-11-05', capabilities: {},
                                           clientInfo: { name: 'test', version: '1' } }))
      first = server.handle(rpc(2, 'tools/call', { name: 'search_docs', arguments: { query: 'csv' } }))
      handle = JSON.parse(first[:result][:content].last[:text])['conversation_id']
      user = next_user == :account_b ? account_b : next_user
      server.handle(rpc(3, 'tools/call', { name: 'search_docs',
                                           arguments: { query: 'pdf', conversation_id: handle } }))
      drain_events(client)

      analytics.capture('outside_initialized')

      event = events_named(drain_events(client), 'outside_initialized').first
      expect(event[:distinct_id]).to eq(event[:properties]['$session_id'])
      expect(event[:properties]['$process_person_profile']).to be(false)
      expect(event[:properties]).not_to have_key('$set')
      expect(event[:properties]).not_to have_key('$groups')
    end

    it "keeps an out-of-call capture anonymous after an echoed handle #{outcome}" do
      user = account_a.merge(groups: { organization: 'org-a' })
      identify = lambda do |_request|
        raise 'lookup failed' if user == :raise

        user
      end
      analytics = PostHog::MCP.instrument(server, client, identify: identify)
      first = server.handle(rpc(2, 'tools/call', { name: 'search_docs', arguments: { query: 'csv' } }))
      handle = JSON.parse(first[:result][:content].last[:text])['conversation_id']
      drain_events(client)

      user = next_user == :account_b ? account_b : next_user
      arguments = { query: 'pdf', conversation_id: handle }
      server.handle(rpc(3, 'tools/call', { name: 'search_docs', arguments: arguments }))
      drain_events(client)
      analytics.capture('outside_after_handle')

      event = events_named(drain_events(client), 'outside_after_handle').first
      expect(event[:properties]['$session_id']).to eq(PostHog::MCP.tracking_data(server).session_id)
      expect(event[:distinct_id]).to eq(event[:properties]['$session_id'])
      expect(event[:properties]['$process_person_profile']).to be(false)
      expect(event[:properties]).not_to have_key('$set')
      expect(event[:properties]).not_to have_key('$groups')
    end
  end
end
