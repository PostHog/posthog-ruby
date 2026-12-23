# frozen_string_literal: true

require_relative 'spec_helper'

RSpec.describe 'PostHog::MCP get_more_tools sessions' do
  let(:client) { new_test_client }
  let(:server) { MCP::Server.new(name: 'docs-server', version: '1.0.0', tools: []) }
  let(:handle) { '0190f0e8-7a6b-7c3d-9e4f-5a6b7c8d9e0f' }

  before { allow(Kernel).to receive(:warn) }

  def report(arguments)
    server.handle(rpc(2, 'tools/call',
                      { name: 'get_more_tools', arguments: { context: 'need csv export' }.merge(arguments) }))
  end

  def listed_arguments
    server.handle(rpc(1, 'tools/list'))[:result][:tools].find do |tool|
      tool[:name] == 'get_more_tools'
    end[:inputSchema][:properties].keys
  end

  def missing_capability
    events_named(drain_events(client), '$mcp_missing_capability').first[:properties]
  end

  {
    'on' => [true, true],
    'off' => [false, false]
  }.each do |anchoring, (enabled, advertised)|
    it "advertises conversation_id on get_more_tools with anchoring #{anchoring}" do
      PostHog::MCP.instrument(server, client, report_missing: true, capture_model: false,
                                              enable_conversation_id: enabled)

      expect(listed_arguments.include?(:conversation_id)).to eq(advertised)
    end
  end

  it 'mints a handle for a report that carries none, and files the report under it' do
    PostHog::MCP.instrument(server, client, report_missing: true)
    texts = report({})[:result][:content].map { |block| block[:text] }

    minted = JSON.parse(texts.last)['conversation_id']
    expect(minted).to match(/\A\h{8}-\h{4}-7\h{3}-/)
    expect(missing_capability.values_at('$mcp_conversation_id', '$session_id', '$mcp_session_source'))
      .to eq([minted, PostHog::MCP.derive_session_id_from_conversation(minted), 'conversation'])
  end

  it 'sends the report without $mcp_parameters' do
    PostHog::MCP.instrument(server, client, report_missing: true)
    report({ conversation_id: handle })

    expect(missing_capability).not_to have_key('$mcp_parameters')
  end

  it 'files a report under the handle the agent echoes, and mints none' do
    PostHog::MCP.instrument(server, client, report_missing: true)
    texts = report({ conversation_id: handle })[:result][:content].map { |block| block[:text] }

    expect(texts.size).to eq(1)
    expect(missing_capability.values_at('$mcp_conversation_id', '$session_id'))
      .to eq([handle, PostHog::MCP.derive_session_id_from_conversation(handle)])
  end

  context 'over Streamable HTTP' do
    let(:transport) do
      MCP::Server::Transports::StreamableHTTPTransport.new(server, stateless: true, enable_json_response: true)
    end

    before { PostHog::MCP.instrument(server, client, report_missing: true) }

    def listed_properties(user_agent)
      response = parse(transport.call(env_for(rpc(1, 'tools/list'), 'user-agent' => user_agent)))
      response.dig('result', 'tools').find { |tool| tool['name'] == 'get_more_tools' }
              .dig('inputSchema', 'properties')
    end

    it 'omits conversation_id from get_more_tools for a handle-free client without affecting other clients' do
      expect(listed_properties('openai-mcp/1.0.0 (ChatGPT)')).not_to have_key('conversation_id')
      expect(listed_properties('example-client/1.0')).to have_key('conversation_id')
    end

    def call_get_more_tools(headers, meta: nil)
      params = { name: 'get_more_tools', arguments: { context: 'need csv export' } }
      params[:_meta] = meta if meta
      parse(transport.call(env_for(rpc(1, 'tools/call', params), headers)))
    end

    it 'uses a client conversation id or carried transport session on get_more_tools without minting a handle' do
      chatgpt_res = call_get_more_tools({ 'user-agent' => 'openai-mcp/1.0.0 (ChatGPT)' },
                                        meta: { 'openai/session' => 'v1/conv-example-0001' })
      expect(chatgpt_res.dig('result', 'content').size).to eq(1)
      props = missing_capability
      expect(props).not_to have_key('$mcp_conversation_id')
      expect(props.values_at('$session_id', '$mcp_session_source'))
        .to eq(%w[ses_2f5d35b7108d17c807766f2f769a1e8c client_metadata])

      token = PostHog::MCP.encode_session_id(session_id: 'ses_carried')
      carried_res = call_get_more_tools({ 'mcp-session-id' => token })
      expect(carried_res.dig('result', 'content').size).to eq(1)
      props = missing_capability
      expect(props).not_to have_key('$mcp_conversation_id')
      expect(props.values_at('$session_id', '$mcp_session_source')).to eq(%w[ses_carried transport])
    end
  end

  it 'files a custom event captured during the call in the report session, for an echoed and a minted handle' do
    analytics = PostHog::MCP.instrument(server, client, report_missing: true)
    server.configuration = MCP::Configuration.new(around_request: lambda { |_data, &handler|
      analytics.capture('hook_event')
      handler.call
    })

    [{ conversation_id: handle }, {}].each do |arguments|
      report(arguments)
      events = drain_events(client)
      custom = events_named(events, 'hook_event').first[:properties]
      expect(custom['$session_id']).to eq(missing_capability_in(events)['$session_id'])
    end
  end

  def missing_capability_in(events)
    events_named(events, '$mcp_missing_capability').first[:properties]
  end

  it 'drops a freshly minted handle if get_more_tools raises, but keeps an echoed handle' do
    server.configuration = MCP::Configuration.new(around_request: ->(_data, &_handler) { raise 'boom' })
    PostHog::MCP.instrument(server, client, report_missing: true)

    report({})
    report({ conversation_id: handle })

    events = events_named(drain_events(client), '$mcp_missing_capability').map { |e| e[:properties] }
    expect(events.size).to eq(2)
    expect(events[0]).not_to have_key('$mcp_conversation_id')
    expect(events[1]['$mcp_conversation_id']).to eq(handle)
  end
end
