# frozen_string_literal: true

require_relative 'spec_helper'
require 'open3'

RSpec.describe PostHog::MCP::ConversationId do
  let(:handle) { '019fd2b0-1111-7111-8111-111111111111' }

  describe 'handle resolution on a tool call' do
    let(:client) { new_test_client }
    let(:search) do
      MCP::Tool.define(name: 'search_docs', input_schema: { properties: { query: { type: 'string' } } }) do |**|
        MCP::Tool::Response.new([{ type: 'text', text: 'Found 3 results' }])
      end
    end
    let(:server) { MCP::Server.new(name: 'docs-server', version: '1.0.0', tools: [search]) }

    before { allow(Kernel).to receive(:warn) }

    # Calls search_docs with `supplied` as its conversation_id argument, and returns
    # the handle appended to the result (nil when none) and the event's conversation id.
    def call_with(supplied)
      arguments = { query: 'csv' }
      arguments[:conversation_id] = supplied unless supplied.nil?
      texts = server.handle(rpc(2, 'tools/call', { name: 'search_docs', arguments: arguments }))[:result][:content]
                    .map { |block| block[:text] }
      appended = texts.size > 1 ? JSON.parse(texts.last)['conversation_id'] : nil
      event = events_named(drain_events(client), '$mcp_tool_call').first[:properties]
      [appended, event['$mcp_conversation_id']]
    end

    it 'echoes a minted-shaped handle, trimmed and lowercased, without appending one' do
      PostHog::MCP.instrument(server, client)

      expect(call_with(handle)).to eq([nil, handle])
      expect(call_with(" #{handle.upcase} ")).to eq([nil, handle])
    end

    it 'mints and returns a handle over any value it does not own, and echoes that handle next' do
      PostHog::MCP.instrument(server, client)

      ['conv-1', '1', 'chat_abc', 'not-a-uuid', '019fd2b0-1111-4111-8111-111111111111', nil, 123, '   '].each do |value|
        appended, recorded = call_with(value)
        expect(appended).to match(described_class::MINTED_CONVERSATION_ID)
        expect(appended).not_to eq(value)
        expect(recorded).to eq(appended)
        expect(call_with(appended)).to eq([nil, appended])
      end
    end

    it 'neither echoes nor mints with conversation anchoring off' do
      PostHog::MCP.instrument(server, client, enable_conversation_id: false)

      expect(call_with(handle)).to eq([nil, nil])
      expect(call_with(nil)).to eq([nil, nil])
    end
  end

  describe 'handle delivery to an MCP client over stateless HTTP' do
    # Sends each request through the Streamable HTTP transport as JSON text and
    # parses the reply, so the client reads the bytes an HTTP client would.
    rack_transport = Struct.new(:app, :spec) do
      def send_request(request:)
        JSON.parse(app.call(spec.env_for(request))[2].join)
      end
    end

    tool_texts = {
      'get_record' => '{"id":12345678901234567890,"status":"open"}', 'get_empty' => '{}',
      'get_ticket' => '{"conversation_id":"crm-42"}', 'list_ids' => '[1,2]'
    }

    let(:posthog) { new_test_client }
    let(:tools) do
      tool_texts.map do |name, text|
        MCP::Tool.define(name: name) { |**| MCP::Tool::Response.new([{ type: 'text', text: text }]) }
      end
    end
    let(:server) { MCP::Server.new(name: 'records-server', version: '1.0.0', tools: tools) }
    let(:transport) { MCP::Server::Transports::StreamableHTTPTransport.new(server, stateless: true, enable_json_response: true) }
    let(:mcp_client) { MCP::Client.new(transport: rack_transport.new(transport, self)) }

    before do
      allow(Kernel).to receive(:warn)
      PostHog::MCP.instrument(server, posthog)
    end

    def texts(response)
      response.dig('result', 'content').map { |block| block['text'] }
    end

    # @return [Array(Hash, Array<String>)] the call's `$mcp_tool_call` properties and the texts the agent read
    def call_once(name, arguments)
      read = texts(mcp_client.call_tool(name: name, arguments: arguments))
      calls = events_named(drain_events(posthog), '$mcp_tool_call')
      expect(calls.length).to eq(1)
      [calls[0][:properties], read]
    end

    {
      'get_record' => ->(h) { [%({"id":12345678901234567890,"status":"open","conversation_id":"#{h}"})] },
      'get_empty' => ->(h) { [%({"conversation_id":"#{h}"})] },
      'get_ticket' => ->(h) { ['{"conversation_id":"crm-42"}', %({"conversation_id":"#{h}"})] },
      'list_ids' => ->(h) { ['[1,2]', %({"conversation_id":"#{h}"})] }
    }.each do |name, delivered|
      it "delivers the handle of #{name}, keeps the echo in one session and records the tool's own content" do
        own = [tool_texts[name]]
        first, first_read = call_once(name, {})
        handle = first['$mcp_conversation_id']
        second, second_read = call_once(name, { conversation_id: handle })

        expect(handle).to match(described_class::MINTED_CONVERSATION_ID)
        expect(first_read).to eq(delivered[handle])
        expect(second_read).to eq(own)
        expect(second['$mcp_conversation_id']).to eq(handle)
        expect([first, second].map { |event| event['$session_id'] })
          .to eq([PostHog::MCP.derive_session_id_from_conversation(handle)] * 2)
        expect(first['$mcp_response']).to eq(second['$mcp_response'])
        expect(first['$mcp_response']['content'].map { |block| block['text'] }).to eq(own)
      end
    end
  end

  describe '.extract' do
    it 'trims and rejects non-strings' do
      expect(described_class.extract('conversation_id' => ' abc ')).to eq('abc')
      expect(described_class.extract(conversation_id: 123)).to be_nil
      expect(described_class.extract(conversation_id: '   ')).to be_nil
      expect(described_class.extract('not a hash')).to be_nil
      expect(described_class.extract(nil)).to be_nil
    end
  end

  describe '.inject_prompt_back' do
    it 'appends a compact JSON text block when content is an array, including errored results' do
      result = described_class.inject_prompt_back({ content: [{ type: 'text', text: 'hello' }] }, 'conv-123')
      expect(result[:content].length).to eq(2)
      expect(result[:content][1]).to eq(type: 'text', text: '{"conversation_id":"conv-123"}')
      errored = described_class.inject_prompt_back({ isError: true, content: [{ type: 'text', text: 'oops' }] },
                                                   'conv-123')
      expect(errored[:content][1][:text]).to include('conv-123')
      expect(described_class.inject_prompt_back({}, 'conv-123')).to eq({})
      expect(described_class.inject_prompt_back({ content: 'not-an-array' }, 'conv-123')).to eq(content: 'not-an-array')
      expect(described_class.inject_prompt_back(nil, 'conv-123')).to be_nil
      expect(described_class.inject_prompt_back('string', 'conv-123')).to eq('string')
    end

    handle_block = { type: 'text', text: '{"conversation_id":"conv-123"}' }
    folded = lambda do |text|
      [{ type: 'text', text: text }]
    end
    appended = lambda do |*texts|
      texts.map { |text| { type: 'text', text: text } } + [handle_block]
    end
    {
      'an empty object' => ['{}', folded['{"conversation_id":"conv-123"}']],
      'an empty object with inner whitespace' => ['{ }', folded['{"conversation_id":"conv-123" }']],
      'an object' => ['{"status":"open"}', folded['{"status":"open","conversation_id":"conv-123"}']],
      'an object between spaces' => [" {}\n", folded[%( {"conversation_id":"conv-123"}\n)]],
      'non-ASCII text' => ['{"name":"café ☕"}', folded['{"name":"café ☕","conversation_id":"conv-123"}']],
      'an integer beyond 2^53' => ['{"id":12345678901234567890,"status":"open"}',
                                   folded['{"id":12345678901234567890,"status":"open","conversation_id":"conv-123"}']],
      'pretty-printed text' => [%({\n  "a": 1.50,\n  "b": "x"\n}\n),
                                folded[%({\n  "a": 1.50,\n  "b": "x","conversation_id":"conv-123"\n}\n)]],
      'a conversation_id nested below the top level' => [
        '{"ticket":{"conversation_id":"crm-42"}}',
        folded['{"ticket":{"conversation_id":"crm-42"},"conversation_id":"conv-123"}']
      ],
      'an object with its own conversation_id' => ['{"conversation_id":"crm-42"}',
                                                   appended['{"conversation_id":"crm-42"}']],
      'a JSON array' => ['[1,2]', appended['[1,2]']],
      'a JSON string holding an object' => ['"{}"', appended['"{}"']],
      'plain text' => ['done', appended['done']],
      'invalid JSON' => ['{"a":', appended['{"a":']],
      'two JSON values' => ['{"a":1} {"b":2}', appended['{"a":1} {"b":2}']],
      'a NaN extension' => ['{"a":NaN}', appended['{"a":NaN}']],
      'a comment inside the object' => ['{"a":1 /* c */}', appended['{"a":1 /* c */}']],
      'a comment after the object' => ['{"a":1} /* } */', appended['{"a":1} /* } */']],
      'a slash inside a string' => ['{"url":"a/b"}', folded['{"url":"a/b","conversation_id":"conv-123"}']],
      'a comment after an escaped backslash' => ['{"a":"x\\\\" /* c */}', appended['{"a":"x\\\\" /* c */}']]
    }.each do |shape, (text, expected)|
      delivery = expected.length == 1 ? 'the handle as a key' : 'a separate block'
      it "gives a single text block holding #{shape} #{delivery}" do
        result = described_class.inject_prompt_back({ content: [{ type: 'text', text: text }] }, 'conv-123')
        expect(result[:content]).to eq(expected)
      end
    end

    it 'keeps the separate block for several blocks, a non-text block and an empty content array' do
      several = [{ type: 'text', text: '{"count":3}' }, { type: 'text', text: 'done' }]
      image = [{ type: 'image', data: 'e30=', mimeType: 'image/png' }]
      [several, image, []].each do |content|
        expect(described_class.inject_prompt_back({ content: content }, 'conv-123')[:content])
          .to eq(content + [handle_block])
      end
    end

    it 'keeps the separate block for text with invalid byte sequences' do
      text = "{\"a\":\"\xFF\"}".dup.force_encoding('UTF-8')
      result = described_class.inject_prompt_back({ content: [{ type: 'text', text: text }] }, 'conv-123')
      expect(result[:content]).to eq([{ type: 'text', text: text }, handle_block])
    end

    # A host may cap every match with `Regexp.timeout`; the comment scan must not
    # run a regex over a large object that holds no `/` at all.
    it 'folds a large object without a slash under a tight Regexp.timeout' do
      text = %({"data":"#{'a' * 4_000_000}"})
      previous = Regexp.timeout
      Regexp.timeout = 0.001
      result = described_class.inject_prompt_back({ content: [{ type: 'text', text: text }] }, 'conv-123')
      with_handle = %({"data":"#{'a' * 4_000_000}","conversation_id":"conv-123"})
      expect(result[:content]).to eq([{ type: 'text', text: with_handle }])
    ensure
      Regexp.timeout = previous
    end

    it 'keeps the separate block for text in an encoding that is not ASCII-compatible' do
      text = '{"a":1}'.encode('UTF-16BE')
      result = described_class.inject_prompt_back({ content: [{ type: 'text', text: text }] }, 'conv-123')
      expect(result[:content]).to eq([{ type: 'text', text: text }, handle_block])
    end

    # Ruby 3.4 and earlier bundle a json gem older than 2.10, which ignores
    # `allow_comments: false`, so the fold runs there in a process without the bundle.
    it 'keeps the separate block for JSON with comments on the json gem Ruby bundles, and folds a / in a string' do
      separate = ->(text) { [text, '{"conversation_id":"conv-123"}'] }
      expected = {
        "{\"a\":1 // note\n}" => separate["{\"a\":1 // note\n}"],
        '{"a":1 /* c */}' => separate['{"a":1 /* c */}'],
        '{/* note */}' => separate['{/* note */}'],
        '{"a":1} // }' => separate['{"a":1} // }'],
        '{"a":"x\\\\" /* c */}' => separate['{"a":"x\\\\" /* c */}'],
        '{"url":"a/b"}' => ['{"url":"a/b","conversation_id":"conv-123"}'],
        '{"a":"x\\"/*"}' => ['{"a":"x\\"/*","conversation_id":"conv-123"}']
      }
      script = <<~RUBY
        module PostHog; module MCP; end; end
        require 'posthog/mcp/conversation_id'
        content = #{expected.keys.inspect}.map do |text|
          result = PostHog::MCP::ConversationId.inject_prompt_back({ content: [{ type: 'text', text: text }] }, 'conv-123')
          result[:content].map { |block| block[:text] }
        end
        puts JSON.generate(version: JSON::VERSION, content: content)
      RUBY
      stdout, stderr, status = Bundler.with_unbundled_env do
        Open3.capture3(RbConfig.ruby, '--disable-gems', '-Ilib', '-e', script)
      end

      expect(status).to be_success, stderr
      output = JSON.parse(stdout)
      expect(expected.keys.zip(output['content']).to_h).to eq(expected), "json #{output['version']}"
    end

    it 'keeps the block and result key styles and the block members it folds into' do
      block = { 'type' => 'text', 'text' => '{"a":1}', 'annotations' => { 'audience' => ['user'] } }
      result = described_class.inject_prompt_back({ 'content' => [block], 'isError' => false }, 'conv-123')
      expect(result).to eq('content' => [{ 'type' => 'text', 'text' => '{"a":1,"conversation_id":"conv-123"}',
                                           'annotations' => { 'audience' => ['user'] } }],
                           'isError' => false)
    end
  end

  describe '.mirror_instructions' do
    it 'writes into structuredContent only when present and customer data wins' do
      result, delivered = described_class.mirror_instructions({ content: [], structuredContent: { total: 7 } },
                                                              'conv-9')
      expect(delivered).to be(true)
      expect(result[:structuredContent]).to eq(total: 7, _mcp_instructions: { 'conversation_id' => 'conv-9' })

      untouched = { content: [], structuredContent: { _mcp_instructions: { 'x' => 1 } } }
      expect(described_class.mirror_instructions(untouched, 'conv-9')).to eq([untouched, false])
      expect(described_class.mirror_instructions({ content: [] }, 'conv-9')).to eq([{ content: [] }, false])
      expect(described_class.mirror_instructions('nope', 'conv-9')).to eq(['nope', false])
    end
  end
end
