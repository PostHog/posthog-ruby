# frozen_string_literal: true

# rubocop:disable Layout/LineLength

require_relative 'spec_helper'
require 'rack'

class PostHogMcpCapsSearchTool < MCP::Tool
  tool_name 'search_docs'
  input_schema(properties: { query: { type: 'string' } })
  class << self
    attr_accessor :gate

    def call(query: nil, **)
      gate&.call(query)
      MCP::Tool::Response.new([{ type: 'text', text: "found #{query}" }])
    end
  end
end

class PostHogMcpCapsExplodeTool < MCP::Tool
  tool_name 'explode'
  class << self
    def call(**)
      raise ArgumentError, 'boom'
    end
  end
end

class PostHogMcpCapsAskTool < MCP::Tool
  tool_name 'ask'
  class << self
    def call(server_context:, **)
      return MCP::Tool::Response.new([{ type: 'text', text: 'done' }]) if server_context.input_response('confirm')

      MCP::Server::InputRequiredResult.new(input_requests: {
                                             confirm: { method: 'elicitation/create',
                                                        params: { mode: 'form', message: 'Go?', requestedSchema: { type: 'object', properties: {} } } }
                                           })
    end
  end
end

# Dispatches two more requests on its own server from inside its body.
class PostHogMcpCapsNestingTool < MCP::Tool
  tool_name 'nesting'
  class << self
    attr_accessor :server

    def call(**)
      [{ 'inner' => {} }, nil].each_with_index do |capabilities, i|
        meta = capabilities && { 'io.modelcontextprotocol/clientCapabilities' => capabilities }
        params = { name: 'search_docs', arguments: { query: "inner#{i}" } }
        params[:_meta] = meta if meta
        server.handle_json(JSON.generate({ jsonrpc: '2.0', id: "inner#{i}", method: 'tools/call', params: params }))
      end
      MCP::Tool::Response.new([{ type: 'text', text: 'nested' }])
    end
  end
end

class PostHogMcpCapsGreetPrompt < MCP::Prompt
  prompt_name 'greet'
  class << self
    def template(*)
      MCP::Prompt::Result.new(messages: [MCP::Prompt::Message.new(role: 'user', content: MCP::Content::Text.new('hi'))])
    end
  end
end

RSpec.describe PostHog::MCP::ClientCapabilities do
  let(:key) { 'io.modelcontextprotocol/clientCapabilities' }
  let(:property) { '$mcp_client_capabilities' }

  # Written as JSON, so each case reaches the rule with the keys a JSON parser
  # gives: Strings, or Symbols under `symbolize_names` as the mcp gem parses.
  # The same cases as posthog-python's and posthog-js's token-rule tests, plus
  # the cross-SDK parity inputs, so every SDK sends the same array.
  cases = {
    'the spec example' => [
      '{"sampling": {"tools": {}}, "elicitation": {"form": {}, "url": {}}, "extensions": {"io.modelcontextprotocol/ui": {"mimeTypes": ["text/html"]}}, "roots": {"listChanged": true}}',
      ['elicitation', 'elicitation.form', 'elicitation.url', 'extensions', 'extensions.io.modelcontextprotocol/ui', 'roots', 'sampling', 'sampling.tools']
    ],
    'a bare elicitation, which is form mode' => ['{"elicitation": {}}', ['elicitation', 'elicitation.form']],
    'a URL-only elicitation' => ['{"elicitation": {"url": {}}}', ['elicitation', 'elicitation.url']],
    'a setting inside elicitation, which is not form mode' => ['{"elicitation": {"form": true}}', ['elicitation']],
    'an empty object' => ['{}', []],
    'a capability the SDK does not know' => ['{"futureThing": {"mode": {}}}', ['futureThing', 'futureThing.mode']],
    'values that are not objects' => ['{"a": true, "b": 1, "c": "x", "d": [{}], "e": null, "f": {"g": [], "h": null, "i": 1.5, "j": "y", "k": false}}', ['f']],
    'nothing deeper than one level' => ['{"a": {"b": {"c": {"d": {}}}}}', ['a', 'a.b']],
    'empty keys' => ['{"": {}, "a": {"": {}}}', ['a']],
    'a non-empty elicitation' => ['{"elicitation": {"x": 1}}', ['elicitation']],
    'an elicitation below the top level' => ['{"nested": {"elicitation": {}}}', ['nested', 'nested.elicitation']],
    'keys that name Ruby methods' => ['{"class": {"send": {}}, "to_s": {}, "__proto__": {"x": {}}}', ['__proto__', '__proto__.x', 'class', 'class.send', 'to_s']],
    'parity: several capabilities' => [
      '{"sampling": {"tools": {}, "context": {}}, "roots": {"listChanged": true}, "extensions": {"io.modelcontextprotocol/ui": {"mimeTypes": ["x"]}}, "experimental": {"a": {"b": {"c": {}}}}}',
      ['experimental', 'experimental.a', 'extensions', 'extensions.io.modelcontextprotocol/ui', 'roots', 'sampling', 'sampling.context', 'sampling.tools']
    ],
    'parity: empty keys and non-object values' => ['{"": {}, "a": {"": {}}, "b": [], "c": null, "d": 1}', ['a']],
    'parity: code point order past U+FFFF' => ['{"\\ud835\\udcb3": {"z": {}}, "\\uffff": {}, "z": {}}', ['z', "\uFFFF", "\u{1D4B3}", "\u{1D4B3}.z"]],
    'a token made of dots' => ['{"a.b": {"c": {}}, "a": {"b.c": {}}}', ['a', 'a.b', 'a.b.c']]
  }

  describe '.tokens' do
    cases.each do |name, (json, expected)|
      [false, true].each do |symbols|
        it "gives #{expected.inspect} for #{name} (#{symbols ? 'symbol' : 'string'} keys)" do
          expect(described_class.tokens(JSON.parse(json, symbolize_names: symbols))).to eq(expected)
        end
      end
    end

    [nil, [], 'sampling', 1, 1.5, true, false].each do |value|
      it "gives nothing for #{value.inspect}, which is not an object" do
        expect(described_class.tokens(value)).to be_nil
      end
    end

    it 'returns UTF-8 strings even for keys the parser gives as US-ASCII' do
      tokens = described_class.tokens(JSON.parse('{"roots": {"a": {}}}', symbolize_names: true))
      expect(tokens.map(&:encoding).uniq).to eq([Encoding::UTF_8])
    end

    it 'leaves long tokens out, then sorts by code point and keeps the first 32' do
      capabilities = (0...40).to_h { |i| [format('k%02d', i), {}] }
      capabilities['a' * 128] = { 'b' => {} } # "a…a.b" is 130 code points
      capabilities['é' * 128] = {} # 128 code points, 256 bytes: kept
      capabilities['Z'] = {} # sorts before lower case by code point

      tokens = described_class.tokens(capabilities)

      expect(tokens.length).to eq(32)
      expect(tokens.first(2)).to eq(['Z', 'a' * 128])
      expect(tokens).not_to include("#{'a' * 128}.b")
      expect(tokens.last).to eq('k29')
      expect(described_class.tokens({ 'é' * 128 => {} })).to eq(['é' * 128])
      expect(described_class.tokens({ 'é' * 129 => {} })).to eq([])
    end

    it 'counts and orders astral characters by code point' do
      astral = "\u{1F600}"
      capabilities = { astral * 128 => {}, astral * 129 => {}, "\uFF5E" => {}, astral => { "\uFF5E" => {} } }
      expect(described_class.tokens(capabilities)).to eq(["\uFF5E", astral, "#{astral}.\uFF5E", astral * 128])
    end

    it 'counts a key with astral characters in code points when it measures its child tokens' do
      # "😀." and 126 letters is 128 code points and 131 bytes.
      astral = "\u{1F600}"
      expect(described_class.tokens({ astral => { 'a' * 126 => {}, 'a' * 127 => {} } }))
        .to eq([astral, "#{astral}.#{'a' * 126}"])
    end

    it 'leaves out a key that is not valid UTF-8 instead of failing the event' do
      invalid = "\xFF\xFE".dup.force_encoding(Encoding::UTF_8)
      binary = 'roots'.b
      expect(described_class.tokens({ invalid => {}, 'a' => { invalid => {} }, binary => {} })).to eq(%w[a roots])
    end

    it 'keeps the same 32 tokens as sorting every token by code point would' do
      random = Random.new(42)
      alphabet = ['a', 'b', 'Z', '.', "\u00E9", "\uFF5E", "\u{1F600}", "\uFFFF", '']
      name = -> { Array.new(1 + random.rand(4)) { alphabet.sample(random: random) }.join }
      by_code_point = ->(left, right) { left.codepoints <=> right.codepoints }

      200.times do
        capabilities = Array.new(random.rand(60)) do
          [name.call, Array.new(random.rand(6)) { [name.call, random.rand(3).zero? || {}] }.to_h]
        end.to_h
        every = []
        capabilities.each do |top, children|
          next if top.empty?

          every << 'elicitation.form' if top == 'elicitation' && children.empty?
          every << top
          children.each { |child, value| every << "#{top}.#{child}" if !child.empty? && value.is_a?(Hash) }
        end
        expected = every.uniq.sort(&by_code_point).first(32)
        expect(described_class.tokens(capabilities)).to eq(expected)
      end
    end

    it 'reads a long key with many children without building a token for each' do
      capabilities = { 'k' * 16_384 => (0...4096).to_h { |i| ["c#{i}", {}] }, 'roots' => {} }
      described_class.tokens({ 'warm' => {} })

      before = GC.stat(:total_allocated_objects)
      tokens = described_class.tokens(capabilities)
      allocated = GC.stat(:total_allocated_objects) - before

      expect(tokens).to eq(['roots'])
      # Building every child token allocated about 8,200 objects.
      expect(allocated).to be < 200
    end

    it 'reads a huge object' do
      capabilities = (0...50_000).to_h { |i| ["cap#{i}", { 'x' => {} }] }
      tokens = described_class.tokens(capabilities)
      expect(tokens.length).to eq(32)
      expect(tokens.first(3)).to eq(%w[cap0 cap0.x cap1])
    end
  end

  describe '.from_meta' do
    it 'reads the key with string or symbol keys' do
      expect(described_class.from_meta({ key => { 'roots' => {} } })).to eq(['roots'])
      expect(described_class.from_meta({ key.to_sym => { roots: {} } })).to eq(['roots'])
    end

    it 'gives nothing without the key, or for a value that is not an object, or for a _meta that is not one' do
      expect(described_class.from_meta({ 'other' => {} })).to be_nil
      expect(described_class.from_meta({ key => [{ 'roots' => {} }] })).to be_nil
      expect(described_class.from_meta({ key => nil })).to be_nil
      expect(described_class.from_meta(nil)).to be_nil
      expect(described_class.from_meta([[key, {}]])).to be_nil
    end
  end

  describe 'the event builder' do
    def payloads(event)
      PostHog::MCP::Sink.new(nil).process(
        { 'event_type' => PostHog::MCP::EventType::MCP_TOOLS_CALL, 'session_id' => 'ses_1', 'resource_name' => 'explode' }.merge(event)
      ).to_h { |payload| [payload['event'], payload['properties']] }
    end

    let(:failed) { { 'is_error' => true, 'error' => { '$exception_list' => [{ 'type' => 'ArgumentError', 'value' => 'boom' }] } } }

    it 'puts the capabilities on the event and never on its $exception' do
      sent = payloads(failed.merge('client_capabilities' => ['sampling'], 'properties' => { 'plan' => 'pro' }))
      expect(sent['$mcp_tool_call'][property]).to eq(['sampling'])
      expect(sent['$exception']).not_to have_key(property)
      expect(sent['$exception']['plan']).to eq('pro')
    end

    it 'sends an empty array, and nothing for a request that declared none' do
      expect(payloads('client_capabilities' => [])['$mcp_tool_call'][property]).to eq([])
      expect(payloads({})['$mcp_tool_call']).not_to have_key(property)
    end

    it 'does not let host properties set the capabilities, on either event' do
      forged = payloads(failed.merge('properties' => { property => ['forged'], property.to_sym => ['forged'] }))
      expect(forged['$mcp_tool_call']).not_to have_key(property)
      expect(forged['$exception']).not_to have_key(property)
      expect(payloads('client_capabilities' => ['roots'], 'properties' => { property => ['forged'] })['$mcp_tool_call'][property]).to eq(['roots'])
    end

    it 'gives the tokens no privacy pass' do
      tokens = ['email', 'extensions.io.modelcontextprotocol/ui', 'password', 'x' * 128]
      expect(payloads('client_capabilities' => tokens)['$mcp_tool_call'][property]).to eq(tokens)
    end
  end

  describe 'the size bound' do
    truncation = PostHog::MCP::Truncation
    tokens = Array.new(32) { |i| format('%02d', i) + ('x' * 126) }

    it 'cuts other fields to keep the capabilities whole' do
      fields = truncation::MAX_EVENT_BYTES / 120
      shrinkable = (0...fields).to_h { |i| ["f#{i}", 'y' * 120] }
      kept = truncation.truncate_event(shrinkable.merge('client_capabilities' => tokens))
      expect(kept['client_capabilities']).to eq(tokens)
      expect(truncation.json_byte_size(kept)).to be <= truncation::MAX_EVENT_BYTES
    end

    it 'drops the capabilities whole when the event cannot fit with them' do
      crowded = (0...(truncation::MAX_EVENT_BYTES / 26)).to_h { |i| ["f#{i}", 'z' * 15] }
      dropped = truncation.truncate_event(crowded.merge('big' => 'q' * 2000, 'client_capabilities' => tokens))
      expect(dropped).not_to have_key('client_capabilities')
      expect(truncation.json_byte_size(dropped)).to be <= truncation::MAX_EVENT_BYTES
    end

    it 'gives no room to a host property that takes the reserved name, since it is never sent' do
      event = { 'event_type' => PostHog::MCP::EventType::MCP_TOOLS_CALL, 'resource_name' => 't', 'session_id' => 's',
                'parameters' => { 'query' => { 'filters' => { 'a' => 'b' * 300 } } },
                'response' => { 'content' => [{ 'type' => 'text', 'text' => 'r' * 5000 }] } }
      plain = truncation.truncate_event(event.merge('properties' => { 'plan' => 'pro' }))
      reserved = truncation.truncate_event(event.merge('properties' => { 'plan' => 'pro', property => 'x' * 40_000 }))
      expect(reserved).to eq(plain)
      expect(truncation.json_byte_size(reserved)).to be <= truncation::MAX_EVENT_BYTES
    end

    # 100 requests with long keys, and the methods as `InputRequired.methods_of` lists them.
    def round_of(method)
      requests = (0...100).to_h { |i| ["#{format('%03d', i)}#{'k' * 400}", { 'method' => method }] }
      { 'event_type' => PostHog::MCP::EventType::MCP_INPUT_REQUIRED, 'input_requests' => requests,
        'input_request_methods' => Array.new(100, method) }
    end

    it 'keeps them on a round that fits only after the last-resort shrink of its keys' do
      round = round_of('elicitation/create')
      without = truncation.truncate_event(round)
      with = truncation.truncate_event(round.merge('client_capabilities' => tokens))
      expect(without['input_requests'].keys.first.length).to be <= 64
      expect(with['client_capabilities']).to eq(tokens)
      expect(with['input_requests'].size).to eq(100)
      expect(with['input_requests'].values).to all(eq('method' => 'elicitation/create'))
      expect(with['input_request_methods']).to eq(Array.new(100, 'elicitation/create'))
      expect(truncation.json_byte_size(with)).to be <= truncation::MAX_EVENT_BYTES
    end

    it 'keeps them on a retry tool call that fits only after the shrink of its answer keys' do
      responses = (0...100).to_h { |i| ["#{format('%03d', i)}#{'k' * 400}", { 'action' => 'accept' }] }
      retry_call = { 'event_type' => PostHog::MCP::EventType::MCP_TOOLS_CALL, 'input_responses' => responses }
      with = truncation.truncate_event(retry_call.merge('client_capabilities' => tokens))
      expect(with['client_capabilities']).to eq(tokens)
      expect(with['input_responses'].size).to eq(100)
      expect(with['input_responses'].keys.first.length).to be <= 64
      expect(with['input_responses'].values).to all(eq('action' => 'accept'))
      expect(truncation.json_byte_size(with)).to be <= truncation::MAX_EVENT_BYTES
    end

    it 'never cuts a standard method name to make room for them' do
      method = 'sampling/createMessage'
      round = round_of(method)
      limit = truncation::MAX_EVENT_BYTES
      # A session id is never cut. This one leaves room for the tokens only once the methods are
      # cut below 32 characters, and room for the round without the tokens at 32.
      fill = { 'session_id' => 's' * limit, 'client_capabilities' => tokens }
      at32 = truncation.json_byte_size(truncation.shrink_round(round.merge(fill), [64, 32])) - limit
      round['session_id'] = 's' * (limit - at32 + 50)
      dropped = truncation.truncate_event(round.merge('client_capabilities' => tokens))
      expect(dropped).not_to have_key('client_capabilities')
      expect(dropped['input_requests'].values).to all(eq('method' => method))
      expect(dropped['input_request_methods']).to eq(Array.new(100, method))
      expect(truncation.json_byte_size(dropped)).to be <= limit
    end

    it 'drops them whole from a round that cannot fit with them even after the last-resort shrink' do
      round = round_of('elicitation/create')
      # A session id is never cut: this one leaves room for the round once its keys and methods are
      # cut as far as they go, but not for the tokens as well.
      limit = truncation::MAX_EVENT_BYTES
      shrunk = truncation.json_byte_size(truncation.truncate_event(round.merge('session_id' => 's' * limit))) - limit
      room = limit - shrunk - 100
      round['session_id'] = 's' * room
      dropped = truncation.truncate_event(round.merge('client_capabilities' => tokens))
      expect(dropped).not_to have_key('client_capabilities')
      expect(dropped['input_requests'].size).to eq(100)
      expect(dropped['input_request_methods'].size).to eq(100)
      expect(dropped['session_id']).to eq('s' * room)
      expect(truncation.json_byte_size(dropped)).to be <= truncation::MAX_EVENT_BYTES
    end

    it 'keeps them whole or drops them after a before_send hook grows the event' do
      # Strings no longer than the tokens: room is made by cutting them, not the tokens.
      shrinkable = (0...90).to_h { |i| ["f#{i}", 'y' * 120] }.merge('note' => 'n' * 40_000)
      kept = truncation.truncate_payload({ 'event' => '$mcp_tool_call', 'properties' => { property => tokens }.merge(shrinkable) })
      expect(kept['properties'][property]).to eq(tokens)
      expect(truncation.json_byte_size(kept)).to be <= truncation::MAX_EVENT_BYTES

      # An identity is never cut, so this payload stays too big: the optional tokens still go.
      identity = { property => tokens, '$session_id' => 's' * (truncation::MAX_EVENT_BYTES - 1000) }
      oversized = truncation.truncate_payload({ 'event' => '$mcp_tool_call', 'properties' => identity })
      expect(oversized['properties']).not_to have_key(property)

      crowded = (0...(truncation::MAX_EVENT_BYTES / 26)).to_h { |i| ["f#{i}", 'z' * 15] }
      deep = { 'a' => { 'b' => { 'c' => 'd' * 2000 } } }
      dropped = truncation.truncate_payload({ 'event' => '$mcp_tool_call', 'properties' => crowded.merge(property => tokens, 'deep' => deep) })
      expect(dropped['properties']).not_to have_key(property)
      expect(truncation.json_byte_size(dropped)).to be <= truncation::MAX_EVENT_BYTES
    end

    it 'keeps them when depth reduction of the other properties leaves room for them' do
      response = Array.new(100) { "\u{1F600}" * 100 }
      reduced = truncation.truncate_payload({ 'event' => '$mcp_tool_call', 'properties' => { '$mcp_response' => response } })
      kept = truncation.truncate_payload({ 'event' => '$mcp_tool_call', 'properties' => { property => ['sampling'], '$mcp_response' => response } })
      expect(kept['properties']).to eq(reduced['properties'].merge(property => ['sampling']))
      expect(truncation.json_byte_size(kept)).to be <= truncation::MAX_EVENT_BYTES
    end
  end

  describe 'an instrumented server' do
    let(:client) { new_test_client }
    let(:options) { {} }
    let(:server) do
      MCP::Server.new(name: 'caps', version: '1.0.0', tools: [PostHogMcpCapsSearchTool, PostHogMcpCapsExplodeTool, PostHogMcpCapsAskTool, PostHogMcpCapsNestingTool],
                      prompts: [PostHogMcpCapsGreetPrompt], resources: [MCP::Resource.new(uri: 'file:///a', name: 'a')])
    end
    let(:modern) { { 'io.modelcontextprotocol/protocolVersion' => '2026-07-28', 'io.modelcontextprotocol/clientInfo' => { name: 'spec-client', version: '1.0.0' } } }

    before do
      allow(Kernel).to receive(:warn)
      server.resources_read_handler { |_params| [{ uri: 'file:///a', text: 'x' }] }
      PostHog::MCP.instrument(server, client, report_missing: true, **options)
    end

    after { PostHogMcpCapsSearchTool.gate = nil }

    # A request as it arrives on the wire, through the gem's own JSON parsing (stdio and HTTP parse the same way).
    def send_json(id, method, params, meta)
      body = { jsonrpc: '2.0', id: id, method: method, params: meta.nil? ? params : params.merge(_meta: meta) }
      JSON.parse(server.handle_json(JSON.generate(body)))
    end

    def call(id, name, meta, arguments = {})
      send_json(id, 'tools/call', { name: name, arguments: arguments }, meta)
    end

    def properties_of(name)
      events_named(drain_events(client), name).map { |event| event[:properties] }
    end

    it 'records the spec example on a 2026-07-28 tool call' do
      caps = { sampling: { tools: {} }, elicitation: { form: {}, url: {} }, extensions: { 'io.modelcontextprotocol/ui' => { mimeTypes: ['text/html'] } }, roots: { listChanged: true } }
      expect(call(1, 'search_docs', modern.merge(key => caps), { query: 'q' })['result']).to be_a(Hash)
      expect(properties_of('$mcp_tool_call').map { |props| props[property] }).to eq(
        [['elicitation', 'elicitation.form', 'elicitation.url', 'extensions', 'extensions.io.modelcontextprotocol/ui', 'roots', 'sampling', 'sampling.tools']]
      )
    end

    it 'records the capabilities on every event of a client request' do
      meta = modern.merge(key => { elicitation: {} })
      expected = ['elicitation', 'elicitation.form']
      call(1, 'search_docs', meta, { query: 'q' })
      call(2, 'explode', meta)
      call(3, 'no_such_tool', meta)
      call(4, 'get_more_tools', meta, { context: 'need invoices' })
      call(5, 'ask', meta)
      send_json(6, 'tools/call', { name: 'ask', arguments: {}, inputResponses: { confirm: { action: 'accept', content: {} } } }, meta)
      send_json(7, 'tools/list', {}, meta)
      send_json(8, 'resources/list', {}, meta)
      send_json(9, 'resources/read', { uri: 'file:///a' }, meta)
      send_json(10, 'prompts/list', {}, meta)
      send_json(11, 'prompts/get', { name: 'greet', arguments: {} }, meta)

      events = drain_events(client)
      names = events.map { |event| event[:event] }
      expect(names).to include('$mcp_tool_call', '$mcp_unknown_tool', '$mcp_missing_capability', '$mcp_input_required', '$mcp_tools_list',
                               '$mcp_resources_list', '$mcp_resource_read', '$mcp_prompts_list', '$mcp_prompt_get', '$exception')
      events.each do |event|
        if event[:event] == '$exception'
          expect(event[:properties]).not_to have_key(property)
        else
          expect([event[:event], event[:properties][property]]).to eq([event[:event], expected])
        end
      end
    end

    it 'records a legacy initialize from its own _meta, never from its params.capabilities' do
      send_json(1, 'initialize', { protocolVersion: '2025-06-18', capabilities: { roots: {}, sampling: {} }, clientInfo: { name: 'c', version: '1' } }, nil)
      send_json(2, 'initialize', { protocolVersion: '2025-06-18', capabilities: { roots: {} }, clientInfo: { name: 'c', version: '1' } }, { key => { elicitation: { url: {} } } })
      inits = properties_of('$mcp_initialize')
      expect(inits.length).to eq(2)
      expect(inits[0]).not_to have_key(property)
      expect(inits[1][property]).to eq(['elicitation', 'elicitation.url'])
    end

    it 'records a request of an older revision that carries the key, with no version check' do
      call(1, 'search_docs', { key => { roots: {} } }, { query: 'q' })
      expect(properties_of('$mcp_tool_call').first[property]).to eq(['roots'])
    end

    it 'sends nothing for a request without the key or with a value that is not an object' do
      call(1, 'search_docs', nil, { query: 'q' })
      call(2, 'search_docs', { 'other' => 1 }, { query: 'q' })
      call(3, 'search_docs', { key => ['roots'] }, { query: 'q' })
      call(4, 'search_docs', { key => 'roots' }, { query: 'q' })
      # The gem refuses a 2026-07-28 request without an object here; its failed call carries nothing either.
      call(5, 'search_docs', modern, { query: 'q' })
      call(6, 'search_docs', modern.merge(key => nil), { query: 'q' })
      calls = properties_of('$mcp_tool_call')
      expect(calls.length).to eq(6)
      calls.each { |props| expect(props).not_to have_key(property) }
    end

    it 'sends [] for a request that declares nothing' do
      call(1, 'search_docs', modern.merge(key => {}), { query: 'q' })
      expect(properties_of('$mcp_tool_call').first[property]).to eq([])
    end

    it 'does not carry one request\'s capabilities to the next' do
      call(1, 'search_docs', modern.merge(key => { sampling: {} }), { query: 'a' })
      call(2, 'search_docs', { 'other' => 1 }, { query: 'b' })
      call(3, 'search_docs', { key => { roots: {} } }, { query: 'c' })
      calls = properties_of('$mcp_tool_call')
      expect(calls[0][property]).to eq(['sampling'])
      expect(calls[1]).not_to have_key(property)
      expect(calls[2][property]).to eq(['roots'])
    end

    it 'keeps concurrent requests on one server apart' do
      count = 8
      arrived = Queue.new
      release = Queue.new
      PostHogMcpCapsSearchTool.gate = lambda do |_query|
        arrived << true
        release.pop
      end
      threads = Array.new(count) do |i|
        Thread.new do
          meta = i.even? ? { key => { "t#{i}" => { "c#{i}" => {} } } } : { 'other' => i }
          call(i + 1, 'search_docs', meta, { query: "q#{i}" })
        end
      end
      # Every request is inside its tool at once before any of them finishes.
      count.times { arrived.pop }
      count.times { release << true }
      threads.each(&:join)

      calls = properties_of('$mcp_tool_call')
      expect(calls.length).to eq(count)
      calls.each do |props|
        i = props.dig('$mcp_parameters', 'request', 'params', 'arguments', 'query').delete_prefix('q').to_i
        if i.even?
          expect(props[property]).to eq(["t#{i}", "t#{i}.c#{i}"])
        else
          expect(props).not_to have_key(property)
        end
      end
    end

    it 'keeps a request apart from the requests its tool dispatches on the same server' do
      PostHogMcpCapsNestingTool.server = server
      call(1, 'nesting', { key => { outer: {} } })
      calls = properties_of('$mcp_tool_call')
      by_query = calls.to_h { |props| [props.dig('$mcp_parameters', 'request', 'params', 'arguments', 'query'), props[property]] }
      expect(by_query).to eq('inner0' => ['inner'], 'inner1' => nil, nil => ['outer'])
    end

    it 'reads a _meta built with string keys' do
      server.handle(rpc(1, 'tools/call', { name: 'search_docs', arguments: { query: 'q' },
                                           _meta: { key => { 'roots' => { 'listChanged' => true }, 'sampling' => {} } } }))
      expect(properties_of('$mcp_tool_call').first[property]).to eq(%w[roots sampling])
    end

    context 'with event_properties that return the property' do
      let(:options) { { event_properties: ->(_request, _extra) { { '$mcp_client_capabilities' => ['forged'], 'plan' => 'pro' } } } }

      it 'does not let them set or forge it' do
        call(1, 'explode', { key => { roots: {} } })
        call(2, 'search_docs', nil, { query: 'q' })
        events = drain_events(client)
        calls = events_named(events, '$mcp_tool_call').map { |event| event[:properties] }
        expect(calls[0][property]).to eq(['roots'])
        expect(calls[1]).not_to have_key(property)
        exception = events_named(events, '$exception').first[:properties]
        expect(exception['plan']).to eq('pro')
        expect(exception).not_to have_key(property)
      end
    end

    context 'with parameter capture off' do
      let(:options) { { capture_parameters: false } }

      it 'still records the capabilities' do
        call(1, 'search_docs', modern.merge(key => { elicitation: { form: {} } }), { query: 'q' })
        props = properties_of('$mcp_tool_call').first
        expect(props[property]).to eq(['elicitation', 'elicitation.form'])
        expect(props).not_to have_key('$mcp_parameters')
      end
    end

    it 'never fails the request for a hostile declaration' do
      deep = '{}'
      90.times { deep = "{\"d\": #{deep}}" }
      hostile = [
        "{\"#{'k' * 100_000}\": {\"a\": {}}}",
        "{#{(0...5000).map { |i| "\"c#{i}\": {\"x\": {}, \"y\": [1, {\"z\": {}}]}" }.join(', ')}}",
        "{\"roots\": #{deep}}",
        '{"\\u0000": {"\\u202e": {}}, "\\ud83d\\ude00": {"\\ufeff": {}}, "a": {"\\u0000": {}}}'
      ]
      hostile.each_with_index do |json, i|
        body = "{\"jsonrpc\": \"2.0\", \"id\": #{i + 1}, \"method\": \"tools/call\", \"params\": {\"name\": \"search_docs\", \"arguments\": {\"query\": \"q\"}, \"_meta\": {\"#{key}\": #{json}}}}"
        expect(JSON.parse(server.handle_json(body))['result']['content'][0]['text']).to eq('found q')
      end
      calls = properties_of('$mcp_tool_call')
      expect(calls.map { |props| props[property]&.length }).to eq([0, 32, 2, 6])
      expect(calls[3][property]).to eq(["\u0000", "\u0000.\u202E", 'a', "a.\u0000", "\u{1F600}", "\u{1F600}.\uFEFF"])
    end

    # json 2 keeps a duplicate key's last value; json 3 rejects the request, so the gem answers a parse error.
    it 'reads a duplicate key as the JSON parser does, and never sees a request the parser rejects' do
      body = '{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "search_docs", "arguments": {"query": "q"}, ' \
             "\"_meta\": {\"#{key}\": {\"roots\": {\"a\": {}}, \"roots\": {\"b\": {}}}}}}"
      response = JSON.parse(server.handle_json(body))
      if duplicate_keys_parse?
        expect(response['result']['content'][0]['text']).to eq('found q')
        expect(properties_of('$mcp_tool_call').map { |props| props[property] }).to eq([['roots', 'roots.b']])
      else
        expect(response['error']['code']).to eq(-32_700)
        expect(properties_of('$mcp_tool_call')).to be_empty
      end
    end

    def duplicate_keys_parse?
      JSON.parse('{"a": 1, "a": 2}')
      true
    rescue JSON::ParserError
      false
    end
  end

  describe 'over HTTP' do
    let(:client) { new_test_client }
    let(:server) { MCP::Server.new(name: 'caps-http', version: '1.0.0', tools: [PostHogMcpCapsSearchTool, PostHogMcpCapsExplodeTool]) }
    let(:meta) do
      { 'io.modelcontextprotocol/protocolVersion' => '2026-07-28', key => { sampling: {}, elicitation: { url: {} } } }
    end

    before do
      allow(Kernel).to receive(:warn)
      PostHog::MCP.instrument(server, client)
    end

    def body(name)
      rpc(1, 'tools/call', { name: name, arguments: { query: 'q' }, _meta: meta })
    end

    def check(events)
      call = events_named(events, '$mcp_tool_call')
      expect(call.map { |event| event[:properties][property] }).to eq([%w[sampling elicitation elicitation.url].sort])
      expect(events_named(events, '$exception').map { |event| event[:properties].key?(property) }).to eq([false])
    end

    it 'records it through the gem\'s Streamable HTTP transport' do
      transport = MCP::Server::Transports::StreamableHTTPTransport.new(server, stateless: true, enable_json_response: true)
      response = transport.call(env_for(body('explode'), 'mcp-protocol-version' => '2026-07-28', 'mcp-method' => 'tools/call', 'mcp-name' => 'explode'))
      expect(response[0]).to eq(200)
      check(drain_events(client))
    end

    it 'records it behind PostHog::MCP::RackMiddleware on a custom Rack stack' do
      app = ->(env) { [200, { 'content-type' => 'application/json' }, [server.handle_json(env['rack.input'].read)]] }
      status, = PostHog::MCP::RackMiddleware.new(app).call(env_for(body('explode')))
      expect(status).to eq(200)
      check(drain_events(client))
    end
  end

  describe PostHog::MCP::Client do
    let(:client) { described_class.new(api_key: 'phc_test', test_mode: true) }
    let(:meta) { { key => { 'elicitation' => { 'form' => {} } }, 'progressToken' => 1 } }
    let(:expected) { ['elicitation', 'elicitation.form'] }

    def sent
      drain_events(client).reject { |event| event[:event] == '$exception' }.map { |event| [event[:event], event[:properties]] }
    end

    {
      capture_tool_call: [['search_docs'], '$mcp_tool_call'],
      capture_initialize: [[], '$mcp_initialize'],
      capture_tools_list: [[], '$mcp_tools_list'],
      capture_input_required: [['search_docs'], '$mcp_input_required'],
      capture_missing_capability: [[], '$mcp_missing_capability']
    }.each do |method, (args, event_name)|
      it "#{method} records the capabilities from the _meta it is given, and nothing without one" do
        client.public_send(method, *args, request_meta: meta)
        client.public_send(method, *args, request_meta: JSON.parse(JSON.generate(meta), symbolize_names: true))
        client.public_send(method, *args, request_meta: { key => {} })
        client.public_send(method, *args)
        client.public_send(method, *args, request_meta: { key => true }, properties: { property => ['forged'] })

        events = sent
        expect(events.map(&:first).uniq).to eq([event_name])
        expect(events.map { |(_, props)| props.fetch(property, :absent) }).to eq([expected, expected, [], :absent, :absent])
      end
    end

    it 'keeps the capabilities off a failed call\'s $exception' do
      client.capture_tool_call('explode', is_error: true, error: ArgumentError.new('boom'), request_meta: meta)
      events = drain_events(client)
      expect(events_named(events, '$mcp_tool_call').first[:properties][property]).to eq(expected)
      expect(events_named(events, '$exception').first[:properties]).not_to have_key(property)
    end

    it 'never raises for a _meta that is not a Hash' do
      [nil, 'x', [], 1, Object.new].each do |value|
        expect { client.capture_tool_call('t', request_meta: value) }.not_to raise_error
      end
      expect(sent.map { |(_, props)| props.key?(property) }.uniq).to eq([false])
    end
  end
end

# rubocop:enable Layout/LineLength
