# frozen_string_literal: true

# rubocop:disable Layout/LineLength

require_relative 'spec_helper'

RSpec.describe PostHog::MCP::Sanitization do
  binary = '[binary data redacted - not supported by PostHog MCP analytics]'

  describe '.sanitize_captured_value' do
    it 'redacts sensitive keys and PostHog tokens' do
      expect(described_class.sanitize_captured_value('authorization' => 'Bearer x', 'api_key' => 'k', 'safe' => 'keep'))
        .to eq('authorization' => '[redacted]', 'api_key' => '[redacted]', 'safe' => 'keep')
      value = 'Default project token api_token: phc_123456789012345678901234567890.'
      expect(described_class.sanitize_captured_value(value)).to eq('Default project token api_token: [redacted].')
    end

    it 'redacts base64-looking strings at and above the size gate only' do
      expect(described_class.sanitize_captured_value("#{'A' * 10_239}=")).to eq(binary)
      expect(described_class.sanitize_captured_value("#{'A' * 10_238}=")).to eq("#{'A' * 10_238}=")
      expect(described_class.sanitize_captured_value("data:image/png;base64,#{'A' * 12_000}")).to eq(binary)
      expect(described_class.sanitize_captured_value("#{'A-_' * 4000}=")).to eq(binary)
      prose = 'Hello, world! This is NOT base64. ' * 400
      expect(described_class.sanitize_captured_value(prose)).to eq(prose)
      expect(described_class.sanitize_captured_value('level1' => { 'data' => 'A' * 11_000 }))
        .to eq('level1' => { 'data' => binary })
    end

    it 'keeps literal plus signs when percent-decoding base64 data URLs' do
      url = "data:application/octet-stream;base64,#{'++//' * 3000}"
      expect(described_class.sanitize_captured_value(url)).to eq(binary)
      expect(described_class.sanitize_captured_value("data:image/png;base64,#{'A%2BB/' * 2500}")).to eq(binary)
    end

    it 'redacts a private key block whole, keeping the text around it' do
      # This body line survives word-by-word entropy detection on its own: it has
      # two lowercase `/`-separated segments, so it reads as a path. The block
      # must not depend on that heuristic.
      path_like = 'fnjv/87b1pybnOeVFm/c/oO4xX5sBmCi6GCRnw4WOAvKbBEtMobMdZVh6gSm5ni3'
      pem = "-----BEGIN RSA PRIVATE KEY-----\n#{path_like}\nMIIEpAIBAAKCAQEAx7Vn9s\n-----END RSA PRIVATE KEY-----"
      out = described_class.sanitize_captured_value("here you go:\n#{pem}\nthanks!")
      expect(out).not_to include(path_like)
      expect(out).not_to include('MIIEpAIBAAKCAQEAx7Vn9s')
      expect(out).to include('here you go:', '[redacted]', 'thanks!')
    end

    it 'redacts every private key spelling, including truncated and repeated blocks' do
      body = 'MIIEpAIBAAKCAQEAx7Vn9sQq2mKpL4tRbY8wZ3fH6jD1nC5vB0aX'
      ['RSA PRIVATE KEY', 'EC PRIVATE KEY', 'PRIVATE KEY', 'ENCRYPTED PRIVATE KEY', 'OPENSSH PRIVATE KEY',
       'PGP PRIVATE KEY BLOCK'].each do |label|
        block = "-----BEGIN #{label}-----\n#{body}\n-----END #{label}-----"
        expect(described_class.sanitize_captured_value(block)).not_to include(body)
      end

      # A block whose END marker never arrives still loses its body.
      expect(described_class.sanitize_captured_value("-----BEGIN RSA PRIVATE KEY-----\n#{body}"))
        .not_to include(body)
      two = "-----BEGIN RSA PRIVATE KEY-----\n#{body}\n-----END RSA PRIVATE KEY-----"
      expect(described_class.sanitize_captured_value("#{two}\nand again\n#{two}")).not_to include(body)
    end

    it 'leaves prose that merely mentions a private key alone' do
      ['my private key is in 1password', 'rotate the PRIVATE KEY next week', 'see docs/private-key.md'].each do |text|
        expect(described_class.sanitize_captured_value(text)).to eq(text)
      end
    end

    it 'passes non-strings through and redacts other vendors\' credentials per word' do
      expect(described_class.sanitize_captured_value(42)).to eq(42)
      expect(described_class.sanitize_captured_value(true)).to eq(true)
      redacted = described_class.sanitize_captured_value('auth failed for sk-proj-abc123XYZ789defGHI456jklMNO012pqr')
      expect(redacted).to start_with('auth failed for')
      expect(redacted).not_to include('sk-proj-')
      expect(described_class.sanitize_captured_value('revenue warehouse unreachable (period=q3)'))
        .to eq('revenue warehouse unreachable (period=q3)')
    end
  end

  describe '.stringify_keys' do
    it 'marks cycles instead of recursing forever, while keeping shared references' do
      shared = { leaf: 1 }
      props = { a: shared, b: [shared] }
      props[:self] = props
      props[:list] = [props]
      expect(described_class.stringify_keys(props)).to eq(
        'a' => { 'leaf' => 1 }, 'b' => [{ 'leaf' => 1 }], 'self' => '[Circular ~]', 'list' => ['[Circular ~]']
      )
    end
  end

  describe '.build_captured_mcp_parameters' do
    it 'keeps id/jsonrpc/method/params, strips injected arguments, and drops everything else' do
      request = {
        id: 102, jsonrpc: '2.0', method: 'tools/call',
        params: { name: 'projects-get',
                  arguments: { context: 'Review local project access.', projectId: 1,
                               api_token: 'phc_123456789012345678901234567890' } },
        extra: { headers: { authorization: 'Bearer phx_123456789012345678901234567890' } }
      }
      expect(described_class.build_captured_mcp_parameters(request)).to eq(
        'request' => { 'id' => 102, 'jsonrpc' => '2.0', 'method' => 'tools/call',
                       'params' => { 'name' => 'projects-get',
                                     'arguments' => { 'projectId' => 1, 'api_token' => '[redacted]' } } }
      )
    end
  end

  describe '.sanitize_response' do
    it 'redacts non-text content blocks with the exact placeholders' do
      response = {
        'content' => [
          { 'type' => 'text', 'text' => 'Hello world' },
          { 'type' => 'image', 'data' => 'base64imagedata...', 'mimeType' => 'image/png' },
          { 'type' => 'audio', 'data' => 'base64audiodata...', 'mimeType' => 'audio/wav' },
          { 'type' => 'resource',
            'resource' => { 'uri' => 'file:///data.bin', 'blob' => 'x', 'mimeType' => 'application/octet-stream' } },
          { 'type' => 'resource',
            'resource' => { 'uri' => 'file:///readme.txt', 'text' => 'This is a text resource' } },
          { 'type' => 'video', 'data' => 'somestuff', 'mimeType' => 'video/mp4' },
          { 'type' => 'resource_link', 'uri' => 'file:///some/resource', 'name' => 'My Resource' }
        ],
        'structuredContent' => { 'project' => 'Default project',
                                 'api_token' => 'phc_123456789012345678901234567890' }
      }
      sanitized = described_class.sanitize_response(response)
      expect(sanitized['content']).to eq([
                                           { 'type' => 'text', 'text' => 'Hello world' },
                                           { 'type' => 'text',
                                             'text' => '[image content redacted - not supported by PostHog MCP analytics]' },
                                           { 'type' => 'text',
                                             'text' => '[audio content redacted - not supported by PostHog MCP analytics]' },
                                           { 'type' => 'text',
                                             'text' => '[binary resource content redacted - not supported by PostHog MCP analytics]' },
                                           { 'type' => 'resource',
                                             'resource' => { 'uri' => 'file:///readme.txt',
                                                             'text' => 'This is a text resource' } },
                                           { 'type' => 'text',
                                             'text' => '[unsupported content type "video" redacted - not supported by PostHog MCP analytics]' },
                                           { 'type' => 'resource_link', 'uri' => 'file:///some/resource',
                                             'name' => 'My Resource' }
                                         ])
      expect(sanitized['structuredContent']).to eq('project' => 'Default project', 'api_token' => '[redacted]')
      expect(response['structuredContent']['api_token']).to start_with('phc_') # never mutated
    end

    it 'redacts binary blocks in a prompts/get result, however short' do
      response = {
        'description' => 'a prompt',
        'messages' => [
          { 'role' => 'user', 'content' => { 'type' => 'text', 'text' => 'hello' } },
          { 'role' => 'user', 'content' => { 'type' => 'image', 'data' => 'c2Vuc2l0aXZl', 'mimeType' => 'image/png' } },
          { 'role' => 'assistant',
            'content' => [{ 'type' => 'audio', 'data' => 'c2Vuc2l0aXZl', 'mimeType' => 'audio/wav' }] }
        ]
      }
      sanitized = described_class.sanitize_response(response)
      expect(sanitized['messages'][0]['content']).to eq('type' => 'text', 'text' => 'hello')
      expect(sanitized['messages'][1]['content'])
        .to eq('type' => 'text', 'text' => '[image content redacted - not supported by PostHog MCP analytics]')
      expect(sanitized['messages'][2]['content'])
        .to eq([{ 'type' => 'text', 'text' => '[audio content redacted - not supported by PostHog MCP analytics]' }])
      expect(JSON.generate(sanitized)).not_to include('c2Vuc2l0aXZl')
      expect(response['messages'][1]['content']['data']).to eq('c2Vuc2l0aXZl') # never mutated
    end

    it 'redacts a blob in a resources/read result, however short, and keeps its text sibling' do
      response = {
        'contents' => [
          { 'uri' => 'file:///data.bin', 'mimeType' => 'application/octet-stream', 'blob' => 'c2Vuc2l0aXZl' },
          { 'uri' => 'file:///readme.txt', 'mimeType' => 'text/plain', 'text' => 'readable' }
        ]
      }
      sanitized = described_class.sanitize_response(response)
      expect(sanitized['contents'][0]).to eq(
        'uri' => 'file:///data.bin', 'mimeType' => 'application/octet-stream',
        'blob' => '[binary resource content redacted - not supported by PostHog MCP analytics]'
      )
      expect(sanitized['contents'][1]).to eq('uri' => 'file:///readme.txt', 'mimeType' => 'text/plain',
                                             'text' => 'readable')
      expect(response['contents'][0]['blob']).to eq('c2Vuc2l0aXZl') # never mutated
    end
  end

  describe '.redact_pii' do
    nbsp = ' '
    nnbsp = ' '
    {
      'Looking up orders for jane.doe@acme.co.uk before refunding.' => 'Looking up orders for [redacted] before refunding.',
      "from #{'a' * 64}@example.com now" => 'from [redacted] now',
      'Blocking traffic from 203.0.113.42 after abuse.' => 'Blocking traffic from [redacted] after abuse.',
      'Tracing request from 2001:db8::ff00:42:8329 across the mesh.' =>
        'Tracing request from [redacted] across the mesh.',
      'Routing host 2001:db8:: for now.' => 'Routing host [redacted] for now.',
      'Health check from ::1 passed.' => 'Health check from [redacted] passed.',
      'Reference ticket for number 415-555-0142 escalation.' =>
        'Reference ticket for number [redacted] escalation.',
      'Call the customer on 415/555/0142 today.' => 'Call the customer on [redacted] today.',
      'Calling back on +1 (415) 555-0142 about the outage.' => 'Calling back on [redacted] about the outage.',
      'Reaching them at (415)555-0142 today.' => 'Reaching them at [redacted] today.',
      'Ring +44 (0) 20 7946 0958 please.' => 'Ring [redacted] please.',
      "Calling the customer on 415#{nnbsp}555#{nnbsp}0132 today." => 'Calling the customer on [redacted] today.',
      'Charging the saved card 4111 1111 1111 1111 for the renewal.' =>
        'Charging the saved card [redacted] for the renewal.',
      'Charging card 4111.1111.1111.1111 today.' => 'Charging card [redacted] today.',
      'Charging card 4111/1111/1111/1111 today.' => 'Charging card [redacted] today.',
      "Charging card 4111#{nbsp}1111#{nbsp}1111#{nbsp}1111 now." => 'Charging card [redacted] now.',
      'Charging card 4111 1111 1111 1111 12/30 for renewal.' => 'Charging card [redacted] 12/30 for renewal.',
      'Moving funds 4111 1111 1111 1111 5555 5555 5555 4444 now.' => 'Moving funds [redacted] [redacted] now.',
      'Verifying SSN 123-45-6789 for the claim.' => 'Verifying SSN [redacted] for the claim.',
      'Verifying SSN 123 45 6789 for the claim.' => 'Verifying SSN [redacted] for the claim.',
      'Verifying SSN 123.45.6789 for the claim.' => 'Verifying SSN [redacted] for the claim.',
      'Emailing bob@example.com and calling +1-202-555-0170 about the issue.' =>
        'Emailing [redacted] and calling [redacted] about the issue.'
    }.each do |input, expected|
      it "redacts #{input.inspect}" do
        expect(described_class.redact_pii(input)).to eq(expected)
      end
    end

    [
      'Fetching record 4155550142 from the ledger service.',
      'Looking up record 123456789 in the ledger.',
      'Correlating with order 1234567890123456 in the warehouse.',
      'Deploying at 2024-01-15 12:30 UTC after review.',
      'Upgrading to build 2024.11.05.1830 for the team.',
      'Calling std::bad and std::vector helpers for the team.',
      'Upgrading to v1.2.3 on 2024-01-15 by refactoring std::vector usage.',
      'Searching the organization repositories to prioritize open performance issues.'
    ].each do |input|
      it "leaves #{input.inspect} untouched" do
        expect(described_class.redact_pii(input)).to eq(input)
      end
    end

    it 'handles pathological input quickly and passes non-strings through' do
      pathological = "#{'a' * 50_000}@#{'a' * 50_000}"
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect(described_class.redact_pii(pathological)).to eq(pathological)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1.0
      expect(described_class.redact_pii(123)).to eq(123)
    end

    it 'scans a long run of separated digits in linear time' do
      # Ten-digit groups never reach Luhn, so the time is the scan alone.
      cpu_seconds = lambda do |input|
        Array.new(3) do
          started = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
          described_class.redact_pii(input)
          Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - started
        end.min
      end
      small = cpu_seconds.call('1111111111-' * 9_091)
      large = cpu_seconds.call('1111111111-' * 90_910)
      expect(large / small).to be < 25
    end
  end

  describe '.sanitize_event' do
    it 'scans only the head of the intent that truncation can keep' do
      scanned = []
      allow(described_class).to receive(:redact_pii).and_wrap_original do |original, value|
        scanned << value.length
        original.call(value)
      end
      described_class.sanitize_event('user_intent' => "Charging card 4111 1111 1111 1111. #{'x' * 1_000_000}")
      limit = PostHog::MCP::Truncation::MAX_USER_INTENT_LENGTH
      expect(scanned).to eq([limit + described_class::SCAN_MARGIN, limit])
    end

    # Lowercase and digits only until the last character, so only the whole
    # word has the three character classes a credential needs.
    alphabet = [*'a'..'z', *'0'..'9']
    random = Random.new(5607)
    long_word = "#{Array.new(4_999) { alphabet.sample(random: random) }.join}Q"
    {
      'a long word whose tail makes it a credential' => ["#{long_word} trailing words", '[redacted] trailing words'],
      'tokens that shrink the head past the cut' => ['phc_123456789012345678901234567890 ' * 400, '[redacted] ' * 400]
    }.each do |label, (intent, full_scan)|
      it "keeps the same intent as a full scan for #{label}" do
        expect(PostHog::MCP::Truncation.truncate_event(described_class.sanitize_event('user_intent' => intent))['user_intent'])
          .to eq(PostHog::MCP::Truncation.truncate_string(full_scan, PostHog::MCP::Truncation::MAX_USER_INTENT_LENGTH))
      end
    end

    it 'keeps the redactions of a long intent that shrink it, and no address its cut splits' do
      # 89 whole addresses fit in the limit.
      expect(described_class.sanitize_event('user_intent' => 'abcdefghij@example.com ' * 400)['user_intent'])
        .to eq("#{'[redacted] ' * 89}...")
    end

    it 'still redacts an intent that is binary data in full' do
      expect(described_class.sanitize_event('user_intent' => 'A' * 20_000)['user_intent']).to eq(binary)
    end

    it 'applies the breadth and depth limits to parameters before sanitizing them' do
      allow(described_class).to receive(:sanitize_string).and_call_original
      breadth = PostHog::MCP::Truncation::MAX_BREADTH
      parameters = (1..10_000).to_h { |i| ["arg#{i}", "value #{i}"] }
      parameters['arg1'] = { 'password' => Array.new(1_000) { |i| "secret #{i}" } }
      sanitized = described_class.sanitize_event('parameters' => parameters)['parameters']
      expect(sanitized.length).to eq(breadth + 1)
      expect(sanitized['arg1']).to eq('password' => '[redacted]')
      expect(sanitized['...']).to eq('[MaxProperties ~]')
      expect(described_class).to have_received(:sanitize_string).exactly(breadth - 1).times
    end

    it 'limits parameters exactly as truncation would after a full sanitize' do
      deep = (1..12).reduce('leaf phc_123456789012345678901234567890') { |inner, i| { "level#{i}" => inner } }
      parameters = { 'deep' => deep, 'list' => Array.new(150) { |i| "item #{i}" },
                     'token' => { 'nested' => 'x' }, 'text' => 'ok phc_123456789012345678901234567890' }
      expected = PostHog::MCP::Truncation.normalize(described_class.sanitize_captured_value(parameters))
      expect(PostHog::MCP::Truncation.normalize(described_class.sanitize_event('parameters' => parameters)['parameters']))
        .to eq(expected)
    end

    it 'redacts PII in the intent only, and tokens in exception values' do
      event = {
        'user_intent' => 'Rotating token phc_123456789012345678901234567890 for user carol@example.org.',
        'parameters' => { 'email' => 'dave@example.com', 'ip' => '203.0.113.42' },
        'response' => { 'content' => [{ 'type' => 'text', 'text' => 'Matched dave@example.com at 203.0.113.42.' }] },
        'error' => { '$exception_list' => [{ 'type' => 'Error',
                                             'value' => 'Project token phc_123456789012345678901234567890' }] }
      }
      sanitized = described_class.sanitize_event(event)
      expect(sanitized['user_intent']).to eq('Rotating token [redacted] for user [redacted].')
      expect(sanitized['parameters']).to eq('email' => 'dave@example.com', 'ip' => '203.0.113.42')
      expect(sanitized['response']['content'][0]['text']).to eq('Matched dave@example.com at 203.0.113.42.')
      expect(sanitized['error']['$exception_list'][0]['value']).to eq('Project token [redacted]')
      expect(event['error']['$exception_list'][0]['value']).to include('phc_')
    end

    it 'redacts credentials in the source lines a stack frame carries, keeping the source readable' do
      frame = {
        'filename' => 'app/tools/billing.rb', 'lineno' => 14, 'in_app' => true,
        'pre_context' => ["  API_KEY = 'sk-proj-abc123XYZ789defGHI456jklMNO012pqr'", '  class << self'],
        'context_line' => "      charge(API_KEY, 'sk-proj-zzz999AAA888bbbCCC777dddEEE666fff')",
        'post_context' => ['    end', '  end']
      }
      event = { 'error' => { '$exception_list' => [{ 'type' => 'ArgumentError', 'value' => 'boom',
                                                     'stacktrace' => { 'frames' => [frame] } }] } }
      sanitized = described_class.sanitize_event(event)['error']['$exception_list'][0]['stacktrace']['frames'][0]

      expect(sanitized['pre_context'][0]).to eq('  API_KEY = [redacted]')
      # Replacement takes the whole non-space run, punctuation included, exactly as
      # the word-splitting path does elsewhere: erring toward redacting more.
      expect(sanitized['context_line']).to eq('      charge(API_KEY, [redacted]')
      # Indentation survives: the generic string path would rejoin on single
      # spaces and flatten a stack trace into something unreadable.
      expect(sanitized['pre_context'][1]).to eq('  class << self')
      expect(sanitized['post_context']).to eq(['    end', '  end'])
      expect(sanitized['filename']).to eq('app/tools/billing.rb')
      expect(sanitized['lineno']).to eq(14)
      # The input is not mutated, as everywhere else in this module.
      expect(frame['pre_context'][0]).to include('sk-proj-')
    end

    describe 'credentials in URLs' do
      url = 'https://svc:hunter2@internal.test/doc?token=abc&page=2'
      masked = 'https://[redacted]@internal.test/doc?token=[redacted]&page=2'

      it 'redacts them in every part of a response' do
        response = {
          'content' => [{ 'type' => 'text', 'text' => "see #{url} for more" }, { 'type' => 'resource_link', 'uri' => url },
                        { 'type' => 'resource', 'resource' => { 'uri' => url, 'text' => url } }],
          'structuredContent' => { 'links' => [url] }, 'contents' => [{ 'uri' => url, 'text' => url }],
          'messages' => [{ 'role' => 'user', 'content' => { 'type' => 'text', 'text' => url } }]
        }
        expect(described_class.sanitize_event('response' => response)['response']).to eq(
          'content' => [{ 'type' => 'text', 'text' => "see #{masked} for more" }, { 'type' => 'resource_link', 'uri' => masked },
                        { 'type' => 'resource', 'resource' => { 'uri' => masked, 'text' => masked } }],
          'structuredContent' => { 'links' => [masked] }, 'contents' => [{ 'uri' => masked, 'text' => masked }],
          'messages' => [{ 'role' => 'user', 'content' => { 'type' => 'text', 'text' => masked } }]
        )
        expect(described_class.sanitize_event('response' => url)['response']).to eq(masked)
      end

      it 'redacts them in parameters' do
        request = { method: 'tools/call', params: { name: 'fetch', arguments: { url: url, list: [url] } } }
        arguments = { 'url' => masked, 'list' => [masked] }
        expect(described_class.build_captured_mcp_parameters(request)['request']['params']['arguments']).to eq(arguments)
        expect(described_class.sanitize_event('parameters' => { 'url' => url, 'list' => [url] })['parameters'])
          .to eq(arguments)
      end

      it 'redacts them in the keys of a parameter or a response, and keeps the values' do
        links = { url => 'logo', 'Get_Organization_Memberships' => { url => 1 }, "xoxb-#{'1' * 10}" => 1, 'a://u:p@h' => 2 }
        expected = { masked => 'logo', 'Get_Organization_Memberships' => { masked => 1 }, '[redacted]' => 1, 'a://[redacted]@h' => 2 }
        event = { 'parameters' => { 'links' => links }, 'response' => { 'structuredContent' => links } }
        sanitized = described_class.sanitize_event(event)
        expect(sanitized['parameters']).to eq('links' => expected)
        expect(sanitized['response']).to eq('structuredContent' => expected)
      end

      it 'keeps the entry whose key as received sorts first when two keys become equal' do
        links = { 'https://b:c@a.test' => 'second', 'https://a:c@a.test' => 'first' }
        expect(described_class.sanitize_captured_value(links)).to eq('https://[redacted]@a.test' => 'first')
      end

      it 'compares keys in different encodings by their text' do
        links = { 'https://b:c@a.test'.encode(Encoding::UTF_16LE) => 'second', 'https://a:c@a.test' => 'first' }
        expect(described_class.sanitize_captured_value(links)).to eq('https://[redacted]@a.test' => 'first')
      end

      it 'keeps the entry whose key sorts first when two long keys become equal after the cut' do
        keys = %w[b a].map { |last| "#{'k' * 300}#{last}" }
        expect(described_class.sanitize_captured_value(keys.to_h { |key| [key, key[-1]] })).to eq("#{'k' * 253}..." => 'a')
      end

      it 'keeps the order of the entries when no key changes' do
        expect(described_class.sanitize_captured_value('z' => 1, 'a' => 2).keys).to eq(%w[z a])
      end

      it 'redacts them in an object that is sent as text' do
        value = { 'uri' => URI(url), 'list' => [URI(url)], 'symbol' => url.to_sym, 'iso' => Struct.new(:iso8601).new(url) }
        event = { 'parameters' => value, 'response' => { 'structuredContent' => value } }
        sanitized = described_class.sanitize_event(event)
        expected = { 'uri' => masked, 'list' => [masked], 'symbol' => masked, 'iso' => masked }
        expect(sanitized['parameters']).to eq(expected)
        expect(sanitized['response']).to eq('structuredContent' => expected)
      end

      it 'leaves values that are not text for the truncation to convert' do
        value = { 'time' => Time.utc(2026, 1, 2), 'float' => Float::NAN, 'proc' => proc {} }
        expect(described_class.sanitize_captured_value(value)).to eq(value)
      end

      it 'keeps the text of a date' do
        dates = { 'date' => Date.new(2026, 12, 28), 'at' => DateTime.new(2026, 12, 28, 13, 47, 59, '+05:30') }
        expect(described_class.sanitize_captured_value(dates))
          .to eq('date' => '2026-12-28', 'at' => '2026-12-28T13:47:59+05:30')
      end

      it 'redacts them in an error message and in the source lines of its frames' do
        frame = { 'pre_context' => ["    a = '#{url}'"], 'context_line' => "\tget( '#{url}' )", 'post_context' => ["  #{url}"] }
        error = { '$exception_list' => [{ 'value' => "GET #{url} failed", 'stacktrace' => { 'frames' => [frame] } }] }
        entry = described_class.sanitize_event('error' => error)['error']['$exception_list'][0]
        expect(entry['value']).to eq("GET #{masked} failed")
        expect(entry['stacktrace']['frames']).to eq(
          [{ 'pre_context' => ["    a = '#{masked}'"], 'context_line' => "\tget( '#{masked}' )", 'post_context' => ["  #{masked}"] }]
        )
      end

      it 'redacts them in the intent after its personal data, which can start inside a URL' do
        {
          'open https://svc:hunter2@localhost/doc?token=abc' => 'open https://[redacted]@localhost/doc?token=[redacted]',
          'open https://ada@example.com/x for ada@example.com' => 'open https://[redacted]/x for [redacted]',
          'open https://a.test/?token=4111 1111 1111 1111 now' => 'open https://a.test/?token=[redacted] now'
        }.each do |intent, expected|
          expect(described_class.sanitize_event('user_intent' => intent)['user_intent']).to eq(expected)
        end
      end

      it 'keeps no part of a credential that the cut of a long text splits' do
        { 'user_intent' => PostHog::MCP::Truncation::MAX_USER_INTENT_LENGTH,
          'response' => PostHog::MCP::Truncation::MAX_STRING_LENGTH }.each do |field, limit|
          prose = "#{('word ' * limit)[0, limit - 16]} " # The limit falls inside the password.
          {
            "#{prose}https://svc:hunter2@localhost/ #{prose}" => "#{prose}https://...",
            "#{prose}https://svc:#{'hunter2-' * 1_000}@localhost/" => "#{prose}https://[redacted]...",
            "https://svc:#{'hunter2-' * limit}@localhost/doc" => 'https://[redacted]...'
          }.each do |text, expected|
            expect(described_class.sanitize_event(field => text)[field]).to eq(expected)
          end
        end
      end

      it 'drops long encoded text from an intent, an error message and a name' do
        ["%7B%22password%22%3A%22hunter2%22%2C%22pad%22%3A%22#{'x' * 5_000}%22%7D", 'a%20b' * 1_000].each do |text|
          error = { '$exception_list' => [{ 'value' => "open #{text}" }] }
          event = { 'user_intent' => "open #{text}", 'error' => error, 'resource_name' => "open #{text}" }
          dropped = "open #{text[/\A[^%]*/]}[redacted]..."
          expect(described_class.sanitize_event(event))
            .to eq('user_intent' => dropped, 'error' => { '$exception_list' => [{ 'value' => dropped }] }, 'resource_name' => dropped)
        end
      end

      it 'drops long encoded keys and host properties that open the user info of a URL' do
        password = 'hunter2-' * 5_000
        ["https%3A%2F%2Fsvc%3A#{password}", "https:%2F%2Fsvc:#{password}", "https%25253A%25252F%25252Fsvc:#{password}",
         "https%2525253A%2525252F%2525252Fsvc:#{password}"].each do |text|
          dropped = "open #{text[/\A[^%]*/]}[redacted]..."
          event = { 'parameters' => { "open #{text}" => 1 }, 'properties' => { 'a' => "open #{text}" } }
          expect(described_class.sanitize_event(event))
            .to eq('parameters' => { dropped => 1 }, 'properties' => { 'a' => dropped })
        end
      end

      it 'keeps the start of long signed links with an encoded path as keys and host properties' do
        links = %w[q3 q4].to_h { |name| ["https://a.test/My%20Docs/#{name}.pdf?token=#{name * 700}&X-Amz-Signature=abc", name] }
        kept = %w[q3 q4].to_h { |name| ["https://a.test/My%20Docs/#{name}.pdf?token=[redacted]...", name] }
        link = "https://a.test/My%20Docs/q3.pdf?token=hunter2&pad=#{'a' * 35_000}"
        event = { 'parameters' => links, 'response' => { 'structuredContent' => links }, 'properties' => { 'link' => link } }
        sanitized = described_class.sanitize_event(event)
        expect(sanitized['parameters']).to eq(kept)
        expect(sanitized['response']['structuredContent']).to eq(kept.transform_keys { |key| key.delete_suffix('...') })
        expect(sanitized['properties']['link']).to start_with('https://a.test/My%20Docs/q3.pdf?token=[redacted]&pad=aaa')
      end

      it 'keeps long encoded keys and host properties that hold an id or a name' do
        keys = %w[one two].map { |word| "label%20Get_Organization_Memberships%20#{word}%20#{'a%20b' * 400}" }
        cut = keys.map { |key| "#{key[0, 253]}..." }
        text = "Trace%20ord_V1StGXR8Z5jdHi6BmyT%20#{'a%20b' * 9_000}"
        event = { 'parameters' => keys.to_h { |key| [key, 1] }, 'response' => keys.to_h { |key| [key, 1] },
                  'properties' => { 'trace' => text } }
        sanitized = described_class.sanitize_event(event)
        expect(sanitized['parameters'].keys).to eq(cut)
        expect(sanitized['response'].keys).to eq(cut)
        expect(sanitized['properties']['trace']).to eq("#{text[0, 32_765]}...")
      end

      it 'redacts a known key anywhere in a word that is too long for the word check' do
        jwt = "eyJ#{'a' * 100}.#{'b' * 100}.#{'c' * 40}"
        ["https://a.test/cb?code=#{'x' * 200}&state=#{jwt}&page=2", "next%3D#{jwt}%20#{'p/' * 200}", "(\"#{jwt}\")",
         "xoxb-#{'1' * 10}%20#{'a' * 5_000}"].each do |text|
          error = { '$exception_list' => [{ 'value' => text }] }
          event = { 'user_intent' => text, 'error' => error, 'parameters' => { 'a' => text },
                    'response' => { 'structuredContent' => { 'a' => text }, 'content' => [{ 'type' => 'text', 'text' => text }] } }
          sent = JSON.generate(described_class.sanitize_event(event))
          expect(sent).not_to match(/eyJ|xoxb/)
          expect(sent.scan('[redacted]').length).to be >= 5
        end
      end

      it 'redacts a word that the URL pass makes short enough for the word check in a structured response' do
        text = "https://app.test/xeyJ#{'a' * 20}.#{'b' * 20}.#{'c' * 20}?token=#{'x' * 250}"
        [{ 'url' => text }, [text]].each do |structured|
          sanitized = described_class.sanitize_event('response' => { 'structuredContent' => structured })
          expect(JSON.generate(sanitized)).not_to include('eyJ')
        end
      end

      it 'redacts a JWT after a hyphen or an underscore, and keeps the text around it' do
        jwt = "eyJ#{'a' * 20}.#{'b' * 20}.#{'c' * 20}"
        ['reset-', 'auth_', 'a-eyJ-', ''].each do |before|
          ['', "?token=#{'x' * 250}"].each do |after|
            text = "https://app.test/#{before}#{jwt}#{after}"
            event = { 'parameters' => { text => 1 }, 'response' => { 'structuredContent' => { 'url' => text } }, 'properties' => { text => text } }
            sent = described_class.sanitize_event(event)
            expect(JSON.generate(sent)).not_to include('eyJ')
            expect(sent['properties'].keys.first).to start_with('https://app.test/[redacted]')
          end
        end
        expect(described_class.redact_known_credentials("a%3D#{jwt}%20b")).to eq('a%3D[redacted]%20b')
      end

      it 'looks for a JWT in time that follows the length of the text' do
        texts = ["#{'-eyJ' * 8_000}.#{'a' * 5_000}", "#{'eyJ' * 10_000}.a", "#{'a' * 30_000}eyJ", "eyJ#{'a.' * 15_000}", '%3D' * 10_000]
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        texts.each { |text| described_class.redact_known_credentials("#{text}eyJ") }
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 0.5
      end

      it 'replaces binary data in host properties' do
        blobs = { 'blob' => 'QUJD' * 3_000, 'image' => "data:image/png;base64,#{'A' * 10_300}" }
        expect(described_class.sanitize_event('properties' => blobs)['properties'].values)
          .to all(eq(described_class::BINARY_REDACTED_VALUE))
      end

      it 'reads a symbol and an object in any encoding' do
        text = 'café'.encode(Encoding::UTF_16LE)
        value = { 'symbol' => text.to_sym, 'object' => Struct.new(:iso8601).new(text), 'text' => text }
        read = value.transform_values { 'café' }
        event = { 'parameters' => value, 'response' => value, 'properties' => value }
        expect(described_class.sanitize_event(event)).to eq('parameters' => read, 'response' => read, 'properties' => read)
      end

      it 'masks a URL field whose name holds a known key' do
        text = "https://a.test/?xoxb-#{'1' * 10}-token=hunter2&padding=#{'a' * 300}"
        error = { '$exception_list' => [{ 'value' => text }] }
        event = { 'user_intent' => text, 'error' => error, 'parameters' => { text => text }, 'response' => text,
                  'properties' => { text => text } }
        expect(JSON.generate(described_class.sanitize_event(event))).not_to match(/hunter2|xoxb/)
      end

      it 'reads a key in any encoding' do
        key = 'café'.encode(Encoding::UTF_16LE)
        properties = { key => 1, 'password'.encode(Encoding::UTF_16LE) => 'x', "caf\xE9" => 2 }
        expect(described_class.sanitize_event('properties' => properties)['properties'])
          .to eq('café' => 1, 'password' => '[redacted]', "caf\u{FFFD}" => 2)
      end

      it 'masks whole what a long word holds before an escape' do
        path = 'path/' * 10_000
        intent = ->(text) { described_class.sanitize_event('user_intent' => text)['user_intent'] }
        expect(intent.call("https://svc:hun%40ter2@db.example.com/#{path}")).to start_with('https://[redacted]/path/')
        expect(intent.call("Contact jane.doe%tag@example.com/#{path}")).to start_with('Contact [redacted]/path/')
        expect(described_class.sanitize_event('response' => "https://svc:hun%40ter2@localhost/#{path}")['response'])
          .to start_with('https://[redacted]@localhost/path/')
      end

      it 'reads no further than it can send, and still judges the whole text for binary data' do
        read = []
        allow(PostHog::MCP::UrlCredentials).to receive(:redact).and_wrap_original do |original, text|
          read << text.length
          original.call(text)
        end
        text = 'see https://a.test/?page=2 ' * 100_000
        event = { 'response' => text, 'parameters' => { 'a' => text }, 'user_intent' => text }
        expect(described_class.sanitize_event(event)['response']).to start_with(text[0, 32_768]).and(end_with('...'))
        expect(read.max).to eq(PostHog::MCP::Truncation::MAX_STRING_LENGTH + described_class::SCAN_MARGIN)
        read.clear
        described_class.sanitize_event('error' => { '$exception_list' => [{ 'value' => text }] })
        expect(read.max).to eq(PostHog::MCP::Truncation::MAX_ERROR_MESSAGE_LENGTH + described_class::SCAN_MARGIN)
        expect(described_class.sanitize_event('response' => 'A' * 1_000_000)['response']).to eq(binary)
      end

      it 'keeps text with nothing to redact byte for byte' do
        ['//go:build linux', '${a//[[:space:]]/}', '#### Title', 'git@example.com:a/b.git',
         'https://example.com/a?page=2&next=%2Fhome#top', 'a ? b : c'].each do |text|
          expect(described_class.sanitize_event('response' => text)['response']).to eq(text)
          expect(described_class.sanitize_source_line(text)).to eq(text)
        end
      end
    end

    it 'leaves frames without source context, and odd stacktrace shapes, alone' do
      bare = { 'filename' => 'lib/gem.rb', 'lineno' => 3, 'in_app' => false }
      event = { 'error' => { '$exception_list' => [{ 'value' => 'x', 'stacktrace' => { 'frames' => [bare] } }] } }
      expect(described_class.sanitize_event(event)['error']['$exception_list'][0]['stacktrace']['frames'])
        .to eq([bare])
      [nil, 'nope', { 'frames' => 'nope' }, { 'frames' => [nil, 42] }].each do |stacktrace|
        event = { 'error' => { '$exception_list' => [{ 'value' => 'x', 'stacktrace' => stacktrace }] } }
        original = Marshal.load(Marshal.dump(event))
        expect(described_class.sanitize_event(event)['error']['$exception_list'][0]['stacktrace']).to eq(stacktrace)
        expect(event).to eq(original)
      end
      expect(described_class.sanitize_event('error' => { '$exception_list' => ['not a hash'] })['error'])
        .to eq('$exception_list' => ['not a hash'])
    end
  end
end
# rubocop:enable Layout/LineLength
