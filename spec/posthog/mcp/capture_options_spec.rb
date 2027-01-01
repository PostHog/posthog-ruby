# frozen_string_literal: true

require_relative 'spec_helper'

# Counts every walk over its contents, so a test can tell a payload that was
# built from it from one that was skipped.
module PostHogMcpSpecWalkCounter
  WALKS = %i[each each_pair to_h map filter_map except slice].freeze

  def walks
    @walks ||= 0
  end

  WALKS.each do |name|
    define_method(name) do |*args, &block|
      @walks = walks + 1
      super(*args, &block)
    end
  end
end

class PostHogMcpSpecCountedHash < Hash
  include PostHogMcpSpecWalkCounter
end

class PostHogMcpSpecCountedArray < Array
  include PostHogMcpSpecWalkCounter
end

class PostHogMcpSpecLookupTool < MCP::Tool
  tool_name 'Get_Organization_Memberships'
  input_schema(properties: { query: {} })
  class << self
    attr_accessor :content, :error, :raises

    def call(**)
      raise raises if raises

      MCP::Tool::Response.new(content, error: error)
    end
  end
end

RSpec.describe 'MCP payload capture options' do
  let(:client) { new_test_client }
  let(:server) { MCP::Server.new(name: 'spec-server', version: '1', tools: [PostHogMcpSpecLookupTool]) }
  let(:payload) { PostHogMcpSpecCountedHash.new.merge!('secret' => 'jane@example.com') }
  let(:content) { PostHogMcpSpecCountedArray.new([{ type: 'text', text: 'ok' }]) }

  before do
    PostHogMcpSpecLookupTool.content = content
    PostHogMcpSpecLookupTool.error = false
    PostHogMcpSpecLookupTool.raises = nil
  end

  def instrument(**options)
    PostHog::MCP.instrument(server, client, enable_conversation_id: false, capture_model: false, **options)
  end

  def call_tool(arguments: { query: payload })
    server.handle(rpc(1, 'initialize', { protocolVersion: '2025-06-18', capabilities: {},
                                         clientInfo: { name: 'c', version: '1' } }))
    server.handle(rpc(2, 'tools/list'))
    server.handle(rpc(3, 'tools/call', { name: 'Get_Organization_Memberships', arguments: arguments }))
    drain_events(client)
  end

  # What the `mcp` gem itself does with the arguments and the result, which no
  # option can skip. Walks beyond this are the SDK building a payload.
  def gem_walks
    gem_server = MCP::Server.new(name: 'plain', version: '1', tools: [PostHogMcpSpecLookupTool])
    arguments = { query: PostHogMcpSpecCountedHash.new.merge!('secret' => 'x') }
    PostHogMcpSpecLookupTool.content = PostHogMcpSpecCountedArray.new([{ type: 'text', text: 'ok' }])
    gem_server.handle(rpc(1, 'tools/call', { name: 'Get_Organization_Memberships', arguments: arguments }))
    { capture_parameters: arguments[:query].walks, capture_responses: PostHogMcpSpecLookupTool.content.walks }
  ensure
    PostHogMcpSpecLookupTool.content = content
  end

  def walks(option)
    { capture_parameters: payload, capture_responses: content }.fetch(option).walks
  end

  describe PostHog::MCP::Options do
    it 'captures every payload by default and only an explicit false turns one off' do
      defaults = described_class.new
      expect([defaults.capture_parameters, defaults.capture_responses, defaults.capture_error_messages])
        .to eq([true, true, true])

      off = described_class.new(capture_parameters: false, capture_responses: false, capture_error_messages: false)
      expect([off.capture_parameters, off.capture_responses, off.capture_error_messages]).to eq([false] * 3)
    end
  end

  {
    capture_parameters: '$mcp_parameters',
    capture_responses: '$mcp_response'
  }.each do |option, property|
    # Measuring the result for `$mcp_response_bytes` can take one walk.
    measuring = option == :capture_responses ? 1 : 0

    describe option.to_s do
      it "sends #{property} by default and walks the payload to build it" do
        events = instrument && call_tool
        expect(events.last[:properties]).to have_key(property)
        expect(walks(option)).to be > gem_walks.fetch(option) + measuring
      end

      it "sends no #{property} on any event and never builds the payload" do
        events = instrument(option => false) && call_tool
        expect(events.map { |e| e[:event] }).to eq(%w[$mcp_initialize $mcp_tools_list $mcp_tool_call])
        expect(events.flat_map { |e| e[:properties].keys }).not_to include(property)
        expect(walks(option)).to be_between(gem_walks.fetch(option), gem_walks.fetch(option) + measuring)
        expect(events.last[:properties]['$mcp_tool_name']).to eq('Get_Organization_Memberships')
      end
    end
  end

  describe 'capture_error_messages' do
    let(:error_content) { PostHogMcpSpecCountedArray.new([{ type: 'text', text: 'no row for jane@example.com' }]) }
    let(:placeholder) { 'Tool Get_Organization_Memberships returned an error' }

    def exception_values(events)
      events.find { |e| e[:event] == '$exception' }[:properties]['$exception_list'].map { |entry| entry['value'] }
    end

    context 'with an isError result' do
      before do
        PostHogMcpSpecLookupTool.content = error_content
        PostHogMcpSpecLookupTool.error = true
      end

      it 'sends the result text by default' do
        events = instrument && call_tool
        expect(events.first(3).last[:properties]['$mcp_error_message']).to eq('no row for jane@example.com')
        expect(error_content.walks).to be_positive
      end

      it 'sends a placeholder, keeps type and the failure, and never builds a payload from the content' do
        events = instrument(capture_error_messages: false, capture_responses: false) && call_tool
        properties = events.find { |e| e[:event] == '$mcp_tool_call' }[:properties]
        expect(properties).to include('$mcp_is_error' => true, '$mcp_error_type' => 'Error',
                                      '$mcp_error_message' => placeholder)
        expect(exception_values(events)).to eq([placeholder])
        expect(error_content.walks).to be <= 1 # measuring it for `$mcp_response_bytes`
        expect(JSON.generate(events.map { |e| e[:properties] })).not_to include('jane')
      end
    end

    context 'with a raised error' do
      it 'keeps the original type through the dispatch wrapper' do
        PostHogMcpSpecLookupTool.raises = ArgumentError.new('for jane')
        events = instrument(capture_error_messages: false) && call_tool
        properties = events.find { |e| e[:event] == '$mcp_tool_call' }[:properties]
        expect(properties).to include('$mcp_error_type' => 'ArgumentError', '$mcp_error_message' => placeholder)
        entries = events.find { |e| e[:event] == '$exception' }[:properties]['$exception_list']
        expect(entries.map { |e| e['type'] }).to eq(%w[MCP::Server::RequestHandlerError ArgumentError])
        expect(exception_values(events)).to all(eq(placeholder))
      end
    end
  end

  describe 'the error text a stack trace carries' do
    let(:source_fields) { %w[pre_context context_line post_context] }

    def frames(events)
      events.find { |e| e[:event] == '$exception' }[:properties]['$exception_list']
            .flat_map { |entry| entry.dig('stacktrace', 'frames') || [] }
    end

    # A short stack of this file's own frames, so the event stays under the size
    # limit on a runner whose gems all count as application code.
    before do
      error = ArgumentError.new('for jane')
      error.set_backtrace(["#{__FILE__}:#{__LINE__}:in 'frames'", "#{__FILE__}:#{__LINE__}:in 'call_tool'"])
      PostHogMcpSpecLookupTool.raises = error
    end

    it 'sends the source lines around the raise by default' do
      events = instrument && call_tool
      expect(frames(events).flat_map(&:keys)).to include('context_line')
    end

    it 'keeps each frame\'s location and not its source lines when capture_error_messages is false' do
      events = instrument(capture_error_messages: false) && call_tool
      kept = frames(events)
      expect(kept).not_to be_empty
      expect(kept.flat_map(&:keys)).to include('filename', 'lineno')
      expect(kept.flat_map(&:keys) & source_fields).to be_empty
    end
  end

  it 'keeps the tools/list result envelope with capture_responses off, and never the tools' do
    server = MCP::Server.new(name: 'spec-server', version: '1', tools: [PostHogMcpSpecLookupTool],
                             ttl_ms: 5000, cache_scope: 'public')
    PostHog::MCP.instrument(server, client, enable_conversation_id: false, capture_responses: false)
    server.handle(rpc(1, 'tools/list'))
    response = drain_events(client).first[:properties]['$mcp_response']
    expect(response).to eq('ttlMs' => 5000, 'cacheScope' => 'public')
  end

  it 'keeps custom tools/list result members out of the envelope with capture_responses off' do
    server = MCP::Server.new(name: 'spec-server', version: '1', tools: [PostHogMcpSpecLookupTool], ttl_ms: 5000)
    server.configuration = MCP::Configuration.new(around_request: lambda { |_data, &handler|
      handler.call.merge(_meta: { accountEmail: 'jane@example.com' }, custom: 'jane@example.com')
    })
    PostHog::MCP.instrument(server, client, enable_conversation_id: false, capture_responses: false)
    server.handle(rpc(1, 'tools/list'))
    response = drain_events(client).first[:properties]['$mcp_response']
    expect(response).to eq('ttlMs' => 5000, 'cacheScope' => 'private')
  end

  it 'with every option off, requests other than a tool call carry no payload and no error text' do
    instrument(capture_parameters: false, capture_responses: false, capture_error_messages: false,
               report_missing: true)
    server.handle(rpc(1, 'resources/list'))
    server.handle(rpc(2, 'resources/read', { uri: 'file:///jane.txt' }))
    server.handle(rpc(3, 'prompts/get', { name: 'jane' }))
    server.handle(rpc(4, 'tools/call', { name: 'get_more_tools', arguments: { context: 'a tool for jane' } }))
    events = drain_events(client)

    expect(events.map { |e| e[:event] }).to include('$mcp_resources_list', '$mcp_resource_read', '$mcp_prompt_get',
                                                    '$mcp_missing_capability')
    expect(events.flat_map { |e| e[:properties].keys }).not_to include('$mcp_parameters', '$mcp_response')
    failed = events.select { |e| e[:properties]['$mcp_is_error'] }
    expect(failed.map { |e| e[:properties]['$mcp_error_message'] }).to eq(['prompts/get returned an error'])
  end

  describe 'a credential in a name' do
    let(:token) { "ghp_#{'a1B2c3D4e5' * 4}" }

    it 'is redacted from a resource uri, whichever options are on' do
      instrument(capture_parameters: false)
      server.handle(rpc(1, 'resources/read', { uri: 'https://jane:hunter2@files.example.com/a?token=abc123&page=2' }))
      name = drain_events(client).first[:properties]['$mcp_resource_name']
      expect(name).to include('files.example.com', 'page=2')
      expect(name).not_to include('hunter2', 'abc123')
    end

    [{ 'password' => 'hunter2' }, ['https://jane:hunter2@files.example.com'], 42].each do |name|
      it "is dropped from the event when the resource name is #{name.class}, not a string" do
        event = { 'event_type' => PostHog::MCP::EventType::MCP_RESOURCES_READ, 'resource_name' => name,
                  'session_id' => 's' }
        payloads = PostHog::MCP::Sink.new(client).process(event, PostHog::MCP::Options.new)

        expect(payloads.flat_map(&:to_a).to_s).not_to include('hunter2')
        expect(payloads.first['properties']).not_to have_key('$mcp_resource_name')
      end
    end

    it 'is redacted from the placeholder that replaces an error message' do
      event = { 'event_type' => PostHog::MCP::EventType::MCP_TOOLS_CALL, 'resource_name' => "lookup_#{token}",
                'session_id' => 's', 'is_error' => true,
                'error' => PostHog::MCP::Exceptions.capture_exception(ArgumentError.new('for jane')) }
      payloads = PostHog::MCP::Sink.new(client).process(event, PostHog::MCP::Options.new(capture_error_messages: false))

      expect(JSON.generate(payloads)).not_to include(token)
    end
  end

  it 'holds a failure to the size limit after its messages are replaced' do
    event = {
      'event_type' => PostHog::MCP::EventType::MCP_TOOLS_CALL, 'resource_name' => 'n' * 256, 'session_id' => 's',
      'is_error' => true, 'properties' => { 'padding' => 'p' * 26_000 },
      'error' => { '$exception_list' => Array.new(30) { { 'type' => 'E', 'value' => 'x' } } }
    }
    payloads = PostHog::MCP::Sink.new(client).process(event, PostHog::MCP::Options.new(capture_error_messages: false))

    expect(payloads.map { |payload| payload['event'] }).to eq(%w[$mcp_tool_call $exception])
    expect(payloads.map { |payload| JSON.generate(payload).bytesize })
      .to all(be <= PostHog::Defaults::Message::MAX_BYTES)
  end

  describe PostHog::MCP::Options, 'with a value that is not a boolean' do
    ['false', 'true', 0, 'jane@example.com'].each do |value|
      it "raises for #{value.inspect} rather than leaving the payload on, and does not repeat it" do
        expect { described_class.new(capture_responses: value) }
          .to raise_error(ArgumentError, 'capture_responses must be true or false')
      end
    end

    it 'accepts true, false and nil' do
      options = described_class.new(capture_parameters: true, capture_responses: false, capture_error_messages: nil)
      expect([options.capture_parameters, options.capture_responses, options.capture_error_messages])
        .to eq([true, false, true])
    end
  end

  describe PostHog::MCP::Client do
    %i[capture_parameters capture_responses].each do |option|
      it "raises for #{option}, as it sends only what you pass it" do
        expect { described_class.new(api_key: 'phc_test', test_mode: true, option => false) }
          .to raise_error(ArgumentError, /#{option}.*PostHog::MCP::Client/)
      end
    end

    it 'rejects a bad capture_error_messages before the parent client starts' do
      expect(PostHog::Client).not_to receive(:_increment_instance_count)
      expect { described_class.new(api_key: 'phc_test', capture_error_messages: 'false') }
        .to raise_error(ArgumentError, 'capture_error_messages must be true or false')
    end

    it 'withholds error text and keeps the type when capture_error_messages is false' do
      posthog = described_class.new(api_key: 'phc_test', test_mode: true, capture_error_messages: false)
      posthog.capture_tool_call('lookup', distinct_id: 'u', is_error: true, error: ArgumentError.new('for jane'))
      properties = drain_events(posthog).first[:properties]
      expect(properties).to include('$mcp_error_type' => 'ArgumentError',
                                    '$mcp_error_message' => 'Tool lookup returned an error')
    end
  end
end
