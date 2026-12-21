# frozen_string_literal: true

require_relative 'spec_helper'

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
