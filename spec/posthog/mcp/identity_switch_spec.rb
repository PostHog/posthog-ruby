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

  { 'returns nil' => nil, 'raises' => :raise, 'resolves another account' => :account_b }.each do |outcome, next_user|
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
      server.handle(rpc(3, 'tools/call', { name: 'search_docs',
                                        arguments: { query: 'pdf', conversation_id: handle } }))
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
