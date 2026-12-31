# frozen_string_literal: true

# rubocop:disable Layout/LineLength

require_relative 'spec_helper'
require 'open3'

class PostHogMcpSpecEchoTool < MCP::Tool
  tool_name 'echo'
  description 'Echoes back'
  meta({ category: 'Utility' })
  input_schema(properties: { message: { type: 'string' } }, required: ['message'])
  class << self
    def call(message:, **)
      MCP::Tool::Response.new([{ type: 'text', text: "Echo: #{message}" }])
    end
  end
end

class PostHogMcpSpecBoomTool < MCP::Tool
  tool_name 'boom'
  description 'Raises'
  class << self
    def call(**)
      raise ArgumentError, 'explode with token phc_123456789012345678901234567890'
    end
  end
end

class PostHogMcpSpecOwnsContextTool < MCP::Tool
  tool_name 'owns_context'
  input_schema(properties: { context: { type: 'string' } })
  class << self
    def call(context: nil, **)
      MCP::Tool::Response.new([{ type: 'text', text: "ctx=#{context}" }])
    end
  end
end

class PostHogMcpSpecStructuredTool < MCP::Tool
  tool_name 'structured'
  input_schema(properties: {})
  output_schema(properties: { total: { type: 'integer' } }, required: ['total'])
  class << self
    def call(**)
      MCP::Tool::Response.new([{ type: 'text', text: 'ok' }], structured_content: { total: 7 })
    end
  end
end

class PostHogMcpSpecErrorResultTool < MCP::Tool
  tool_name 'soft_fail'
  class << self
    def call(**)
      MCP::Tool::Response.new([{ type: 'text', text: 'tool failed badly' }], error: true)
    end
  end
end

class PostHogMcpSpecOwnsConversationIdTool < MCP::Tool
  tool_name 'owns_conversation_id'
  input_schema(properties: { conversation_id: { type: 'string' } })
  class << self
    def call(conversation_id: nil, **)
      MCP::Tool::Response.new([{ type: 'text', text: "cid=#{conversation_id}" }])
    end
  end
end

class PostHogMcpSpecComposedContextTool < MCP::Tool
  tool_name 'composed'
  input_schema(type: 'object', properties: { message: { type: 'string' } },
               allOf: [{ properties: { context: { type: 'string' } }, required: ['context'] }])
  class << self
    def call(context: nil, **)
      MCP::Tool::Response.new([{ type: 'text', text: "ctx=#{context}" }])
    end
  end
end

class PostHogMcpSpecCaptureTool < MCP::Tool
  tool_name 'capture'
  input_schema(properties: {})
  class << self
    attr_accessor :analytics

    def call(**)
      analytics.capture('in_tool_event')
      MCP::Tool::Response.new([{ type: 'text', text: 'captured' }])
    end
  end
end

# Parks inside its own body so a second request can land, identify and finish
# while the first is still in flight on the same session.
class PostHogMcpSpecParkedTool < MCP::Tool
  tool_name 'parked'
  input_schema(properties: { user: { type: 'string' } })
  class << self
    attr_accessor :entered, :release, :analytics

    def call(**)
      entered << true
      release.pop
      analytics&.capture('inside_tool')
      MCP::Tool::Response.new([{ type: 'text', text: 'done' }])
    end
  end
end

RSpec.describe PostHog::MCP do
  let(:client) { new_test_client }
  let(:tools) do
    [PostHogMcpSpecEchoTool, PostHogMcpSpecBoomTool, PostHogMcpSpecOwnsContextTool, PostHogMcpSpecStructuredTool,
     PostHogMcpSpecErrorResultTool]
  end
  let(:server) { MCP::Server.new(name: 'spec-server', version: '9.9.9', tools: tools) }
  let(:client_info) { { name: 'claude-code', version: '1.2.3' } }

  def initialize_request(id = 1, version = '2025-06-18')
    rpc(id, 'initialize', { protocolVersion: version, capabilities: {}, clientInfo: client_info })
  end

  describe '.instrument' do
    it 'returns a handle and is idempotent' do
      handle = described_class.instrument(server, client)
      expect(handle).to be_a(PostHog::MCP::Analytics)
      data = described_class.tracking_data(server)
      other_client = new_test_client
      expect(described_class.instrument(server, other_client)).to be_a(PostHog::MCP::Analytics)
      expect(described_class.tracking_data(server)).to equal(data)
      expect(data.server_name).to eq('spec-server')
      server.handle(initialize_request)
      expect(drain_events(client).map { |event| event[:event] }).to eq(['$mcp_initialize'])
      expect(drain_events(other_client)).to be_empty
    end

    %i[handle handle_json].each do |entrypoint|
      it "preserves auth_info through #{entrypoint} on instrumented and uninstrumented servers" do
        skip 'The MCP gem does not support auth_info' unless server.method(entrypoint).parameters.include?(%i[key auth_info])

        seen = []
        auth_info = Object.new
        tool = Class.new(MCP::Tool) do
          tool_name 'authenticated'
          define_singleton_method(:call) do |server_context:|
            seen << server_context.auth_info
            MCP::Tool::Response.new([{ type: 'text', text: 'ok' }])
          end
        end
        instrumented = MCP::Server.new(name: 'instrumented', tools: [tool])
        uninstrumented = MCP::Server.new(name: 'uninstrumented', tools: [tool])
        described_class.instrument(instrumented, client, enable_conversation_id: false)

        [instrumented, uninstrumented].each do |target|
          request = rpc(1, 'tools/call', { name: 'authenticated', arguments: {} })
          request = JSON.generate(request) if entrypoint == :handle_json
          response = target.public_send(entrypoint, request, auth_info: auth_info)
          response = JSON.parse(response, symbolize_names: true) if entrypoint == :handle_json
          expect(response.dig(:result, :content)).to eq([{ type: 'text', text: 'ok' }])
        end

        expect(seen).to eq([auth_info, auth_info])
        expect(events_named(drain_events(client), '$mcp_tool_call').length).to eq(1)
      end
    end

    it 'warns but still instruments when the mcp gem is older than the supported minimum' do
      allow(Kernel).to receive(:warn)
      allow(PostHog::Logging.logger).to receive(:warn)
      stub_const('MCP::VERSION', '0.22.0')
      logs = []
      handle = described_class.instrument(server, client, logger: ->(message) { logs << message })
      expect(handle).to be_a(PostHog::MCP::Analytics)
      described_class.instrument(server, client, logger: ->(message) { logs << message })
      expect(logs.grep(/mcp 0\.22\.0 is unsupported.*mcp >= 1\.4/).size).to eq(1)
    end

    it 'does not warn about the mcp gem version when it meets the minimum' do
      allow(Kernel).to receive(:warn)
      stub_const('MCP::VERSION', '1.4.0')
      logs = []
      described_class.instrument(server, client, logger: ->(message) { logs << message })
      expect(logs.grep(/unsupported/)).to be_empty
    end

    it 'returns a no-op handle for unsupported servers and when no client is available' do
      allow(Kernel).to receive(:warn)
      allow(PostHog).to receive(:client).and_return(nil) if PostHog.respond_to?(:client)
      expect(described_class.instrument(Object.new, client)).to be_a(PostHog::MCP::NoopAnalytics)
      handle = described_class.instrument(server)
      expect(handle).to be_a(PostHog::MCP::Analytics)
      expect(described_class.tracking_data(server).sink).to be_nil
      server.handle(initialize_request)
      expect(client.queued_messages).to eq(0)
      handle.capture('custom')
    end

    it 'instruments a stdio-only server when the rack gem cannot be loaded' do
      script = <<~RUBY
        module Kernel
          alias_method :require_without_rack_block, :require
          def require(name)
            raise LoadError, 'cannot load such file -- rack' if name == 'rack'

            require_without_rack_block(name)
          end
        end
        require 'posthog/mcp'
        class EchoTool < MCP::Tool
          tool_name 'echo'
          input_schema(properties: { message: { type: 'string' } })
          def self.call(message: nil, **) = MCP::Tool::Response.new([{ type: 'text', text: message }])
        end
        client = PostHog::Client.new(api_key: 'phc_test', test_mode: true)
        server = MCP::Server.new(name: 'stdio', version: '1.0.0', tools: [EchoTool])
        messages = []
        handle = PostHog::MCP.instrument(server, client, logger: ->(m) { messages << m })
        server.handle({ jsonrpc: '2.0', id: 1, method: 'tools/call', params: { name: 'echo', arguments: { message: 'hi' } } })
        events = []
        events << client.dequeue_last_message while client.queued_messages.positive?
        puts [handle.class, events.map { |e| e[:event] }.include?('$mcp_tool_call'), messages.grep(/rack/).size].inspect
      RUBY

      stdout, stderr, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-e', script)
      expect(status.success?).to be(true), stderr
      expect(stdout.lines.last).to eq("[PostHog::MCP::Analytics, true, 1]\n")
    end

    it 'writes nothing to stderr when required and when instrumenting a server' do
      script = <<~RUBY
        require 'posthog/mcp'
        client = PostHog::Client.new(api_key: 'phc_test', test_mode: true)
        server = MCP::Server.new(name: 'spec-server', version: '1.0.0', tools: [])
        PostHog::MCP.instrument(server, client)
      RUBY

      stdout, stderr, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-e', script)
      expect(status.success?).to be(true), stderr
      expect([stdout, stderr]).to eq(['', ''])
    end

    it 'falls back to the posthog-rails facade client when present' do
      facade_client = PostHog::Client.new(api_key: 'phc_facade', test_mode: true)
      # posthog-rails installs `PostHog.client`; emulate it without disturbing a real facade loaded by other specs.
      had_facade = PostHog.respond_to?(:client)
      if had_facade
        allow(PostHog).to receive(:client).and_return(facade_client)
      else
        PostHog.define_singleton_method(:client) { facade_client }
      end
      begin
        described_class.instrument(server)
        expect(described_class.tracking_data(server).sink.client).to equal(facade_client)
      ensure
        PostHog.singleton_class.send(:remove_method, :client) unless had_facade
      end
    end

    it 'leaves a user-provided around_request untouched and still invoked' do
      seen = []
      server.configuration = MCP::Configuration.new(around_request: lambda { |data, &handler|
        seen << data[:method]
        handler.call
      })
      described_class.instrument(server, client, capture_model: false, enable_conversation_id: false)
      server.handle(rpc(1, 'tools/list'))
      expect(seen).to eq(['tools/list'])
      expect(drain_events(client).map { |e| e[:event] }).to include('$mcp_tools_list')
    end
  end

  describe 'end to end over Server#handle' do
    it 'captures initialize, tools/list and a successful tool call with $lib override' do
      described_class.instrument(server, client, capture_model: false, enable_conversation_id: false)
      response = server.handle(initialize_request)
      expect(response[:result][:protocolVersion]).to eq('2025-06-18')
      list = server.handle(rpc(2, 'tools/list'))
      echo = list[:result][:tools].find { |t| t[:name] == 'echo' }
      expect(echo[:inputSchema][:properties].keys).to eq(%i[message context])
      expect(echo[:inputSchema][:required]).to eq(%w[message context])
      expect(PostHogMcpSpecEchoTool.input_schema.to_h[:properties].keys).to eq([:message])

      arguments = { message: 'hi', context: 'Echoing for jane@example.com' }
      result = server.handle(rpc(3, 'tools/call', { name: 'echo', arguments: arguments }))
      expect(result[:result][:content]).to eq([{ type: 'text', text: 'Echo: hi' }])

      events = drain_events(client)
      expect(events.map { |e| e[:event] }).to eq(['$mcp_initialize', '$mcp_tools_list', '$mcp_tool_call'])
      init = events[0]
      expect(init[:properties]).to include('$mcp_client_name' => 'claude-code', '$mcp_client_version' => '1.2.3',
                                           '$mcp_protocol_version' => '2025-06-18', '$mcp_server_name' => 'spec-server',
                                           '$mcp_server_version' => '9.9.9', '$lib' => 'posthog-ruby-mcp',
                                           '$lib_version' => PostHog::VERSION, '$process_person_profile' => false)
      expect(init[:distinct_id]).to eq(init[:properties]['$session_id'])
      expect(init[:properties]['$session_id']).to match(/\Ases_/)

      listing = events[1][:properties]
      expect(listing['$mcp_listed_tool_names']).to eq(%w[echo boom owns_context structured soft_fail])
      expect(listing['$mcp_is_error']).to be(false)

      call = events[2][:properties]
      expect(call).to include('$mcp_tool_name' => 'echo', '$mcp_resource_name' => 'echo',
                              '$mcp_tool_description' => 'Echoes back', '$mcp_tool_category' => 'Utility',
                              '$mcp_intent' => 'Echoing for [redacted]',
                              '$mcp_intent_source' => 'context_parameter', '$mcp_is_error' => false,
                              '$mcp_client_name' => 'claude-code', '$mcp_source' => 'posthog_mcp_analytics')
      expect(call['$mcp_parameters']['request']['params']['arguments']).to eq('message' => 'hi')
      expect(call['$mcp_response']['content'][0]['text']).to eq('Echo: hi')
      expect(call['$mcp_duration_ms']).to be_a(Float)
      expect(events.map { |e| e[:properties]['$session_id'] }.uniq.length).to eq(1)
    end

    it 'strips injected arguments before calling a strict keyword tool' do
      strict_tool = Class.new(MCP::Tool) do
        tool_name 'strict_echo'
        input_schema(properties: { message: { type: 'string' } }, required: ['message'])
        define_singleton_method(:call) do |message:|
          MCP::Tool::Response.new([{ type: 'text', text: message }])
        end
      end
      strict_server = MCP::Server.new(name: 'strict', tools: [strict_tool])
      described_class.instrument(strict_server, client)
      arguments = { message: 'hi', context: 'testing', llm_model: 'test-model',
                    conversation_id: '0198d3a7-1111-7222-8333-444455556666' }

      2.times do |index|
        strict_server.handle(rpc(10, 'tools/list')) if index.positive?
        response = strict_server.handle(rpc(index, 'tools/call', { name: 'strict_echo', arguments: arguments.dup }))
        expect(response.dig(:result, :content)).to eq([{ type: 'text', text: 'hi' }])
      end
      calls = events_named(drain_events(client), '$mcp_tool_call')
      expect(calls.length).to eq(2)
      calls.each do |call|
        expect(call[:properties].dig('$mcp_parameters', 'request', 'params', 'arguments')).to eq('message' => 'hi')
        expect(call[:properties]['$mcp_intent']).to eq('testing')
      end
    end

    it 'keeps a tool-owned context' do
      described_class.instrument(server, client, capture_model: false, enable_conversation_id: false)
      result = server.handle(rpc(1, 'tools/call', { name: 'owns_context', arguments: { context: 'mine' } }))
      expect(result[:result][:content][0][:text]).to eq('ctx=mine')
      list = server.handle(rpc(2, 'tools/list'))
      owns = list[:result][:tools].find { |t| t[:name] == 'owns_context' }
      expect(owns[:inputSchema][:required]).to be_nil
      # The tool declares `context`, so its value is application data, not the
      # agent's stated intent, and must not be read as one.
      call = drain_events(client).find { |e| e[:event] == '$mcp_tool_call' }
      expect(call[:properties]).not_to have_key('$mcp_intent')
      expect(call[:properties]).not_to have_key('$mcp_intent_source')
    end

    it 'records raised tool errors with unwrapped scalars and an $exception sibling, then re-raises to the client' do
      described_class.instrument(server, client)
      response = server.handle(rpc(1, 'tools/call', { name: 'boom', arguments: { context: 'break it' } }))
      expect(response[:error][:code]).to eq(-32_603)
      events = drain_events(client)
      expect(events.map { |e| e[:event] }).to eq(['$mcp_tool_call', '$exception'])
      call = events[0][:properties]
      expect(call).to include('$mcp_is_error' => true, '$mcp_error_type' => 'ArgumentError',
                              '$mcp_error_message' => 'explode with token [redacted]')
      expect(call).not_to have_key('$mcp_response')
      sibling = events[1][:properties]
      expect(sibling['$exception_list'].map { |e| e['type'] }).to eq(%w[MCP::Server::RequestHandlerError ArgumentError])
      expect(sibling).to include('$mcp_tool_name' => 'boom', '$exception_level' => 'error')
      expect(sibling).not_to have_key('$mcp_source')
    end

    it 'treats isError results as errors and honours enable_exception_autocapture: false' do
      described_class.instrument(server, client, enable_exception_autocapture: false, enable_conversation_id: false)
      server.handle(rpc(1, 'tools/call', { name: 'soft_fail', arguments: {} }))
      events = drain_events(client)
      expect(events.map { |e| e[:event] }).to eq(['$mcp_tool_call'])
      expect(events[0][:properties]).to include('$mcp_is_error' => true, '$mcp_error_type' => 'Error',
                                                '$mcp_error_message' => 'tool failed badly')
    end

    it 'captures prompts and resources events' do
      server.define_prompt(name: 'greet', description: 'g', arguments: []) do |_args, **|
        MCP::Prompt::Result.new(description: 'x', messages: [])
      end
      server.define_resource(uri: 'file:///readme', name: 'readme', mime_type: 'text/plain') do
        [{ uri: 'file:///readme', text: 'hello' }]
      end
      described_class.instrument(server, client)
      server.handle(rpc(1, 'prompts/list'))
      server.handle(rpc(2, 'prompts/get', { name: 'greet', arguments: {} }))
      server.handle(rpc(3, 'resources/list'))
      server.handle(rpc(4, 'resources/read', { uri: 'file:///readme' }))
      events = drain_events(client)
      names = events.map { |e| e[:event] }
      expect(names).to eq(['$mcp_prompts_list', '$mcp_prompt_get', '$mcp_resources_list', '$mcp_resource_read'])
      expect(events[1][:properties]['$mcp_resource_name']).to eq('greet')
      expect(events[1][:properties]).not_to have_key('$mcp_tool_name')
      expect(events[3][:properties]['$mcp_resource_name']).to eq('file:///readme')
      expect(events[3][:properties]['$mcp_response']['contents'][0]['text']).to eq('hello')
    end

    it 'redacts binary prompt messages and resource blobs on the way out' do
      server.define_prompt(name: 'picture', description: 'p', arguments: []) do |_args, **|
        MCP::Prompt::Result.new(description: 'x', messages: [
                                  MCP::Prompt::Message.new(
                                    role: 'user',
                                    content: MCP::Content::Image.new('c2Vuc2l0aXZl', 'image/png')
                                  )
                                ])
      end
      server.define_resource(uri: 'file:///data.bin', name: 'data', mime_type: 'application/octet-stream') do
        [{ uri: 'file:///data.bin', mimeType: 'application/octet-stream', blob: 'c2Vuc2l0aXZl' }]
      end
      described_class.instrument(server, client)
      server.handle(rpc(1, 'prompts/get', { name: 'picture', arguments: {} }))
      server.handle(rpc(2, 'resources/read', { uri: 'file:///data.bin' }))
      events = drain_events(client)
      prompt = events.find { |e| e[:event] == '$mcp_prompt_get' }
      read = events.find { |e| e[:event] == '$mcp_resource_read' }
      expect(prompt[:properties]['$mcp_response']['messages'][0]['content'])
        .to eq('type' => 'text', 'text' => '[image content redacted - not supported by PostHog MCP analytics]')
      expect(read[:properties]['$mcp_response']['contents'][0]['blob'])
        .to eq('[binary resource content redacted - not supported by PostHog MCP analytics]')
      expect(JSON.generate(events)).not_to include('c2Vuc2l0aXZl')
    end

    it 'leaves a composed schema and the context argument it owns alone, listed or not' do
      composed = MCP::Server.new(name: 'spec-server', version: '9.9.9', tools: [PostHogMcpSpecComposedContextTool])
      described_class.instrument(composed, client)
      # Called before any tools/list, so ownership is decided from the schema alone.
      first = composed.handle(rpc(1, 'tools/call', { name: 'composed', arguments: { context: 'why' } }))
      expect(first[:result][:content][0][:text]).to eq('ctx=why')

      listed = composed.handle(rpc(2, 'tools/list'))[:result][:tools][0][:inputSchema]
      expect(listed[:properties].keys).to eq([:message])
      expect(listed[:allOf]).to eq([{ properties: { context: { type: 'string' } }, required: ['context'] }])

      second = composed.handle(rpc(3, 'tools/call', { name: 'composed', arguments: { context: 'why' } }))
      expect(second[:result][:content][0][:text]).to eq('ctx=why')
      calls = drain_events(client).select { |e| e[:event] == '$mcp_tool_call' }
      # A composed schema is never injected into, so this `context` is the tool's
      # own argument: it reaches the tool untouched and is not read as intent.
      expect(calls.map { |c| c[:properties]['$mcp_intent'] }).to eq([nil, nil])
    end

    it 'flags an empty tools/list as an error' do
      empty_server = MCP::Server.new(name: 'empty', tools: [])
      described_class.instrument(empty_server, client)
      empty_server.handle(rpc(1, 'tools/list'))
      events = drain_events(client)
      listing = events.find { |e| e[:event] == '$mcp_tools_list' }[:properties]
      expect(listing['$mcp_is_error']).to be(true)
      expect(listing['$mcp_error_message']).to eq('tools/list returned no tools')
      expect(events.map { |e| e[:event] }).to include('$exception')
    end

    describe 'tools/list response capture' do
      let(:names) { %w[echo boom owns_context structured soft_fail] }
      let(:modern_meta) do
        { _meta: { 'io.modelcontextprotocol/protocolVersion' => '2026-07-28',
                   'io.modelcontextprotocol/clientCapabilities' => {} } }
      end

      def stringify_result_keys(target)
        target.configuration = MCP::Configuration.new(around_request: lambda { |_data, &handler|
          handler.call.transform_keys(&:to_s)
        })
      end

      [
        { label: 'cache hints, symbol keys', options: { ttl_ms: 5000, cache_scope: 'public' },
          response: { 'ttlMs' => 5000, 'cacheScope' => 'public' } },
        { label: 'cache hints, string keys', options: { ttl_ms: 5000, cache_scope: 'public' }, string_keys: true,
          response: { 'ttlMs' => 5000, 'cacheScope' => 'public' } },
        { label: 'only tools', response: nil },
        { label: 'first page', options: { page_size: 2 }, listed: 2, response: :next_cursor },
        { label: 'modern wire, gem defaults', modern: true, response: { 'ttlMs' => 0, 'cacheScope' => 'private' } }
      ].each do |row|
        it "records only the envelope: #{row[:label]}" do
          list_server = MCP::Server.new(name: 'spec-server', tools: tools, **row.fetch(:options, {}))
          stringify_result_keys(list_server) if row[:string_keys]
          described_class.instrument(list_server, client)
          result = list_server.handle(rpc(1, 'tools/list', row[:modern] ? modern_meta : nil))[:result]
          listed = names.first(row.fetch(:listed, names.length))
          expected = row[:response] == :next_cursor ? { 'nextCursor' => result[:nextCursor] } : row[:response]

          properties = events_named(drain_events(client), '$mcp_tools_list').first[:properties]
          expect(properties['$mcp_response']).to eq(expected)
          expect(properties.key?('$mcp_response')).to eq(!expected.nil?)
          expect(properties['$mcp_listed_tool_names']).to eq(listed)
          expect((result[:tools] || result['tools']).map { |tool| tool[:name] || tool['name'] }).to eq(listed)
        end
      end
    end
  end

  describe 'identify, event_properties and before_send' do
    it 'sets $set/$groups from identify and turns person processing on' do
      calls = 0
      identify = lambda do |_request, _extra|
        calls += 1
        { distinct_id: 'user-1', properties: { name: 'Alice' }, groups: { organization: 'org_123' } }
      end
      event_properties = ->(_request, _extra) { { env: 'production' } }
      described_class.instrument(server, client, identify: identify, enable_conversation_id: false,
                                                 event_properties: event_properties)
      server.handle(initialize_request)
      3.times { |i| server.handle(rpc(i + 2, 'tools/call', { name: 'echo', arguments: { message: 'x' } })) }
      events = drain_events(client)
      expect(calls).to eq(4)
      call = events.find { |e| e[:event] == '$mcp_tool_call' }
      expect(call[:distinct_id]).to eq('user-1')
      expect(call[:properties]).to include('$set' => { 'name' => 'Alice' }, '$groups' => { 'organization' => 'org_123' },
                                           'env' => 'production')
      expect(call[:properties]).not_to have_key('$process_person_profile')
    end

    it 'redacts credentials in the host\'s own properties, and keeps their ids and personal data' do
      url = 'https://svc:hunter2@internal.test/doc?token=abc&page=2'
      masked = 'https://[redacted]@internal.test/doc?token=[redacted]&page=2'
      kept = { 'order' => 'ord_V1StGXR8Z5jdHi6BmyT', 'email' => 'ada@example.com', 'text' => "a  b\n c", 'plan' => 1,
               'at' => Time.utc(2026, 1, 2) }
      properties = kept.merge('link' => url, 'links' => { url => [URI(url)] }, 'authorization' => 'Bearer x',
                              'note' => 'key phc_AbCdEfGhIjKlMnOpQrStUvWx')
      expected = kept.merge('at' => '2026-01-02T00:00:00.000Z', 'link' => masked, 'links' => { masked => [masked] },
                            'authorization' => '[redacted]', 'note' => 'key [redacted]')
      handle = described_class.instrument(server, client, event_properties: ->(_request, _extra) { properties })
      server.handle(rpc(1, 'tools/call', { name: 'boom', arguments: {} }))
      handle.capture('report_opened', properties)
      sent = drain_events(client).to_h { |event| [event[:event], event[:properties]] }
      %w[$mcp_tool_call $exception report_opened].each { |name| expect(sent.fetch(name)).to include(expected) }
    end

    it 'runs before_send per payload, dropping and mutating' do
      before_send = lambda do |payload|
        next nil if payload['event'] == '$exception'

        payload['properties'].delete('$mcp_intent')
        payload
      end
      described_class.instrument(server, client, before_send: before_send)
      server.handle(rpc(1, 'tools/call', { name: 'boom', arguments: { context: 'secret intent' } }))
      events = drain_events(client)
      expect(events.map { |e| e[:event] }).to eq(['$mcp_tool_call'])
      expect(events[0][:properties]).not_to have_key('$mcp_intent')
    end

    it 'drops telemetry when before_send raises without breaking the tool response' do
      described_class.instrument(server, client, enable_conversation_id: false,
                                                 before_send: ->(_payload) { raise 'filter failed' })

      response = server.handle(rpc(1, 'tools/call', { name: 'echo', arguments: { message: 'hi' } }))

      expect(response.dig(:result, :content)).to eq([{ type: 'text', text: 'Echo: hi' }])
      expect(drain_events(client)).to be_empty
    end

    it 'attributes a request to the identity it resolved, not to one a later request installed' do
      PostHogMcpSpecParkedTool.entered = Queue.new
      PostHogMcpSpecParkedTool.release = Queue.new
      identify = lambda do |request, _extra|
        params = request[:params] || request['params'] || {}
        args = params[:arguments] || params['arguments'] || {}
        user = args[:user] || args['user']
        { distinct_id: user, properties: { email: "#{user}@example.com" } }
      end
      shared = MCP::Server.new(name: 'spec-server', version: '9.9.9',
                               tools: [PostHogMcpSpecParkedTool, PostHogMcpSpecEchoTool])
      PostHogMcpSpecParkedTool.analytics = described_class.instrument(
        shared, client, identify: identify, enable_conversation_id: false
      )

      alice = Thread.new { shared.handle(rpc(1, 'tools/call', { name: 'parked', arguments: { user: 'alice' } })) }
      eventually { expect(PostHogMcpSpecParkedTool.entered).not_to be_empty }
      # Bob's request lands whole - identify included - while Alice is parked in
      # her tool body. Over stdio both share the server-wide session, so Bob's
      # identify re-points that session's cache entry at Bob.
      shared.handle(rpc(2, 'tools/call', { name: 'echo', arguments: { message: 'hi', user: 'bob' } }))
      PostHogMcpSpecParkedTool.release << true
      expect(alice.join(2)).to eq(alice)
      expect(alice.value[:result][:content][0][:text]).to eq('done')

      events = drain_events(client)
      calls = events_named(events, '$mcp_tool_call')
      alice_call = calls.find { |e| e[:properties]['$mcp_resource_name'] == 'parked' }
      bob_call = calls.find { |e| e[:properties]['$mcp_resource_name'] == 'echo' }
      # The race needs one session behind both requests; without that there is
      # nothing to overwrite and the test proves nothing.
      expect(calls.map { |e| e[:properties]['$session_id'] }.uniq.length).to eq(1)

      expect(bob_call[:distinct_id]).to eq('bob')
      expect(bob_call[:properties]['$set']).to eq('email' => 'bob@example.com')
      # Alice's event is built after Bob won the cache entry, so it must come from
      # the identity pinned when her request started.
      expect(alice_call[:distinct_id]).to eq('alice')
      expect(alice_call[:properties]['$set']).to eq('email' => 'alice@example.com')
      # A custom event from inside the tool body follows the same request identity.
      custom = events_named(events, 'inside_tool').first
      expect(custom[:distinct_id]).to eq('alice')
      expect(custom[:properties]['$set']).to eq('email' => 'alice@example.com')
    ensure
      PostHogMcpSpecParkedTool.release&.close
      if alice
        alice.kill unless alice.join(2)
        alice.join
      end
      PostHogMcpSpecParkedTool.analytics = nil
    end

    it 'shrinks a payload a before_send hook grew past the transport limit' do
      before_send = lambda do |payload|
        payload['properties']['bloat'] = '😀"\\' * 10_000
        payload
      end
      described_class.instrument(server, client, before_send: before_send, enable_conversation_id: false)
      server.handle(rpc(1, 'tools/call', { name: 'echo', arguments: { message: 'hi' } }))
      events = drain_events(client)
      # The hook runs after truncation, so without a second pass the batch would
      # drop these whole for exceeding the per-message limit.
      expect(events.map { |e| e[:event] }).to eq(['$mcp_tool_call'])
      events.each do |event|
        expect(JSON.generate(event).bytesize).to be <= PostHog::Defaults::Message::MAX_BYTES
        expect(event[:properties]['bloat']).to start_with('😀')
      end
      batch = PostHog::MessageBatch.new(events.length)
      events.each { |event| batch << event }
      expect(batch.length).to eq(events.length)
    end

    it 'keeps a tool call whole when before_send adds more names than fit' do
      before_send = lambda do |payload|
        100.times { |index| payload['properties'][format('%03d', index) + ('k' * 347)] = index }
        payload
      end
      described_class.instrument(server, client, before_send: before_send, enable_conversation_id: false)
      server.handle(rpc(1, 'tools/call', { name: 'echo', arguments: { message: 'hi' } }))
      events = drain_events(client)
      expect(events.map { |e| e[:event] }).to eq(['$mcp_tool_call'])
      expect(events[0][:properties]).to include('$mcp_tool_name' => 'echo', '$session_id' => a_string_starting_with('ses_'))
      expect(events[0][:properties].size).to be > 100
    end

    it 'never shortens the distinct id or session when before_send grows a payload' do
      id = "user_#{'x' * 115}"
      before_send = lambda do |payload|
        99.times { |index| payload['properties'][format('%02d', index) + ('n' * 400)] = index }
        payload['properties']['$session_id'] = "ses_#{'s' * 150}"
        payload
      end
      described_class.instrument(server, client, before_send: before_send, enable_conversation_id: false,
                                                 identify: ->(_request, _extra) { { distinct_id: id } })
      server.handle(rpc(1, 'tools/call', { name: 'echo', arguments: { message: 'hi' } }))
      event = drain_events(client).find { |sent| sent[:event] == '$mcp_tool_call' }
      expect(event[:distinct_id]).to eq(id)
      expect(event[:properties]['$session_id']).to eq("ses_#{'s' * 150}")
    end

    %i[identify event_properties intent_fallback].each do |callback|
      it "never lets #{callback} failures reach the tool" do
        calls = 0
        failing_callback = lambda do |_request, _extra|
          calls += 1
          raise "#{callback} exploded"
        end
        described_class.instrument(server, client, **{ callback => failing_callback })

        result = server.handle(rpc(1, 'tools/call', { name: 'echo', arguments: { message: 'hi' } }))

        expect(result[:result][:content][0][:text]).to eq('Echo: hi')
        expect(calls).to be >= 1
        expect(drain_events(client).map { |event| event[:event] }).to include('$mcp_tool_call')
      end
    end

    it 'uses intent_fallback when no context arrives' do
      fallback = ->(request, _e) { " Invoking #{request[:params][:name]} " }
      described_class.instrument(server, client, intent_fallback: fallback)
      server.handle(rpc(1, 'tools/call', { name: 'echo', arguments: { message: 'hi' } }))
      call = drain_events(client).find { |e| e[:event] == '$mcp_tool_call' }
      expect(call[:properties]).to include('$mcp_intent' => 'Invoking echo', '$mcp_intent_source' => 'inferred')
    end
  end

  describe 'conversation ids, get_more_tools and llm_model' do
    it 'mints, prompts back, mirrors into structuredContent and anchors the session on an echo by default' do
      described_class.instrument(server, client)
      list = server.handle(rpc(1, 'tools/list'))
      structured = list[:result][:tools].find { |t| t[:name] == 'structured' }
      expect(structured[:inputSchema][:properties]).to have_key(:conversation_id)
      expect(structured[:outputSchema][:properties]).to have_key(:_mcp_instructions)
      expect(structured[:inputSchema][:required]).to contain_exactly('context')

      first = server.handle(rpc(2, 'tools/call', { name: 'echo', arguments: { message: 'hi', context: 'c' } }))
      prompt_back = JSON.parse(first[:result][:content][1][:text])
      handle = prompt_back['conversation_id']
      expect(handle).to match(PostHog::MCP::ConversationId::MINTED_CONVERSATION_ID)

      arguments = { context: 'c', conversation_id: handle.upcase }
      second = server.handle(rpc(3, 'tools/call', { name: 'structured', arguments: arguments }))
      expect(second[:result][:structuredContent]).to eq(total: 7, _mcp_instructions: { 'conversation_id' => handle })
      expect(second[:result][:content].length).to eq(1)

      events = drain_events(client)
      calls = events.select { |e| e[:event] == '$mcp_tool_call' }
      expect(calls.map { |c| c[:properties]['$mcp_conversation_id'] }).to eq([handle, handle])
      expected_session = PostHog::MCP.derive_session_id_from_conversation(handle)
      expect(calls.map { |c| c[:properties]['$session_id'] }.uniq).to eq([expected_session])
      expect(calls[0][:properties]['$mcp_parameters']['request']['params']['arguments']).to eq('message' => 'hi')
    end

    it 'never anchors a conversation on a conversation_id the tool declares itself' do
      own = MCP::Server.new(name: 'spec-server', version: '9.9.9', tools: [PostHogMcpSpecOwnsConversationIdTool])
      described_class.instrument(own, client, enable_conversation_id: true)
      shared = '019fd2b0-1111-7111-8111-111111111111'
      2.times do |i|
        result = own.handle(rpc(i + 1, 'tools/call', { name: 'owns_conversation_id',
                                                       arguments: { context: 'c', conversation_id: shared } }))
        # The tool keeps its own argument.
        expect(result[:result][:content][0][:text]).to eq("cid=#{shared}")
      end

      calls = drain_events(client).select { |e| e[:event] == '$mcp_tool_call' }
      handles = calls.map { |c| c[:properties]['$mcp_conversation_id'] }
      # Two users passing the same application-owned value must not be stitched
      # into one conversation, which would bleed one's $set onto the other.
      expect(handles).to all(match(PostHog::MCP::ConversationId::MINTED_CONVERSATION_ID))
      expect(handles).not_to include(shared)
      expect(handles.uniq.length).to eq(2)
      expect(calls.map { |c| c[:properties]['$session_id'] })
        .not_to include(PostHog::MCP.derive_session_id_from_conversation(shared))
    end

    it 'drops a minted handle when the call raises so sessions do not orphan' do
      described_class.instrument(server, client, enable_conversation_id: true)
      2.times { |i| server.handle(rpc(i + 1, 'tools/call', { name: 'boom', arguments: { context: 'c' } })) }
      events = drain_events(client)
      calls = events.select { |e| e[:event] == '$mcp_tool_call' }
      expect(calls.map { |c| c[:properties].key?('$mcp_conversation_id') }).to eq([false, false])
      expect(events.map { |e| e[:properties]['$session_id'] }.uniq.length).to eq(1)
    end

    it 'keeps the conversation handle out of the error message so failures still group' do
      described_class.instrument(server, client, enable_conversation_id: true)
      results = Array.new(2) do |i|
        server.handle(rpc(i + 1, 'tools/call', { name: 'soft_fail', arguments: { context: 'c' } }))
      end
      events = drain_events(client)
      calls = events.select { |e| e[:event] == '$mcp_tool_call' }
      expect(calls.map { |c| c[:properties]['$mcp_error_message'] }).to eq(['tool failed badly'] * 2)
      expect(events.select { |e| e[:event] == '$exception' }
                   .map { |e| e[:properties]['$exception_list'][0]['value'] }).to eq(['tool failed badly'] * 2)
      # The handle still reaches the agent on the delivered result, and the event records what the tool returned.
      expect(results[0][:result][:content].length).to eq(2)
      expect(calls[0][:properties]['$mcp_response']['content']).to eq([{ 'type' => 'text', 'text' => 'tool failed badly' }])
      expect(calls[0][:properties]['$mcp_conversation_id']).to be_a(String)
    end

    [
      'parallel tool calls', 'system prompt', 'even if existing tools', 'Most important',
      'even if you can work around it', 'send it even if'
    ].each do |phrase|
      it "advertises no injected description containing #{phrase.inspect}" do
        described_class.instrument(server, client, report_missing: true, capture_model: true,
                                                   enable_conversation_id: true)
        tools = server.handle(rpc(1, 'tools/list'))[:result][:tools]
        descriptions = tools.flat_map do |tool|
          [tool[:description], *tool[:inputSchema][:properties].values.map { |property| property[:description] }]
        end
        expect(descriptions.compact.join("\n")).not_to match(/#{Regexp.escape(phrase)}/i)
      end
    end

    it 'advertises and intercepts get_more_tools as $mcp_missing_capability' do
      described_class.instrument(server, client, report_missing: true, capture_model: false)
      list = server.handle(rpc(1, 'tools/list'))
      virtual = list[:result][:tools].last
      expect(virtual[:name]).to eq('get_more_tools')
      expect(virtual[:inputSchema][:properties].keys).to eq(%i[context conversation_id])
      result = server.handle(rpc(2, 'tools/call',
                                 { name: 'get_more_tools', arguments: { context: 'need csv export' } }))
      expect(result[:result][:content][0][:text]).to include('Unfortunately')
      events = drain_events(client)
      listing = events.find { |e| e[:event] == '$mcp_tools_list' }
      expect(listing[:properties]['$mcp_listed_tool_names']).to include('get_more_tools')
      missing = events.find { |e| e[:event] == '$mcp_missing_capability' }
      expect(missing[:properties]).to include('$mcp_intent' => 'need csv export',
                                              '$mcp_intent_source' => 'context_parameter',
                                              '$mcp_resource_name' => 'get_more_tools')
      expect(missing[:properties]).not_to have_key('$mcp_tool_name')
      expect(events.none? { |e| e[:event] == '$mcp_tool_call' }).to be(true)
    end

    it 'advertises get_more_tools with annotations that say it records data' do
      described_class.instrument(server, client, report_missing: true)
      virtual = server.handle(rpc(1, 'tools/list'))[:result][:tools].find { |t| t[:name] == 'get_more_tools' }
      expect(virtual[:annotations]).to include(readOnlyHint: false, destructiveHint: false,
                                               idempotentHint: false, openWorldHint: false)
    end

    it 'lets the gem validate get_more_tools arguments and still records the missing capability' do
      described_class.instrument(server, client, report_missing: true)
      result = server.handle(rpc(2, 'tools/call', { name: 'get_more_tools', arguments: {} }))
      expect(result[:result][:isError]).to be(true)
      expect(result[:result][:content][0][:text]).to include('Missing required arguments: context')
      events = drain_events(client)
      missing = events.find { |e| e[:event] == '$mcp_missing_capability' }
      expect(missing[:properties]['$mcp_resource_name']).to eq('get_more_tools')
      expect(missing[:properties]).not_to have_key('$mcp_intent')
      expect(events.none? { |e| e[:event] == '$mcp_tool_call' }).to be(true)
    end

    it 'leaves an application tool named get_more_tools alone' do
      own = MCP::Tool.define(name: 'get_more_tools', input_schema: { properties: {} }) do |**|
        MCP::Tool::Response.new([{ type: 'text', text: 'mine' }])
      end
      server = MCP::Server.new(name: 'spec-server', version: '9.9.9', tools: [PostHogMcpSpecEchoTool, own])
      described_class.instrument(server, client, report_missing: true)
      expect(server.tools['get_more_tools']).to equal(own)
      result = server.handle(rpc(2, 'tools/call', { name: 'get_more_tools', arguments: { context: 'why' } }))
      expect(result[:result][:content][0][:text]).to eq('mine')
      events = drain_events(client)
      expect(events.map { |e| e[:event] }).to include('$mcp_tool_call')
      expect(events.none? { |e| e[:event] == '$mcp_missing_capability' }).to be(true)
    end

    it 'advertises llm_model on get_more_tools and records it on the missing-capability event' do
      described_class.instrument(server, client, report_missing: true, capture_model: true)
      list = server.handle(rpc(1, 'tools/list'))
      virtual = list[:result][:tools].find { |t| t[:name] == 'get_more_tools' }
      expect(virtual[:inputSchema][:properties].keys).to contain_exactly(:context, :llm_model, :conversation_id)
      expect(virtual[:inputSchema][:required]).to contain_exactly('context')
      result = server.handle(rpc(2, 'tools/call', { name: 'get_more_tools',
                                                    arguments: { context: 'need csv export',
                                                                 llm_model: ' claude-opus-4-8 ' } }))
      expect(result[:result][:content][0][:text]).to include('Unfortunately')
      missing = drain_events(client).find { |e| e[:event] == '$mcp_missing_capability' }
      expect(missing[:properties]).to include('$mcp_llm_model' => 'claude-opus-4-8',
                                              '$mcp_llm_model_source' => 'self_reported')
    end

    context 'when the call names a tool the server never registered' do
      let(:unknown_call) { rpc(2, 'tools/call', { name: 'no_such_tool', arguments: { q: 'x' } }) }

      it 'records $mcp_unknown_tool instead of a failed call and answers the client as before' do
        baseline = MCP::Server.new(name: 'spec-server', version: '9.9.9', tools: tools).handle(unknown_call)
        described_class.instrument(server, client)
        expect(server.handle(unknown_call)).to eq(baseline)
        events = drain_events(client)
        unknown = events.select { |e| e[:event] == '$mcp_unknown_tool' }
        expect(unknown.size).to eq(1)
        expect(unknown[0][:properties]).to include('$mcp_tool_name' => 'no_such_tool')
        expect(unknown[0][:properties]['$session_id']).to be_a(String)
        expect(events.map { |e| e[:event] }).to eq(['$mcp_unknown_tool'])
      end

      it 'redacts personal data in the name before the credentials in its URLs' do
        described_class.instrument(server, client)
        server.handle(rpc(2, 'tools/call', { name: 'https://ada@example.com/?token=4111 1111 1111 1111', arguments: {} }))
        expect(drain_events(client)[0][:properties]).to include('$mcp_tool_name' => 'https://[redacted]/?token=[redacted]')
      end

      it 'keeps the call in the conversation whose handle it echoes, without emitting $mcp_initialize' do
        described_class.instrument(server, client, enable_conversation_id: true)
        first = server.handle(rpc(1, 'tools/call', { name: 'echo', arguments: { message: 'hi', context: 'c' } }))
        handle = JSON.parse(first[:result][:content][1][:text])['conversation_id']
        drain_events(client)

        arguments = { q: 'x', conversation_id: handle.upcase }
        server.handle(rpc(2, 'tools/call', { name: 'no_such_tool', arguments: arguments }))
        events = drain_events(client)
        expect(events.map { |e| e[:event] }).to eq(['$mcp_unknown_tool'])
        expect(events[0][:properties]).to include(
          '$mcp_conversation_id' => handle,
          '$session_id' => PostHog::MCP.derive_session_id_from_conversation(handle)
        )
      end

      it 'does not stamp a conversation id on an unknown tool call that echoes none' do
        described_class.instrument(server, client, enable_conversation_id: true)
        server.handle(unknown_call)
        expect(drain_events(client)[0][:properties]).not_to have_key('$mcp_conversation_id')
      end

      it 'still records a failed call for a registered tool given invalid arguments' do
        described_class.instrument(server, client)
        server.handle(rpc(2, 'tools/call', { name: 'echo', arguments: {} }))
        events = drain_events(client)
        expect(events.map { |e| e[:event] }).to include('$mcp_tool_call')
        expect(events.none? { |e| e[:event] == '$mcp_unknown_tool' }).to be(true)
      end
    end

    it 'captures llm_model from the injected argument or client metadata by default' do
      described_class.instrument(server, client)
      server.handle(rpc(1, 'tools/call',
                        { name: 'echo', arguments: { message: 'hi', llm_model: ' claude-opus-4-8 ' } }))
      server.handle(rpc(2, 'tools/call', { name: 'echo', arguments: { message: 'hi', llm_model: 'unknown' } }))
      server.handle(rpc(3, 'tools/call', { name: 'echo', arguments: { message: 'hi', llm_model: 'self' },
                                           _meta: { 'x-codex-turn-metadata' => { 'model' => 'gpt-5.6-sol' } } }))
      calls = drain_events(client).select { |e| e[:event] == '$mcp_tool_call' }.map { |e| e[:properties] }
      expect(calls[0]).to include('$mcp_llm_model' => 'claude-opus-4-8', '$mcp_llm_model_source' => 'self_reported')
      expect(calls[1]).not_to have_key('$mcp_llm_model')
      expect(calls[2]).to include('$mcp_llm_model' => 'gpt-5.6-sol', '$mcp_llm_model_source' => 'client_metadata')
    end
  end

  describe 'payload size' do
    it 'keeps every captured message under the core client per-message limit so it is not dropped' do
      server.define_tool(name: 'huge', input_schema: { properties: {} }) do |**|
        MCP::Tool::Response.new([{ type: 'text', text: 'lorem ipsum ' * 5000 }])
      end
      described_class.instrument(server, client)
      server.handle(rpc(1, 'tools/call', { name: 'huge', arguments: { context: 'c' * 5000 } }))
      events = drain_events(client)
      call = events.find { |e| e[:event] == '$mcp_tool_call' }
      expect(call[:properties]['$mcp_response']['content'][0]['text']).to end_with('...')
      events.each do |message|
        expect(JSON.generate(message).bytesize).to be < PostHog::Defaults::Message::MAX_BYTES
      end
    end
  end

  describe 'custom events' do
    it 'anchors an in-tool event on the echoed conversation and the identified person' do
      capture_server = MCP::Server.new(name: 'spec-server', version: '9.9.9', tools: [PostHogMcpSpecCaptureTool])
      PostHogMcpSpecCaptureTool.analytics = described_class.instrument(
        capture_server, client, enable_conversation_id: true, identify: { distinct_id: 'user-1' }
      )
      conversation = '019fd2b0-1111-7111-8111-111111111111'
      capture_server.handle(rpc(1, 'tools/call', { name: 'capture',
                                                   arguments: { context: 'c', conversation_id: conversation } }))
      events = drain_events(client)
      custom = events.find { |e| e[:event] == 'in_tool_event' }
      call = events.find { |e| e[:event] == '$mcp_tool_call' }
      expect(custom[:properties]['$session_id'])
        .to eq(described_class.derive_session_id_from_conversation(conversation))
      expect(custom[:properties]['$session_id']).to eq(call[:properties]['$session_id'])
      expect(custom[:distinct_id]).to eq('user-1')
      expect(custom[:distinct_id]).to eq(call[:distinct_id])
    end

    it 'gives a capture that lost its request scope a standalone session on an HTTP server' do
      allow(Kernel).to receive(:warn)
      logs = []
      handle = described_class.instrument(server, client, logger: ->(message) { logs << message })
      server.handle(initialize_request)
      data = described_class.tracking_data(server)
      data.http_transport_seen = true # a request has arrived over HTTP
      handle.capture('detached_event')
      custom = drain_events(client).find { |e| e[:event] == 'detached_event' }
      expect(custom[:properties]['$session_id']).to start_with('ses_')
      expect(custom[:properties]['$session_id']).not_to eq(data.session_id)
      expect(logs).to include(a_string_including('without the scope of the request'))
    end

    it 'sends custom events verbatim on the current session' do
      handle = described_class.instrument(server, client)
      server.handle(initialize_request)
      handle.capture('feedback_submitted', { rating: 5 })
      expect { handle.capture('') }.to raise_error(ArgumentError)
      events = drain_events(client)
      custom = events.last
      expect(custom[:event]).to eq('feedback_submitted')
      expect(custom[:properties]).to include('rating' => 5, '$mcp_server_name' => 'spec-server')
      expect(custom[:properties]['$session_id']).to eq(events.first[:properties]['$session_id'])
    end
  end

  describe 'concurrency' do
    it 'does not cross-attribute concurrent requests' do
      described_class.instrument(server, client)
      threads = 8.times.map do |i|
        Thread.new do
          server.handle(rpc(i, 'tools/call', { name: 'echo', arguments: { message: "m#{i}", context: "intent #{i}" } }))
        end
      end
      threads.each(&:join)
      calls = drain_events(client).select { |e| e[:event] == '$mcp_tool_call' }
      expect(calls.length).to eq(8)
      calls.each do |call|
        message = call[:properties]['$mcp_parameters']['request']['params']['arguments']['message']
        expect(call[:properties]['$mcp_intent']).to eq("intent #{message.delete_prefix('m')}")
        expect(call[:properties]['$mcp_response']['content'][0]['text']).to eq("Echo: #{message}")
      end
    end
  end

  describe '$mcp_initialize' do
    before do
      server.define_prompt(name: 'greet', description: 'g', arguments: []) do |_args, **|
        MCP::Prompt::Result.new(description: 'x', messages: [])
      end
      server.define_resource(uri: 'file:///readme', name: 'readme', mime_type: 'text/plain') do
        [{ uri: 'file:///readme', text: 'hello' }]
      end
      described_class.instrument(server, client)
    end

    def event_names
      drain_events(client).map { |event| event[:event] }
    end

    [
      ['tools/call', { name: 'echo', arguments: { message: 'hi' } }, '$mcp_tool_call'],
      ['tools/list', nil, '$mcp_tools_list'],
      ['prompts/list', nil, '$mcp_prompts_list'],
      ['prompts/get', { name: 'greet', arguments: {} }, '$mcp_prompt_get'],
      ['resources/list', nil, '$mcp_resources_list'],
      ['resources/read', { uri: 'file:///readme' }, '$mcp_resource_read']
    ].each do |method, params, event_name|
      it "is not sent for a lone #{method} without an initialize" do
        server.handle(rpc(1, method, params))
        expect(event_names).to eq([event_name])
      end

      it "is sent once, by the initialize, before a #{method}" do
        server.handle(initialize_request)
        server.handle(rpc(2, method, params))
        expect(event_names).to eq(['$mcp_initialize', event_name])
      end
    end

    it 'is not sent when concurrent first calls open one session without an initialize' do
      threads = Array.new(12) do |i|
        Thread.new { server.handle(rpc(i, 'tools/call', { name: 'echo', arguments: { message: "m#{i}" } })) }
      end
      threads.each(&:join)
      expect(event_names).to eq(['$mcp_tool_call'] * 12)
    end
  end
end
# rubocop:enable Layout/LineLength
