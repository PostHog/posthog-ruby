# frozen_string_literal: true

require_relative 'spec_helper'

RSpec.describe PostHog::MCP::ClientConversation do
  {
    ['openai-mcp/1.0.0 (ChatGPT)', nil] => ['openai/session', true],
    ['openai-mcp/1.0.0', nil] => ['openai/session', false],
    ['openai-mcp/1.0.0 (Codex)', 'codex-mcp-client'] => ['openai/session', false],
    ['codex-mcp-client/0.40.0', nil] => ['sessionId', false],
    [nil, 'Visual Studio Code'] => ['vscode.conversationId', false],
    ['Claude-User', nil] => ['com.anthropic/session', false],
    ['claude-code/2.1.0 (cli)', nil] => ['com.anthropic/session', false],
    [nil, 'Anthropic/ClaudeAI'] => ['com.anthropic/session', false],
    [nil, 'claude-code'] => ['com.anthropic/session', false],
    ['Cursor/1.7.0 (darwin arm64)', nil] => ['gen_ai.conversation.id', false],
    [nil, 'Cursor'] => ['gen_ai.conversation.id', false],
    [nil, 'cursor-vscode'] => ['gen_ai.conversation.id', false],
    ['Claude-User-Agent/1.0', 'some-client'] => nil
  }.each do |(user_agent, client_name), expected|
    it "recognizes #{[user_agent, client_name].compact.join(' / ')}" do
      row = described_class.recognize(user_agent, client_name)

      expect(row && [row.key, row.handle_free]).to eq(expected)
    end
  end

  {
    'a printable ChatGPT id' => ['openai-mcp/1.0.0 (ChatGPT)', 'openai/session', 'v1/conv-1',
                                 'openai/session:v1/conv-1'],
    'a ChatGPT id with invalid UTF-8 bytes' => ['openai-mcp/1.0.0 (ChatGPT)', 'openai/session',
                                                "v1/\xFF".dup.force_encoding('UTF-8'), nil],
    'a non-String ChatGPT id' => ['openai-mcp/1.0.0 (ChatGPT)', 'openai/session', 42, nil],
    'a hosted connector id' => ['openai-mcp/1.0.0 (Codex)', 'openai/session', 'v1/conv-2',
                                'openai/session:v1/conv-2'],
    'a Codex uuid' => ['codex-mcp-client/0.40.0', 'sessionId', '019A4F2E-1C3D-7B8A-9E0F-CAFECAFECAFE',
                       'sessionId:019a4f2e-1c3d-7b8a-9e0f-cafecafecafe'],
    'a Codex id with invalid UTF-8 bytes' => ['codex-mcp-client/0.40.0', 'sessionId',
                                              "\xFF".dup.force_encoding('UTF-8'), nil],
    'a Claude id' => ['Claude-User', 'com.anthropic/session', 'sess_01AbC',
                      'com.anthropic/session:sess_01AbC'],
    'a Claude id with a control character' => ['Claude-User', 'com.anthropic/session', "sess\n01", nil],
    'a Cursor id' => ['Cursor/1.7.0', 'gen_ai.conversation.id', 'c0nv-42',
                      'gen_ai.conversation.id:c0nv-42'],
    'an empty Cursor id' => ['Cursor/1.7.0', 'gen_ai.conversation.id', '', nil]
  }.each do |name, (user_agent, key, value, expected)|
    it "reads #{name}" do
      row = described_class.recognize(user_agent, nil)

      expect(described_class.read(row, { key => value })).to eq(expected)
    end
  end
end
