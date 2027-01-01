# frozen_string_literal: true

require_relative 'spec_helper'
require 'open3'

RSpec.describe PostHog::MCP::ResponseSize do
  def text_result(text, **members)
    { content: [{ type: 'text', text: text }], **members }
  end

  # The sizes every PostHog MCP SDK reports for these results.
  {
    'text' => [{ content: [{ type: 'text', text: 'Found 3 results' }] }, 54],
    'multibyte text' => [{ content: [{ type: 'text', text: 'Olá 👋 世界' }] }, 55],
    'only required escapes' => [{ content: [{ type: 'text', text: "a \"quoted\"\n<b>\u0001\u2028" }] }, 65],
    'structured content with a null' => [
      { content: [{ type: 'text', text: '{"count":3,"note":null}' }], structuredContent: { count: 3, note: nil } }, 110
    ],
    'an error result' => [{ content: [{ type: 'text', text: 'record not found' }], isError: true }, 55],
    'media' => [{ content: [{ type: 'image', data: 'A' * 20_000, mimeType: 'image/png' }] }, 20_063],
    'empty content' => [{ content: [] }, 14],
    'a result with _meta' => [{ content: [{ type: 'text', text: 'Found 3 results' }], _meta: { trace: 'abc' } }, 54],
    'a null structuredContent' => [
      { content: [{ type: 'text', text: 'Found 3 results' }], structuredContent: nil }, 54
    ],
    'string keys' => [{ 'content' => [{ 'type' => 'text', 'text' => 'Found 3 results' }] }, 54],
    'text longer than an event' => [{ content: [{ type: 'text', text: 'a' * 2_000_000 }] }, 2_000_039],
    'credentials' => [
      { content: [{ type: 'text', text: '{"user":"ada","password":"hunter2"}' }],
        structuredContent: { user: 'ada', password: 'hunter2' } }, 138
    ]
  }.each do |name, (result, bytes)|
    it "counts #{name}" do
      expect(described_class.measure(result)).to eq(bytes)
    end
  end

  it 'counts a response object as the result it becomes' do
    response = MCP::Tool::Response.new([{ type: 'text', text: 'Found 3 results' }])
    expect(described_class.measure(response)).to eq(54)
  end

  {
    'nothing' => nil,
    'a value that is not a tool result' => { rows: [1, 2] },
    'a string' => 'plain text',
    'a list' => [1, 2],
    'content that is not a list' => { content: 'text' },
    'content that contains itself' => { content: [].tap { |rows| rows << rows } },
    'two null members' => { content: nil, structuredContent: nil },
    'invalid UTF-8' => { content: [{ type: 'text', text: "\xFF" }] }
  }.each do |name, result|
    it "has no size for #{name}" do
      expect(described_class.measure(result)).to be_nil
      expect(described_class.measure(result, exact: false)).to be_nil
    end
  end

  it 'rounds up to a multiple of 1,024 when the response is not captured' do
    # A text result is 39 bytes around its text.
    { 15 => 1024, 984 => 1024, 985 => 1024, 986 => 2048, 2_000_000 => 2_000_896 }.each do |length, bytes|
      expect(described_class.measure(text_result('a' * length), exact: false)).to eq(bytes)
    end
  end

  # In its own process, because ActiveSupport changes JSON for every other spec.
  it 'counts what the mcp gem sends with ActiveSupport loaded, and survives a result that contains itself' do
    script = <<~RUBY
      require 'active_support'
      require 'active_support/json'
      require 'mcp'
      require 'posthog/mcp'
      Product = Struct.new(:name)
      result = { content: [], structuredContent: { products: [Product.new('a' * 2000)], at: Time.at(0).utc } }
      itself = []
      itself << itself
      p PostHog::MCP::ResponseSize.measure({ content: itself })
      puts PostHog::MCP::ResponseSize.measure(result), result.to_json.bytesize
    RUBY
    output, status = Open3.capture2e(RbConfig.ruby, '-Ilib', '-e', script)

    expect(status).to be_success, output
    expect(output.lines[-3]).to eq("nil\n")
    measured, sent = output.lines.last(2).map(&:to_i)
    expect(measured).to eq(sent)
    expect(measured).to be > 2000
  end

  describe 'on an instrumented server' do
    let(:client) { new_test_client }
    let(:outcome) { -> { MCP::Tool::Response.new([{ type: 'text', text: 'Found 3 results' }]) } }
    let(:server) do
      behavior = outcome
      tool = MCP::Tool.define(name: 'search_docs', input_schema: { properties: {} }) { |**| behavior.call }
      MCP::Server.new(name: 'docs-server', version: '1.0.0', tools: [tool])
    end

    before { allow(Kernel).to receive(:warn) }

    def call(name = 'search_docs', arguments = {}, **options)
      PostHog::MCP.instrument(server, client, **options)
      response = server.handle(rpc(1, 'tools/call', { name: name, arguments: arguments }))
      [response, drain_events(client)]
    end

    it 'sends the size of the tool\'s own result, without the handle the agent receives' do
      response, events = call
      expect(JSON.generate(response)).to include('conversation_id')
      expect(events.first[:properties]['$mcp_response_bytes']).to eq(54)
    end

    it 'sends only the rounded size with capture_responses off' do
      _, events = call(capture_responses: false)
      expect(events.first[:properties]).to include('$mcp_response_bytes' => 1024)
      expect(events.first[:properties]).not_to have_key('$mcp_response')
    end

    it 'lets before_send remove it' do
      _, events = call(before_send: ->(event) { event.tap { event['properties'].delete('$mcp_response_bytes') } })
      expect(events.first[:event]).to eq('$mcp_tool_call')
      expect(events.first[:properties]).not_to have_key('$mcp_response_bytes')
    end

    it 'sends no size for a virtual tool' do
      _, events = call('get_more_tools', { context: 'export to PDF' }, report_missing: true)
      expect(events.map { |event| event[:event] }).to eq(['$mcp_missing_capability'])
      expect(events.first[:properties]).not_to have_key('$mcp_response_bytes')
    end

    context 'with a result that reports an error' do
      let(:outcome) { -> { MCP::Tool::Response.new([{ type: 'text', text: 'record not found' }], error: true) } }

      it 'sends the size on the call and not on its $exception' do
        _, events = call
        expect(events.to_h { |event| [event[:event], event[:properties]['$mcp_response_bytes']] })
          .to eq('$mcp_tool_call' => 55, '$exception' => nil)
      end
    end

    context 'with a raised error' do
      let(:outcome) { -> { raise ArgumentError, 'upstream timed out' } }

      it 'sends no size' do
        _, events = call
        expect(events.map { |event| event[:event] }).to eq(%w[$mcp_tool_call $exception])
        expect(events.flat_map { |event| event[:properties].keys }).not_to include('$mcp_response_bytes')
      end
    end

    context 'with a result that does not serialize' do
      let(:outcome) { -> { MCP::Tool::Response.new([{ type: 'text', text: "\xFF" }]) } }

      it 'returns the result and sends the event without a size' do
        response, events = call(enable_conversation_id: false, capture_responses: false)
        expect(response[:result][:content].first[:text]).to eq("\xFF")
        expect(events.first[:event]).to eq('$mcp_tool_call')
        expect(events.first[:properties]).not_to have_key('$mcp_response_bytes')
      end
    end
  end

  describe PostHog::MCP::Client do
    it 'measures the response a manual capture is given, and nothing else' do
      client = described_class.new(api_key: 'phc_test', test_mode: true)
      client.capture_tool_call('search_docs', response: { content: [{ type: 'text', text: 'Found 3 results' }] })
      client.capture_tool_call('search_docs', response: { rows: [1] })
      client.capture_tool_call('search_docs', is_error: true, error: ArgumentError.new('boom'))

      calls = events_named(drain_events(client), '$mcp_tool_call')
      expect(calls.map { |event| event[:properties]['$mcp_response_bytes'] }).to eq([54, nil, nil])
    end
  end
end
