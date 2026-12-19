# frozen_string_literal: true

require_relative 'spec_helper'
require 'rack'

module PostHogMcpInputRequiredSpec
  def self.ask(message, **params)
    { method: 'elicitation/create',
      params: { mode: 'form', message: message, requestedSchema: { type: 'object', properties: {} }, **params } }
  end
end

class PostHogMcpSpecInvoiceTool < MCP::Tool
  tool_name 'send_invoice'
  description 'Sends an invoice'
  class << self
    def call(server_context:, **)
      raise 'mail server is down' if server_context.input_response('confirm')&.dig(:content, :fail)
      return MCP::Tool::Response.new([{ type: 'text', text: 'sent' }]) if server_context.input_response('confirm')

      round
    end

    def round
      confirm = PostHogMcpInputRequiredSpec.ask('Send the invoice to ada@example.com?')
      MCP::Server::InputRequiredResult.new(input_requests: { confirm: confirm, a_roots: { method: 'roots/list' } },
                                           request_state: 'opaque-state')
    end
  end
end

class PostHogMcpSpecTwoStepTool < MCP::Tool
  tool_name 'delete_project'
  class << self
    def call(server_context:, **)
      return MCP::Tool::Response.new([{ type: 'text', text: 'deleted' }]) if server_context.input_response('type_name')

      step = server_context.input_response('confirm') ? 'type_name' : 'confirm'
      MCP::Server::InputRequiredResult.new(input_requests: { step => PostHogMcpInputRequiredSpec.ask(step) })
    end
  end
end

class PostHogMcpSpecStateOnlyTool < MCP::Tool
  tool_name 'retry_later'
  class << self
    def call(server_context:, **) # rubocop:disable Lint/UnusedMethodArgument -- the gem passes it to opt in
      MCP::Server::InputRequiredResult.new(request_state: 'opaque-state')
    end
  end
end

class PostHogMcpSpecSignInTool < MCP::Tool
  tool_name 'sign_in'
  class << self
    def call(server_context:, **)
      return MCP::Tool::Response.new([{ type: 'text', text: 'in' }]) if server_context.input_response('password')

      MCP::Server::InputRequiredResult.new(
        input_requests: { password: PostHogMcpInputRequiredSpec.ask('Confirm your sign-in') }
      )
    end
  end
end

class PostHogMcpSpecSummarizeTool < MCP::Tool
  tool_name 'summarize'
  class << self
    def call(**)
      draft = { method: 'sampling/createMessage', params: { systemPrompt: 'Reply to Ada Lovelace', maxTokens: 5 } }
      MCP::Server::InputRequiredResult.new(input_requests: { draft: draft })
    end
  end
end

# Returns the round as a plain Hash, which the gem sends as it is, whatever the client's revision.
class PostHogMcpSpecHashRoundTool < MCP::Tool
  tool_name 'hash_round'
  class << self
    attr_accessor :symbols, :strings

    def call(**)
      if strings
        return { 'resultType' => 'input_required', 'requestState' => 'opaque-state',
                 'inputRequests' => { 'confirm' => PostHogMcpInputRequiredSpec.ask('Send it to ada@example.com?') } }
      end
      unless symbols
        return { resultType: 'input_required', inputRequests: { confirm: PostHogMcpInputRequiredSpec.ask('Go?') },
                 requestState: 'opaque-state' }
      end

      form = { method: :'elicitation/create', params: { message: 'Go?', requestedSchema: { default: 'Ada' } } }
      { resultType: :input_required, inputRequests: { confirm: form }, requestState: 'opaque-state' }
    end
  end
end

# Fails after a round it never returns from the instrumented call: one it asked another server for.
class PostHogMcpSpecBrokenTool < MCP::Tool
  tool_name 'broken'
  class << self
    attr_accessor :before_raise

    def call(**)
      before_raise&.call
      raise 'disk full'
    end
  end
end

RSpec.describe 'PostHog::MCP input_required rounds' do
  let(:tools) do
    [PostHogMcpSpecInvoiceTool, PostHogMcpSpecTwoStepTool, PostHogMcpSpecStateOnlyTool, PostHogMcpSpecHashRoundTool,
     PostHogMcpSpecSignInTool, PostHogMcpSpecSummarizeTool, PostHogMcpSpecBrokenTool]
  end
  let(:client) { new_test_client }
  let(:server) { MCP::Server.new(name: 'spec-server', version: '9.9.9', tools: tools) }
  let(:modern_meta) do
    { 'io.modelcontextprotocol/protocolVersion' => '2026-07-28',
      'io.modelcontextprotocol/clientInfo' => { name: 'spec-client', version: '1.0.0' },
      'io.modelcontextprotocol/clientCapabilities' => { elicitation: {}, roots: {}, sampling: {} } }
  end
  before { allow(Kernel).to receive(:warn) }

  let(:accepted) { { confirm: { action: 'accept', content: { note: 'Ada Lovelace, 12 Baker Street' } } } }

  def rounds(events)
    events_named(events, '$mcp_input_required').map { |event| event[:properties] }
  end

  def calls(events)
    events_named(events, '$mcp_tool_call').map { |event| event[:properties] }
  end

  context 'with an instrumented 2026-07-28 server over Streamable HTTP' do
    let(:options) { {} }
    let(:transport) do
      MCP::Server::Transports::StreamableHTTPTransport.new(server, stateless: true, enable_json_response: true)
    end

    before { PostHog::MCP.instrument(server, client, **options) }

    def call(id, name, arguments: {}, **params)
      body = rpc(id, 'tools/call', { name: name, arguments: arguments, _meta: modern_meta, **params })
      parse(transport.call(env_for(body, 'mcp-protocol-version' => '2026-07-28', 'mcp-method' => 'tools/call',
                                         'mcp-name' => name)))
    end

    it 'records what a round asks, and what the user chose on the retry' do
      asked = call(1, 'send_invoice', arguments: { invoice_id: 42, context: 'billing the customer' })['result']
      expect(asked['resultType']).to eq('input_required')
      events = drain_events(client)
      expect(events.map { |event| event[:event] }).to eq(['$mcp_input_required'])
      round = rounds(events)[0]
      expect(round).to include('$mcp_tool_name' => 'send_invoice', '$mcp_protocol_version' => '2026-07-28',
                               '$mcp_input_request_methods' => ['roots/list', 'elicitation/create'])
      expect(round['$mcp_duration_ms']).to be >= 0
      expect(round['$mcp_input_requests'].to_a).to eq(
        [['a_roots', { 'method' => 'roots/list' }],
         ['confirm', { 'method' => 'elicitation/create',
                       'params' => { 'mode' => 'form', 'message' => 'Send the invoice to [redacted]?',
                                     'requestedSchema' => { 'type' => 'object', 'properties' => {} } } }]]
      )
      expect(round['$mcp_parameters']['request']).to include('method' => 'tools/call')
      expect(round['$mcp_parameters']['request']['params']).to include('name' => 'send_invoice',
                                                                       'arguments' => { 'invoice_id' => 42 })
      expect(round).not_to include('$mcp_is_error', '$mcp_resource_name', '$mcp_conversation_id', '$mcp_response',
                                   '$mcp_input_responses')

      done = call(2, 'send_invoice', arguments: { invoice_id: 42 }, requestState: asked['requestState'],
                                     inputResponses: accepted.merge(a_roots: { roots: [{ uri: 'file:///home/ada' }] }))
      expect(done['result']['content'][0]['text']).to eq('sent')
      retried = drain_events(client)
      expect(retried.map { |event| event[:event] }).to eq(['$mcp_tool_call'])
      expect(calls(retried)[0]).to include('$mcp_is_error' => false,
                                           '$mcp_input_responses' => { 'a_roots' => {},
                                                                       'confirm' => { 'action' => 'accept' } })
      sent = (events + retried).to_s
      ['opaque-state', 'Baker Street', 'file:///home/ada', 'ada@example.com'].each do |private_text|
        expect(sent).not_to include(private_text)
      end
    end

    context 'with capture_responses off' do
      let(:options) { { capture_responses: false } }

      it 'keeps each request\'s method and an elicitation\'s mode, and not what it asks' do
        call(1, 'send_invoice', arguments: { invoice_id: 42 })
        events = drain_events(client)
        round = rounds(events)[0]
        expect(round['$mcp_input_requests']).to eq('a_roots' => { 'method' => 'roots/list' },
                                                   'confirm' => { 'method' => 'elicitation/create',
                                                                  'params' => { 'mode' => 'form' } })
        expect(round['$mcp_input_request_methods']).to eq(['roots/list', 'elicitation/create'])
        expect(events.to_s).not_to include('Send the invoice', 'requestedSchema')
      end
    end

    [{ 'mode' => 'form' }, { 'mode' => 'url' }].each do |params|
      it "keeps mode #{params['mode']} on a request that is made without its content" do
        requests = { 'ask' => { 'method' => 'elicitation/create', 'params' => params.merge('message' => 'secret') } }
        expect(PostHog::MCP::InputRequired.without_content(requests))
          .to eq('ask' => { 'method' => 'elicitation/create', 'params' => params })
      end
    end

    ['ada@example.com', { 'note' => 'ada@example.com' }, 7, nil].each do |mode|
      it "drops mode #{mode.inspect}, which is not form or url" do
        requests = { 'ask' => { 'method' => 'elicitation/create', 'params' => { 'mode' => mode } } }
        expect(PostHog::MCP::InputRequired.without_content(requests))
          .to eq('ask' => { 'method' => 'elicitation/create' })
      end
    end

    it 'keeps the choice on a retry that fails' do
      call(1, 'send_invoice', inputResponses: { confirm: { action: 'accept', content: { fail: true } } })
      failed = calls(drain_events(client))[0]
      expect(failed).to include('$mcp_is_error' => true)
      expect(failed['$mcp_input_responses']).to eq('confirm' => { 'action' => 'accept' })
    end

    it 'records the first choice on the second round of a tool that asks twice' do
      call(1, 'delete_project')
      call(2, 'delete_project', inputResponses: accepted)
      done = call(3, 'delete_project', inputResponses: { type_name: { action: 'accept', content: {} } })
      expect(done['result']['content'][0]['text']).to eq('deleted')

      events = drain_events(client)
      first, second = rounds(events)
      expect(rounds(events).map { |round| round['$mcp_input_requests'].keys }).to eq([['confirm'], ['type_name']])
      expect(first).not_to include('$mcp_input_responses')
      expect(second['$mcp_input_responses']).to eq('confirm' => { 'action' => 'accept' })
      expect(calls(events).map { |call| call['$mcp_input_responses'] })
        .to eq([{ 'type_name' => { 'action' => 'accept' } }])
      expect(events.to_s).not_to include('Baker Street')
    end

    it 'records the choice for a question named like a secret' do
      call(1, 'sign_in')
      done = call(2, 'sign_in', inputResponses: { password: { action: 'accept', content: { password: 'hunter2' } } })
      expect(done['result']['content'][0]['text']).to eq('in')
      events = drain_events(client)
      expect(rounds(events)[0].dig('$mcp_input_requests', 'password', 'method')).to eq('elicitation/create')
      expect(calls(events)[0]['$mcp_input_responses']).to eq('password' => { 'action' => 'accept' })
      expect(events.to_s).not_to include('hunter2')
    end

    it 'keeps only the method of a request that is not an elicitation' do
      call(1, 'summarize')
      events = drain_events(client)
      expect(rounds(events)[0]['$mcp_input_requests']).to eq('draft' => { 'method' => 'sampling/createMessage' })
      expect(events.to_s).not_to include('Ada Lovelace')
    end

    it 'records a round that carries only requestState with nothing asked' do
      call(1, 'retry_later')
      events = drain_events(client)
      expect(rounds(events).size).to eq(1)
      expect(rounds(events)[0]).to include('$mcp_input_request_methods' => [], '$mcp_input_requests' => {})
      expect(events.to_s).not_to include('opaque-state')
    end

    it 'reads a round a tool returns as a plain Hash' do
      call(1, 'hash_round')
      expect(rounds(drain_events(client))[0]['$mcp_input_requests']['confirm']['params']['message']).to eq('Go?')
    end

    # The gem adds `resultType: 'complete'` beside it, so the client reads it as complete.
    it 'reads a round with String keys, and sends none of its private text' do
      PostHogMcpSpecHashRoundTool.strings = true
      call(1, 'hash_round')
      events = drain_events(client)
      expect(events.map { |event| event[:event] }).to eq(['$mcp_input_required'])
      expect(rounds(events)[0].dig('$mcp_input_requests', 'confirm', 'params', 'message'))
        .to eq('Send it to [redacted]?')
      expect(events.to_s).not_to include('opaque-state', 'ada@example.com')
    ensure
      PostHogMcpSpecHashRoundTool.strings = false
    end

    it 'reads a round whose result type and method are Symbols, as they are sent' do
      PostHogMcpSpecHashRoundTool.symbols = true
      expect(call(1, 'hash_round')['result']['resultType']).to eq('input_required')
      events = drain_events(client)
      expect(events.map { |event| event[:event] }).to eq(['$mcp_input_required'])
      expect(rounds(events)[0]['$mcp_input_requests']).to eq('confirm' => { 'method' => 'elicitation/create',
                                                                            'params' => { 'message' => 'Go?',
                                                                                          'requestedSchema' => {} } })
      expect(events.to_s).not_to include('opaque-state', 'Ada')
    ensure
      PostHogMcpSpecHashRoundTool.symbols = false
    end

    it 'leaves a round the client cannot answer as the failed call the gem makes it' do
      modern_meta['io.modelcontextprotocol/clientCapabilities'] = {}
      expect(call(1, 'send_invoice')['error']['message']).to include('capabilit')
      events = drain_events(client)
      expect(rounds(events)).to be_empty
      expect(calls(events)[0]).to include('$mcp_is_error' => true,
                                          '$mcp_error_type' => 'MCP::Server::MissingRequiredClientCapabilityError')
    end

    context 'with host callbacks' do
      let(:seen) { [] }
      let(:options) do
        { identify: ->(_request, _extra) { { distinct_id: 'user-1', groups: { organization: 'org_123' } } },
          event_properties: ->(request, _extra) { { asked_for: request[:params][:name] } },
          before_send: lambda do |payload|
            seen << payload['properties'].delete('$mcp_input_requests')
            payload
          end }
      end

      it 'applies identify, event_properties and before_send to a round' do
        call(1, 'send_invoice')
        event = events_named(drain_events(client), '$mcp_input_required')[0]
        expect(event[:distinct_id]).to eq('user-1')
        expect(seen.map(&:keys)).to eq([%w[a_roots confirm]])
        expect(event[:properties]).to include('asked_for' => 'send_invoice',
                                              '$groups' => { 'organization' => 'org_123' })
        expect(event[:properties]).not_to include('$mcp_input_requests', '$process_person_profile')
      end
    end
  end

  context 'with a client on an earlier revision' do
    let(:initialize_params) do
      { protocolVersion: '2025-11-25', capabilities: { elicitation: {}, roots: {} },
        clientInfo: { name: 'legacy-client', version: '1.0.0' } }
    end
    let(:answering_transport) do
      Class.new do
        def initialize(content) = @content = content

        def send_request(method, _params = nil)
          method == 'roots/list' ? { roots: [] } : { action: 'accept', content: @content }
        end
      end
    end

    before { PostHog::MCP.instrument(server, client, enable_exception_autocapture: false) }

    def open_session(capabilities: { elicitation: {}, roots: {} }, content: {})
      session = MCP::ServerSession.new(server: server, transport: answering_transport.new(content),
                                       session_id: 'legacy-session')
      session.handle(rpc(1, 'initialize', { **initialize_params, capabilities: capabilities }))
      session
    end

    def tool_call(name)
      rpc(2, 'tools/call', { name: name, arguments: {} })
    end

    def expect_failed_call(events)
      expect(rounds(events)).to be_empty
      expect(calls(events).size).to eq(1)
      expect(calls(events)[0]).to include('$mcp_is_error' => true, '$mcp_error_type' => 'input_required')
      expect(events.to_s).not_to include('opaque-state')
    end

    it 'records a failed call when there is no session to ask through' do
      server.handle(rpc(1, 'initialize', initialize_params))
      expect(server.handle(tool_call('send_invoice'))[:error]).not_to be_nil
      expect_failed_call(drain_events(client))
    end

    it 'records a failed call over stateless HTTP' do
      transport = MCP::Server::Transports::StreamableHTTPTransport.new(server, stateless: true,
                                                                               enable_json_response: true)
      response = parse(transport.call(env_for(tool_call('send_invoice'), 'mcp-protocol-version' => '2025-11-25')))
      expect(response['error']).not_to be_nil
      expect_failed_call(drain_events(client))
    end

    it 'records a failed call when the client lacks the capability' do
      expect(open_session(capabilities: {}).handle(tool_call('send_invoice'))[:error]).not_to be_nil
      expect_failed_call(drain_events(client))
    end

    it 'records a failed call when the gem gives up on a tool that keeps asking' do
      expect(open_session.handle(tool_call('retry_later'))[:error][:message]).to include('legacy shim rounds')
      expect_failed_call(drain_events(client))
    end

    it 'records a failed call when a tool returns the round as a plain Hash' do
      open_session.handle(tool_call('hash_round'))
      events = drain_events(client)
      expect_failed_call(events)
      expect(calls(events)[0]['$mcp_error_message']).to include('before 2026-07-28 cannot receive')
    end

    it 'records one successful call when the gem answers the round through the session' do
      expect(open_session.handle(tool_call('delete_project'))[:result][:content][0][:text]).to eq('deleted')
      events = drain_events(client)
      expect(rounds(events)).to be_empty
      expect(calls(events).size).to eq(1)
      expect(calls(events)[0]).to include('$mcp_is_error' => false)
      expect(calls(events)[0]).not_to include('$mcp_error_type', '$mcp_input_responses')
    end

    it 'does not blame a failure after the gem answered the round on the round' do
      expect(open_session(content: { fail: true }).handle(tool_call('send_invoice'))[:error]).not_to be_nil
      failed = calls(drain_events(client))[0]
      expect(failed).to include('$mcp_is_error' => true)
      expect(failed['$mcp_error_type']).not_to eq('input_required')
    end

    it 'does not blame a failure on a round another call or server returned' do
      other = MCP::Server.new(name: 'other', version: '1', tools: tools)
      [server, other].each do |inner|
        PostHogMcpSpecBrokenTool.before_raise = -> { inner.handle(tool_call('send_invoice')) }
        open_session.handle(tool_call('broken'))
        broken = calls(drain_events(client)).find { |call| call['$mcp_tool_name'] == 'broken' }
        expect(broken).to include('$mcp_is_error' => true)
        expect(broken['$mcp_error_type']).not_to eq('input_required')
      end
    ensure
      PostHogMcpSpecBrokenTool.before_raise = nil
    end
  end

  context 'when a prompt asks for input' do
    it 'captures neither the round nor the retry fields' do
      server.define_prompt(name: 'greet') do |_args, server_context:| # rubocop:disable Lint/UnusedBlockArgument -- opts in
        PostHogMcpSpecInvoiceTool.round
      end
      PostHog::MCP.instrument(server, client)
      result = server.handle(rpc(1, 'prompts/get', { name: 'greet', arguments: {}, _meta: modern_meta,
                                                     inputResponses: accepted, requestState: 'opaque-state' }))[:result]
      expect(result[:resultType]).to eq('input_required')
      events = drain_events(client)
      expect(events.map { |event| event[:event] }).to eq(['$mcp_prompt_get'])
      expect(events[0][:properties]['$mcp_parameters']['request']['params']).to include('name' => 'greet')
      ['opaque-state', 'Baker Street', 'ada@example.com'].each { |text| expect(events.to_s).not_to include(text) }
    end
  end

  describe 'PostHog::MCP.input_requests' do
    it 'reads a round and nothing else' do
      expect(PostHog::MCP.input_requests(PostHogMcpSpecInvoiceTool.round).keys).to eq(%w[a_roots confirm])
      expect(PostHog::MCP.input_requests({ 'resultType' => 'input_required', 'requestState' => 's' })).to eq({})
      [nil, 'input_required', [], {}, { content: [] }, { resultType: 'complete', inputRequests: {} }].each do |result|
        expect(PostHog::MCP.input_requests(result)).to be_nil
      end
    end
  end

  describe 'manual capture' do
    let(:client) { PostHog::MCP::Client.new(api_key: 'phc_test', test_mode: true) }

    after { client.shutdown(timeout: 2) }

    def round_with(requests, **fields)
      client.capture_input_required('send_invoice', input_requests: requests, **fields)
      rounds(drain_events(client))[0]
    end

    def choices_of(responses)
      client.capture_tool_call('send_invoice', input_responses: responses)
      calls(drain_events(client))[0]
    end

    def expect_fits(properties)
      expect(JSON.generate(properties).bytesize).to be < PostHog::Defaults::Message::MAX_BYTES - 1024
    end

    def message(text)
      round_with({ confirm: PostHogMcpInputRequiredSpec.ask(text) })
        .dig('$mcp_input_requests', 'confirm', 'params', 'message')
    end

    it 'records a round a dispatcher reads off the result, and the retry' do
      requests = PostHog::MCP.input_requests(PostHogMcpSpecInvoiceTool.round)
      round = round_with(requests, input_responses: accepted, parameters: { invoice_id: 42 }, duration_ms: 3,
                                   session_id: 'ses_1', properties: { env: 'test' })
      expect(round).to include('$mcp_tool_name' => 'send_invoice', '$mcp_duration_ms' => 3, '$session_id' => 'ses_1',
                               '$mcp_parameters' => { 'invoice_id' => 42 }, 'env' => 'test',
                               '$mcp_input_request_methods' => ['roots/list', 'elicitation/create'],
                               '$mcp_input_responses' => { 'confirm' => { 'action' => 'accept' } })
      expect(round['$mcp_input_requests'].keys).to eq(%w[a_roots confirm])

      call = choices_of(JSON.parse(JSON.generate(accepted)))
      expect(call['$mcp_input_responses']).to eq('confirm' => { 'action' => 'accept' })
      expect([round, call].to_s).not_to include('Baker Street')
    end

    it 'sends no choices for a call with no answers' do
      [nil, [], 'accept', 5].each do |responses|
        expect(choices_of(responses)).not_to include('$mcp_input_responses')
      end
      expect(choices_of({})['$mcp_input_responses']).to eq({})
    end

    it 'keeps only the method and params of an elicitation, without _meta or task' do
      request = { method: 'elicitation/create', _meta: { trace: 'x' }, id: 7,
                  params: { _meta: { trace: 'x' }, task: { ttl: 5 }, mode: 'form' } }
      expect(round_with({ ask: request })['$mcp_input_requests'])
        .to eq('ask' => { 'method' => 'elicitation/create', 'params' => { 'mode' => 'form' } })
    end

    it 'keeps only the method of any other request' do
      params = { systemPrompt: 'for ada@example.com', message: 'Hi Ada', requestedSchema: { title: 'Ada' } }
      methods = ['sampling/createMessage', 'roots/list', 'custom', 'Elicitation/Create']
      sent = round_with(methods.to_h { |method| [method, { method: method, params: params }] })
      expect(sent['$mcp_input_requests']).to eq(methods.to_h { |method| [method, { 'method' => method }] })
      # A method that is not text could hold anything.
      sent = round_with({ a: { method: { text: 'Ada' }, params: params }, b: { params: params } })
      expect(sent).to include('$mcp_input_requests' => { 'a' => {}, 'b' => {} }, '$mcp_input_request_methods' => [])
    end

    describe 'a round passed to capture_tool_call' do
      let(:round) do
        { 'resultType' => 'input_required', 'requestState' => 'opaque-state',
          'inputRequests' => { 'confirm' => PostHogMcpInputRequiredSpec.ask('Ask ada@example.com') } }
      end

      it 'warns once and sends nothing' do
        warnings = []
        allow(PostHog::MCP::Log).to receive(:warn) { |_options, message| warnings << message }
        object = PostHogMcpSpecInvoiceTool.round
        [round, round.transform_keys(&:to_sym), object, round].each do |response|
          client.capture_tool_call('send_invoice', response: response, input_responses: accepted)
        end
        expect(drain_events(client)).to be_empty
        expect(warnings.size).to eq(1)
        expect(warnings[0]).to include('capture_input_required')
        expect(warnings[0]).not_to include('opaque-state', 'ada@example.com')

        client.capture_tool_call('send_invoice', response: { content: [] })
        expect(drain_events(client).map { |event| event[:event] }).to eq(['$mcp_tool_call'])
        PostHog::MCP::Client.new(api_key: 'phc_other', test_mode: true)
                            .tap { |other| other.capture_tool_call('t', response: round) }.shutdown(timeout: 2)
        expect(warnings.grep(/capture_input_required/).size).to eq(2)
      end

      it 'sends the failed call without it' do
        client.capture_tool_call('send_invoice', response: round, is_error: true, error_type: 'timeout',
                                                 input_responses: accepted)
        events = drain_events(client)
        expect(events.map { |event| event[:event] }).to contain_exactly('$mcp_tool_call', '$exception')
        expect(calls(events)[0]).to include('$mcp_is_error' => true, '$mcp_error_type' => 'timeout',
                                            '$mcp_input_responses' => { 'confirm' => { 'action' => 'accept' } })
        expect(calls(events)[0]).not_to include('$mcp_response')
        expect(events.to_s).not_to match(/opaque-state|ada@example/)
      end

      it 'does not send it as the error of a failed call' do
        client.capture_tool_call('send_invoice', error: round, is_error: true)
        events = drain_events(client)
        expect(calls(events)[0]['$mcp_error_message']).to eq('Tool send_invoice returned an error')
        expect(events.to_s).not_to match(/opaque-state|ada@example/)
      end
    end

    it 'sorts by key and keeps at most 100 entries' do
      requests = (0...120).to_a.reverse.to_h { |index| [format('k%03d', index), { method: 'roots/list' }] }
      round = round_with(requests, input_responses: requests)
      expected = (0...100).map { |index| format('k%03d', index) }
      expect(round['$mcp_input_requests'].keys).to eq(expected)
      expect(round['$mcp_input_responses'].keys).to eq(expected)
      expect(round['$mcp_input_request_methods'].size).to eq(100)
    end

    it 'takes models and Rails params as it takes Hashes' do
      answer = Struct.new(:action, :content)
      # `to_h` raises on unpermitted Rails params, as it does here.
      rails_params = Class.new do
        def initialize(hash) = @hash = hash
        def to_h = raise('unpermitted')
        def to_unsafe_h = @hash
      end
      expect(choices_of({ confirm: answer.new('decline', { note: 'Baker Street' }) })['$mcp_input_responses'])
        .to eq('confirm' => { 'action' => 'decline' })
      params = rails_params.new({ 'confirm' => rails_params.new({ 'action' => 'cancel' }) })
      expect(choices_of(params)['$mcp_input_responses']).to eq('confirm' => { 'action' => 'cancel' })

      ask = Class.new { def to_h = { method: 'elicitation/create', params: { message: 'Go?' } } }
      round = round_with({ confirm: ask.new })
      expect(round['$mcp_input_requests'])
        .to eq('confirm' => { 'method' => 'elicitation/create', 'params' => { 'message' => 'Go?' } })
    end

    it 'keeps no part of an answer whose action is not one of the three choices' do
      others = ['Accept', 'accepted', ' accept', '', 'https://svc:hunter2@a.test', 'x' * 5000]
      responses = others.each_with_index.to_h { |action, index| [index.to_s, { action: action }] }
      expect(choices_of(responses)['$mcp_input_responses'].values.uniq).to eq([{}])

      responses = { a: { action: 5 }, b: { roots: [{ uri: 'file:///home/ada' }] }, c: 'accept', d: nil,
                    e: [%w[action x]] }
      expect(choices_of(responses)['$mcp_input_responses'])
        .to eq('a' => {}, 'b' => {}, 'c' => {}, 'd' => {}, 'e' => {})
    end

    it 'reads keys and methods that are not valid text' do
      keys = ["a\xff", "b\xff".b, 'cé'.b, 'dé'.encode('UTF-16LE')]
      sent = round_with(keys.to_h { |key| [key, { method: key }] }, input_responses: keys.to_h { |key| [key, {}] })
      expect(sent['$mcp_input_request_methods']).to contain_exactly("a\ufffd", "b\ufffd", 'cé', 'dé')
      expect(sent['$mcp_input_responses'].keys).to contain_exactly("a\ufffd", "b\ufffd", 'cé', 'dé')
    end

    it 'never raises on input it cannot read' do
      unreadable = Class.new { def to_h = raise('cannot read') }.new
      [nil, 'elicitation/create', ['a'], 5, unreadable].each do |requests|
        round = round_with(requests, input_responses: requests)
        expect(round).to include('$mcp_input_requests' => {}, '$mcp_input_request_methods' => [])
        expect(round).not_to include('$mcp_input_responses')
      end
      expect(choices_of({ a: unreadable, b: { action: 'accept' } })['$mcp_input_responses'])
        .to eq('a' => {}, 'b' => { 'action' => 'accept' })
      cyclic = { method: 'roots/list' }
      cyclic[:params] = { self: cyclic }
      requests = { a: unreadable, b: 'text', c: { method: 5, params: 'text' }, d: cyclic,
                   5 => { method: 'roots/list' } }
      expect(round_with(requests, input_responses: requests)['$mcp_input_request_methods'])
        .to eq(['roots/list', 'roots/list'])
    end

    describe 'redaction' do
      it 'masks personal data and credentials in a message' do
        {
          'Send it to ada@example.com?' => 'Send it to [redacted]?',
          'Call +30 210 1234567?' => 'Call [redacted]?',
          'Charge 4111 1111 1111 1111?' => 'Charge [redacted]?',
          'Allow 10.1.2.3?' => 'Allow [redacted]?',
          'Use 078-05-1120?' => 'Use [redacted]?',
          'Use phc_AbCdEfGhIjKlMnOpQrStUvWx?' => 'Use [redacted]?',
          # The phone pattern would redact only the middle of this token.
          'Use phx_AbCdEfGhIj-415-555-0142-KlMn' => 'Use [redacted]',
          'Delete project 42?' => 'Delete project 42?'
        }.each { |text, masked| expect(message(text)).to eq(masked) }
      end

      it 'masks an email and a credential inside a URL in a message' do
        expect(message('Confirm https://example.com/?email=ada@example.com&token=abc now'))
          .to eq('Confirm https://example.com/?email=[redacted]&token=[redacted] now')
        # The email pattern reads the end of this password as an address.
        expect(message('Open https://svc:hunter2!pw@example.com/doc')).to eq('Open https://[redacted]/doc')
      end

      it 'masks a message past the length a scan reads' do
        limit = PostHog::MCP::Truncation::MAX_REQUEST_MESSAGE_LENGTH
        # A URL whose `@` is past everything the scan reads.
        long = "#{'x ' * 1000}https://svc:#{'p' * 5000}@example.com ada@example.com"
        expect(message(long)).not_to match(/svc|pp|ada/)
        # The same, with no space to cut at and the URL encoded inside another one.
        nested = "https://a.test/?u=https%3A%2F%2Fsvc%3A#{'p' * 5000}%40b.test"
        expect(message(nested)).not_to match(/svc|pp/)
        # An identifier that the limit cuts in two.
        %w[ada@example.com 4111-1111-1111-1111].each do |secret|
          (1..secret.length).each do |offset|
            text = "#{'x ' * ((limit - offset) / 2)}#{' ' if (limit - offset).odd?}#{secret} #{'y ' * 2000}"
            expect(message(text)).not_to match(/ada|4111/)
          end
        end
        # Redacted emails pull a card number that the wider cut splits back under the limit.
        cut = limit + PostHog::MCP::Sanitization::SCAN_MARGIN
        emails = "#{'e' * 60}@example.com " * ((cut / 73) - 1)
        text = "#{emails}#{'x' * (cut - emails.length - 11)} 4111 1111 1111 1111 #{'y ' * 2000}"
        expect(message(text)).not_to include('4111')
      end

      it 'cuts a masked message to 2,048 characters, the marker included' do
        expect(message('x ' * 1024)).to eq('x ' * 1024)
        expect(message('x ' * 1200)).to eq("#{('x ' * 1200)[0, 2045]}...")
        expect(message('x ' * 5000)).to eq("#{('x ' * 5000)[0, 2045]}...")
        expect(message('確認' * 5000)).to eq("#{('確認' * 5000)[0, 2045]}...")
        # A cut through a marker must not let the marker be written again and grow the text.
        (2020..2050).each do |length|
          text = "#{'x ' * (length / 2)}#{'x' if length.odd?} https://a.test/?token=abc&b=c"
          expect(message(text).length).to be <= 2048
        end
      end

      it 'drops pre-filled form values and keeps a field named default' do
        schema = { type: 'object', default: { name: 'Ada' },
                   properties: { name: { type: 'string', default: 'Ada Lovelace', title: 'Name' },
                                 default: { type: 'string', default: 'Ada' },
                                 properties: { type: 'object', default: 'Ada',
                                               properties: { city: { 'default' => 'Ada' } } } },
                   anyOf: [{ default: 'Ada', properties: { x: { default: 'Ada' } } }],
                   '$defs': { default: { type: 'string', default: 'Ada' } },
                   items: { default: %w[Ada] }, required: %w[default name] }
        params = { message: 'Go?', default: 'kept', requestedSchema: schema }
        sent = round_with({ a: { method: 'elicitation/create', params: params } })
        expect(sent.dig('$mcp_input_requests', 'a', 'params')).to eq(
          'message' => 'Go?', 'default' => 'kept',
          'requestedSchema' => {
            'type' => 'object',
            'properties' => { 'name' => { 'type' => 'string', 'title' => 'Name' }, 'default' => { 'type' => 'string' },
                              'properties' => { 'type' => 'object', 'properties' => { 'city' => {} } } },
            'anyOf' => [{ 'properties' => { 'x' => {} } }], '$defs' => { 'default' => { 'type' => 'string' } },
            'items' => {}, 'required' => %w[default name]
          }
        )
        expect(sent.to_s).not_to include('Ada')
      end

      it 'drops pre-filled values in a schema that is a model' do
        field = Struct.new(:type, :default, keyword_init: true).new(type: 'string', default: 'Ada')
        model = Class.new do
          def initialize(hash) = @hash = hash
          def to_h = @hash
        end
        schema = model.new({ type: :object, default: 'Ada', properties: { name: { default: 'Ada' }, city: field } })
        sent = round_with({ a: { method: 'elicitation/create', params: { requestedSchema: schema } } })
        expect(sent.dig('$mcp_input_requests', 'a', 'params', 'requestedSchema'))
          .to eq('type' => 'object', 'properties' => { 'name' => {}, 'city' => {} })
      end

      it 'redacts credentials in keys, then cuts them to 256 characters' do
        keys = { 'https://svc:hunter2@a.test' => 'https://[redacted]@a.test',
                 'id phc_AbCdEfGhIjKlMnOpQrStUvWx' => 'id [redacted]',
                 'Get_Organization_Memberships' => 'Get_Organization_Memberships',
                 'k' * 300 => "#{'k' * 253}...",
                 "https://b.test/q3.pdf?token=#{'A' * 1300}&X-Amz-Signature=abc123" => 'https://b.test/q3.pdf?token=[redacted]...',
                 "https://svc:#{'p' * 5000}@c.test" => 'https://[redacted]...',
                 'sk-proj-Ab1Cd2Ef3Gh4Ij5Kl6Mn7' => '[redacted]',
                 'vendor/%3Dsk-proj-Ab1Cd2Ef3Gh4Ij5Kl6Mn7' => 'vendor/%3D[redacted]',
                 'task-confirm-delete-production' => 'task-confirm-delete-production',
                 "x eyJ#{'h' * 5000}.payload.signature" => 'x [redacted]...',
                 "y -----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----" => 'y [redacted]',
                 "data:image/png;base64,#{'A' * 11_000}" =>
                   '[binary data redacted - not supported by PostHog MCP analytics]',
                 'A' * 11_000 => '[binary data redacted - not supported by PostHog MCP analytics]',
                 "#{'A' * 11_000} and more" => "#{'A' * 253}..." }
        sent = round_with(keys.transform_values { { method: 'roots/list' } },
                          input_responses: keys.transform_values { { action: 'accept' } })
        expect(sent['$mcp_input_requests'].keys).to match_array(keys.values.uniq)
        expect(sent['$mcp_input_responses'].keys).to match_array(keys.values.uniq)
        expect(sent['$mcp_input_requests'].values.uniq).to eq([{ 'method' => 'roots/list' }])
      end

      it 'keeps the entry whose key as received sorts first when keys become equal' do
        answers = { "#{'k' * 300}b" => { action: 'decline' }, "#{'k' * 300}a" => { action: 'accept' } }
        expect(choices_of(answers)['$mcp_input_responses']).to eq("#{'k' * 253}..." => { 'action' => 'accept' })
        requests = { 'https://b:c@a.test' => { method: 'roots/list' }, 'https://a:c@a.test' => { method: 'a' } }
        expect(round_with(requests)['$mcp_input_requests']).to eq('https://[redacted]@a.test' => { 'method' => 'a' })
      end

      it 'keeps an entry whose key names a credential, and redacts inside it' do
        answers = { password: { action: 'accept', content: { password: 'hunter2' } }, token: { action: 'decline' } }
        requests = { password: PostHogMcpInputRequiredSpec.ask('Go?'),
                     api_key: { method: 'elicitation/create', params: { api_key: 'hunter2' } } }
        round = round_with(requests, input_responses: answers)
        expect(round.dig('$mcp_input_requests', 'password', 'params', 'message')).to eq('Go?')
        expect(round.dig('$mcp_input_requests', 'api_key'))
          .to eq('method' => 'elicitation/create', 'params' => { 'api_key' => '[redacted]' })
        call = choices_of(answers)
        [round, call].each do |properties|
          expect(properties['$mcp_input_responses'])
            .to eq('password' => { 'action' => 'accept' }, 'token' => { 'action' => 'decline' })
          expect(properties.to_s).not_to include('hunter2')
        end
      end

      it 'redacts and cuts the keys inside a request' do
        links = { 'https://b.test/?X-Amz-Signature=abc123' => 'b', 'https://svc:hunter2@a.test' => 'second',
                  'https://aaa:hunter2@a.test' => 'first', 'k' * 300 => 'long' }
        sent = round_with({ a: { method: 'elicitation/create', params: { links: [links] } } })
        expect(sent.dig('$mcp_input_requests', 'a', 'params', 'links'))
          .to eq([{ 'https://b.test/?X-Amz-Signature=[redacted]' => 'b', 'https://[redacted]@a.test' => 'first',
                    "#{'k' * 253}..." => 'long' }])
      end

      it 'redacts only credentials in the rest of a request' do
        params = { mode: 'url', url: 'https://svc:hunter2@auth.test/start?token=abc&user=ada@example.com',
                   password: 'hunter2', note: 'ada@example.com' }
        request = round_with({ auth: { method: 'elicitation/create', params: params } })['$mcp_input_requests']['auth']
        expect(request['params']).to eq(
          'mode' => 'url', 'url' => 'https://[redacted]@auth.test/start?token=[redacted]&user=ada@example.com',
          'password' => '[redacted]', 'note' => 'ada@example.com'
        )
      end

      it 'reads no more of a string than can be sent' do
        seen = []
        allow(PostHog::MCP::UrlCredentials).to receive(:redact).and_wrap_original do |original, text|
          seen << text.length
          original.call(text)
        end
        long = 'a:?b=c&' * 100_000
        sent = round_with({ "a#{long}": { method: 'elicitation/create', params: { url: long, message: long } },
                            b: { method: long } })
        expect(sent['$mcp_input_requests'].keys[0]).to start_with('aa:?b=c&a:?b=c&')
        expect(seen).not_to be_empty
        expect(seen.max).to be <= PostHog::MCP::Truncation::MAX_STRING_LENGTH + PostHog::MCP::Sanitization::SCAN_MARGIN
      end

      it 'redacts a whole method before cutting it to 256 characters' do
        methods = ["custom://user:#{'p' * 2000}@host", 'custom/phc_AbCdEfGhIjKlMnOpQrStUvWx',
                   "custom://user:#{'p' * 500}@host", 'vendor/sk-proj-Ab1Cd2Ef3Gh4Ij5Kl6Mn7',
                   'tools/Get_Organization_Memberships', 'x' * 5000]
        requests = methods.each_with_index.to_h { |method, index| [index.to_s, { method: method }] }
        sent = round_with(requests)
        expected = ['custom://[redacted]...', 'custom/[redacted]', 'custom://[redacted]@host', 'vendor/[redacted]',
                    'tools/Get_Organization_Memberships', "#{'x' * 253}..."]
        expect(sent['$mcp_input_request_methods']).to eq(expected)
        expect(sent['$mcp_input_requests'].values).to eq(expected.map { |method| { 'method' => method } })
        expect(sent.to_s).not_to match(/user:p|phc_|sk-proj/)
      end

      it 'masks a message that is not a string, and reads other objects as text' do
        params = { message: { text: ['Send it to ada@example.com'], password: 'x' }, url: URI('https://a:b@x.test/'),
                   mode: :form }
        sent = round_with({ a: { method: 'elicitation/create', params: params } })
        expect(sent.dig('$mcp_input_requests', 'a', 'params'))
          .to eq('message' => { 'text' => ['Send it to [redacted]'], 'password' => '[redacted]' },
                 'url' => 'https://[redacted]@x.test/', 'mode' => 'form')
        expect(message(:'ada@example.com')).to eq('[redacted]')
      end

      it 'redacts a long JWT in brackets in a message and a schema' do
        jwt = "eyJhbGciOiJSUzI1NiJ9.#{'eyJzdWIiOiIxMjM0NTY3ODkwIn0' * 8}.#{'SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV' * 3}"
        expect(jwt.length).to be > 200
        params = { message: "Confirm (#{jwt})?", requestedSchema: { title: "Token [#{jwt}]" } }
        sent = round_with({ a: { method: 'elicitation/create', params: params } })
        expect(sent.dig('$mcp_input_requests', 'a', 'params'))
          .to eq('message' => 'Confirm ([redacted])?', 'requestedSchema' => { 'title' => 'Token [[redacted]]' })
      end

      it 'redacts a known secret in a message and a schema' do
        key = 'sk-proj-Ab1Cd2Ef3Gh4Ij5Kl6Mn7'
        params = { message: "Use #{key}?", requestedSchema: { title: "Use #{key}" } }
        sent = round_with({ a: { method: 'elicitation/create', params: params } })
        expect(sent.dig('$mcp_input_requests', 'a', 'params'))
          .to eq('message' => 'Use [redacted]?', 'requestedSchema' => { 'title' => 'Use [redacted]' })
      end

      # Ten times the time it takes here. Without the limits these take seconds.
      it 'reads a JWT only where a word starts, so a name of eyJ costs no more than another' do
        jwt = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NSJ9.c2lnbmF0dXJlMTIz'
        expect(PostHog::MCP::Sanitization.sanitize_name("token=#{jwt}")).to eq('token=[redacted]')
        timed = lambda do |name|
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          20.times { PostHog::MCP::Sanitization.sanitize_name(name) }
          Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        end
        timed.call('eyJ' * 426)
        expect(timed.call('eyJ' * 426)).to be < [timed.call('a' * 1278) * 3, 0.01].max
      end

      it 'costs what can be sent, not what was received' do
        megabyte = 1_000_000
        texts = { words: 'long name ' * (megabyte / 10), base64: 'A' * megabyte, emails: 'a@b.cc ' * (megabyte / 7),
                  urls: 'a://b:c@d?e=f&' * (megabyte / 14), digits: '1-' * (megabyte / 2) }
        texts.each do |name, text|
          params = { message: text, title: text }
          requests = (0...100).to_h { |index| ["#{index} #{text}", { method: "#{index} #{text}", params: params }] }
          requests["zz #{text}"] = { method: 'elicitation/create', params: params }
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          round_with(requests, input_responses: requests)
          seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
          expect(seconds).to be < 5, "#{name} took #{seconds.round(2)}s"
        end
      end

      it 'shrinks the requests with the parameters and keeps every method' do
        big = { notes: (0...50).to_h { |index| [index.to_s, 'n' * 90] } }
        numbers = { ids: (1000...1100).to_a }
        [[big, big], [numbers, numbers], [{ message: 'Go now? ' * 500 }, 'p' * 50_000]].each do |params, parameters|
          requests = (0...100).to_h { |index| [index.to_s, { method: 'elicitation/create', params: params }] }
          sent = round_with(requests, parameters: { arguments: Array.new(40, parameters) },
                                      input_responses: accepted)
          expect_fits(sent)
          expect(sent['$mcp_input_requests'].size).to eq(100)
          expect(sent['$mcp_input_requests'].values.map do |request|
            request['method']
          end.uniq).to eq(['elicitation/create'])
          expect(sent['$mcp_input_request_methods'].size).to eq(100)
          expect(sent).to include('$mcp_parameters',
                                  '$mcp_input_responses' => { 'confirm' => { 'action' => 'accept' } })
        end
      end

      it 'gives up the parameters before any method' do
        # Too short and too flat for the string and depth reductions.
        flat = (0...100).to_h { |index| ["argument_#{index}", 'n' * 100] }
        requests = (0...100).to_h { |index| [index.to_s, PostHogMcpInputRequiredSpec.ask('Go?')] }
        sent = round_with(requests, parameters: flat, properties: flat.transform_keys { |key| "own_#{key}" })
        expect_fits(sent)
        expect(sent['$mcp_input_requests'].values.map { |request| request['method'] })
          .to eq(['elicitation/create'] * 100)
        expect(sent).to include('$mcp_parameters', 'own_argument_99' => 'n' * 100)
      end

      # The opt-out matters most for an identified caller, whose event carries `$set`.
      it "never drops the host's own properties, or their opt-out of person profiles" do
        own = { '$process_person_profile' => false }.merge((0...99).to_h do |index|
          [format('%02d', index) + ('n' * 300), 1]
        end)
        answers = (0...100).to_h { |index| ["#{'\u{1f600}' * 40}#{format('%02d', index)}", { action: 'accept' }] }
        [nil, answers].each do |responses|
          client.capture_tool_call('t', distinct_id: 'user_1', set_properties: { plan: 'pro' }, properties: own,
                                        input_responses: responses)
          sent = calls(drain_events(client))[0]
          expect(sent).to include('$process_person_profile' => false, '$set' => { 'plan' => 'pro' })
          expect(sent.keys & own.keys).to match_array(own.keys)
        end
      end

      # Still too big after the usual cuts, because names cannot be cut. `main` sends
      # this. The last resort for rounds would make the parameters `"[Object]"`.
      it 'never shortens who or what the event belongs to' do
        id = "user_#{'x' * 115}"
        session = "ses_#{'s' * 150}"
        group = "org_#{'g' * 150}"
        answers = (0...100).to_h { |index| ["#{format('%02d', index)}#{'\u{1f600}' * 300}", { action: 'accept' }] }
        own = (0...99).to_h { |index| [format('%02d', index) + ('n' * 300), 1] }
        [{ input_responses: answers }, { properties: own }].each do |bulk|
          client.capture_tool_call('t', distinct_id: id, session_id: session, groups: { company: group },
                                        set_properties: { plan: 'pro' }, **bulk)
          event = drain_events(client).find { |sent| sent[:event] == '$mcp_tool_call' }
          expect(event[:distinct_id]).to eq(id)
          expect(event[:properties]).to include('$session_id' => session, '$groups' => { 'company' => group })
        end
      end

      it 'leaves the size of an event without a round as it was' do
        own = (0...99).to_h { |index| [format('%02d', index) + ('n' * 300), 1] }
        client.capture_tool_call('t', parameters: { arguments: { a: 1 } }, properties: own)
        expect(calls(drain_events(client))[0]['$mcp_parameters']).to eq('arguments' => '[Object]')
      end

      it 'fits 100 long answer keys without changing a choice' do
        answers = (0...100).to_h { |index| [format('%03d', index) + ('k' * 1997), { action: 'accept' }] }
        call = choices_of(answers)
        expect_fits(call)
        expect(call['$mcp_input_responses'].keys).to eq(answers.keys.map { |key| "#{key[0, 253]}..." })
        expect(call['$mcp_input_responses'].values.uniq).to eq([{ 'action' => 'accept' }])

        # With as many long request keys, the keys are cut further and every entry stays.
        round = round_with(answers.transform_values { { method: 'roots/list' } }, input_responses: answers)
        expect_fits(round)
        expect(round['$mcp_input_requests'].size).to eq(100)
        expect(round['$mcp_input_requests'].values.map { |request| request['method'] }.uniq).to eq(['roots/list'])
        expect(round['$mcp_input_responses'].values.uniq).to eq([{ 'action' => 'accept' }])
      end

      it 'keeps every method when only long names are left to cut' do
        # The keys differ only past the length they are cut to here.
        requests = (0...100).to_h do |index|
          number = format('%02d', index)
          ["#{'😀' * 40}#{number}#{'😀' * 300}", { method: "#{number}#{'😀' * 300}" }]
        end
        properties = (0...100).to_h { |index| ["own_#{index}", 'n' * 100] }
        round = round_with(requests, input_responses: requests.transform_values { { action: 'cancel' } },
                                     properties: properties)
        expect_fits(round)
        expect(round['$mcp_input_requests'].values.map { |request| request['method'][0, 2] })
          .to match_array((0...100).map { |index| format('%02d', index) })
        expect(round['$mcp_input_request_methods'].size).to eq(100)
        expect(round['$mcp_input_responses'].size).to eq(100)
        expect(round['$mcp_input_responses'].values.uniq).to eq([{ 'action' => 'cancel' }])
      end
    end
  end
end
