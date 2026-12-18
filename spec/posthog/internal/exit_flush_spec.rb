# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'socket'

RSpec.describe 'Exit flush' do
  around do |example|
    @requests = Queue.new
    @response_delay = 0
    @receiver = TCPServer.new('127.0.0.1', 0)
    @silent_receiver = TCPServer.new('127.0.0.1', 0)
    @receiver_thread = Thread.new { loop { answer(@receiver.accept) } }
    example.run
  ensure
    @receiver_thread&.kill
    @receiver_thread&.join
    @receiver&.close
    @silent_receiver&.close
  end

  def answer(socket)
    headers = socket.gets("\r\n\r\n").to_s
    length = headers[/Content-Length: (\d+)/i, 1].to_i
    @requests << JSON.parse(socket.read(length)) if length.positive?
    sleep(@response_delay)
    body = '{"flags":{"beta":{"key":"beta","enabled":true}}}'
    socket.write("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
  rescue SystemCallError
    nil
  ensure
    socket.close
  end

  def setup
    <<~RUBY
      require 'posthog'
      $stdout.sync = true
      HEALTHY = 'http://127.0.0.1:#{@receiver.addr[1]}'
      DEAD = 'http://127.0.0.1:#{@silent_receiver.addr[1]}'

      def build_client(host = HEALTHY, type: PostHog::Client, **options)
        type.new(api_key: 'phc_test', host: host, compress_request: false, flush_interval_seconds: 3600,
                 disable_singleton_warning: true, **options)
      end

      def capture(client, event) = client.capture(event: event, distinct_id: 'user')

      puts Process.clock_gettime(Process::CLOCK_MONOTONIC)
    RUBY
  end

  # The process group lets a regression in a forked child be killed too.
  # The elapsed time starts after the SDK is loaded, so a slow boot does not count.
  def run_script(script, limit: 20)
    deadline = PostHog::Utils.monotonic_time + limit
    Open3.popen3(RbConfig.ruby, '-Ilib', '-e', setup + script, pgroup: true) do |stdin, stdout, stderr, process|
      stdin.close
      readers = [stdout, stderr].map { |io| Thread.new { io.read } }
      unless [process, *readers].all? { |thread| thread.join([deadline - PostHog::Utils.monotonic_time, 0].max) }
        Process.kill(:KILL, -process.pid)
        raise "The script did not end in #{limit} s: #{readers.map(&:value).last}"
      end

      ended_at = PostHog::Utils.monotonic_time
      started_at, *output = readers.first.value.lines(chomp: true)
      [process.value, readers.last.value, ended_at - started_at.to_f, output]
    end
  end

  # Older Rubies print RubyGems notes to stderr, so tests compare only the SDK's own log lines.
  def sdk_log(stderr)
    stderr.lines.grep(/\[posthog-ruby\]/)
  end

  def received_batches
    requests = []
    requests << @requests.pop until @requests.empty?
    requests.filter_map { |request| request['batch']&.map { |event| event['event'] } }
  end

  def received_events
    received_batches.flatten
  end

  it 'sends what every client queued when a script ends without shutdown' do
    status, stderr = run_script(<<~'RUBY')
      clients = Array.new(12) { build_client }
      clients.each_with_index { |client, index| capture(client, "event #{index}") }
    RUBY

    expect(status).to be_success, stderr
    expect(received_events).to match_array(Array.new(12) { |index| "event #{index}" })
  end

  it 'ends within the limit when the endpoint never answers' do
    status, stderr, elapsed = run_script("2.times { capture(build_client(DEAD), 'lost') }")

    expect(status).to be_success, stderr
    expect(elapsed).to be_between(5, 6.5)
    expect(sdk_log(stderr)).to match([include('WARN', 'Exit flush timed out')])
  end

  it "sends a healthy client's whole queue next to a dead one" do
    status, stderr, elapsed = run_script(<<~'RUBY')
      dead = build_client(DEAD)
      healthy = build_client
      capture(dead, 'lost')
      250.times { |index| capture(healthy, "event #{index}") }
    RUBY

    expect(status).to be_success, stderr
    expect(received_events).to match_array(Array.new(250) { |index| "event #{index}" })
    expect(elapsed).to be_between(5, 6.5)
  end

  it 'keeps the exit status' do
    { 'exit 3' => 3, "raise 'script failure'" => 1 }.each do |ending, exit_status|
      status, stderr = run_script("capture(build_client, 'before the end'); #{ending}")

      expect(status.exitstatus).to eq(exit_status), stderr
      expect(received_events).to eq(['before the end'])
    end
  end

  it 'leaves the client working after the exit flush' do
    status, stderr, _elapsed, output = run_script(<<~RUBY)
      client = nil
      at_exit do
        puts client.evaluate_flags('user').enabled?('beta')
        capture(client, 'later')
      end
      client = build_client
      capture(client, 'first')
    RUBY

    expect(status).to be_success, stderr
    expect(output).to eq(['true'])
    expect(received_batches).to eq([['first'], ['$feature_flag_called', 'later']])
  end

  it 'sends an event captured from another thread while an outer at_exit runs' do
    status, stderr = run_script(<<~RUBY)
      client = nil
      at_exit { Thread.new { capture(client, 'from a thread') }.join }
      client = build_client
    RUBY

    expect(status).to be_success, stderr
    expect(received_events).to eq(['from a thread'])
  end

  it 'waits once for a dead endpoint when later blocks capture' do
    status, stderr, elapsed = run_script(<<~RUBY)
      client = nil
      3.times { at_exit { capture(client, 'later') } }
      client = build_client(DEAD)
      capture(client, 'first')
    RUBY

    expect(status).to be_success, stderr
    expect(elapsed).to be_between(5, 6.5)
  end

  it 'ends within the limit while a background thread keeps capturing' do
    status, stderr, elapsed = run_script(<<~RUBY, limit: 25)
      client = build_client
      Thread.new { loop { capture(client, 'tick'); sleep 0.001 } }
      sleep 0.2
    RUBY

    expect(status).to be_success, stderr
    expect(elapsed).to be < 6.5
    expect(sdk_log(stderr).size).to eq(1)
  end

  it 'adds nothing after an explicit shutdown' do
    status, stderr, elapsed = run_script(<<~RUBY)
      healthy = build_client
      capture(healthy, 'before shutdown')
      healthy.shutdown
      dead = build_client(DEAD)
      capture(dead, 'lost')
      dead.shutdown(timeout: 0.1)
    RUBY

    expect(status).to be_success, stderr
    expect(received_batches).to eq([['before shutdown']])
    expect(elapsed).to be < 4
    expect(sdk_log(stderr)).to eq([])
  end

  it 'registers nothing for disabled, test_mode and sync_mode clients' do
    status, stderr, _elapsed, output = run_script(<<~RUBY)
      class Object
        def at_exit
          puts 'registered'
          super
        end
      end
      [{ api_key: '' }, { test_mode: true }, { sync_mode: true }].each do |options|
        capture(build_client(**options), options.keys.first)
      end
      puts 'async client'
      build_client
    RUBY

    expect(status).to be_success, stderr
    expect(output).to eq(['async client', 'registered'])
    expect(received_events).to eq(['sync_mode'])
  end

  it 'lets unreferenced clients be collected' do
    status, stderr, _elapsed, output = run_script(<<~RUBY)
      registry = PostHog.const_get(:Internal)::ExitFlush.instance_variable_get(:@clients)
      Thread.new do
        clients = Array.new(50) { build_client }
        puts registry.keys.size
        clients.clear
      end.join
      3.times { GC.start }
      puts registry.keys.size
    RUBY

    expect(status).to be_success, stderr
    expect(output).to eq(%w[50 0])
  end

  it "logs a failed flush and still sends the other client's event" do
    status, stderr = run_script(<<~RUBY)
      broken = build_client
      def broken.flush(**) = raise('broken client')
      healthy = build_client
      capture(broken, 'lost')
      capture(healthy, 'healthy')
    RUBY

    expect(status).to be_success, stderr
    expect(sdk_log(stderr)).to match([include('ERROR', 'broken client')])
    expect(received_events).to eq(['healthy'])
  end

  it 'keeps the exit status when the logger raises' do
    status, stderr, elapsed = run_script(<<~RUBY)
      class RaisingLogger
        def debug(*) = nil
        def info(*) = nil
        def warn(*) = raise(IOError, 'closed stream')
        def error(*) = raise(IOError, 'closed stream')
      end
      client = build_client(DEAD)
      PostHog::Logging.logger = RaisingLogger.new
      capture(client, 'lost')
    RUBY

    expect(status).to be_success, stderr
    expect(stderr).not_to include('IOError')
    expect(elapsed).to be_between(5, 6.5)
  end

  it 'sends a later event when a batch finished delivering just as the exit flush started' do
    status, stderr = run_script(<<~RUBY)
      class PostHog::SendWorker
        alias_method :orig_send_batch, :send_batch
        def send_batch = orig_send_batch.tap { sleep 0.6 }
      end
      client = nil
      at_exit { capture(client, 'later') }
      client = build_client
      capture(client, 'first')
      client.flush(timeout: 0)
      sleep 0.3
    RUBY

    expect(status.exitstatus).to eq(0), stderr
    expect(received_batches.flatten).to eq(%w[first later])
  end

  context 'when the process forks' do
    before { skip 'Needs fork' unless Process.respond_to?(:fork) }

    it 'gives a forked child its own exit flush budget' do
      status, stderr = run_script(<<~RUBY)
        at_exit { Process.wait(fork { capture(build_client, 'child') }) }
        capture(build_client(DEAD), 'lost')
      RUBY

      expect(status).to be_success, stderr
      expect(received_events).to eq(['child'])
    end

    it 'sends nothing from a forked child that captured nothing' do
      # Keeps the first event in flight, so the child inherits a queue that is not empty.
      @response_delay = 0.5
      status, stderr, _elapsed, output = run_script(<<~RUBY)
        client = build_client(batch_size: 1)
        2.times { |index| capture(client, "parent \#{index}") }
        started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        Process.wait(fork { puts client.queued_messages })
        puts Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
      RUBY

      expect(status).to be_success, stderr
      inherited, child_seconds = output.map(&:to_f)
      expect(inherited).to be_positive
      expect(received_events).to contain_exactly('parent 0', 'parent 1')
      expect(child_seconds).to be < 1
    end

    it 'sends what a forked child captured' do
      status, stderr = run_script(<<~RUBY)
        client = build_client
        capture(client, 'parent')
        sleep 0.01 while client.queued_messages.positive?
        Process.wait(fork { capture(client, 'child') })
      RUBY

      expect(status).to be_success, stderr
      expect(received_events).to contain_exactly('parent', 'child')
    end

    it 'sends the events a forked child inherited only from the parent' do
      # Keeps the parent's events queued at fork, so the child inherits them.
      @response_delay = 0.5
      status, stderr = run_script(<<~RUBY)
        client = build_client(batch_size: 1)
        capture(client, 'A1')
        capture(client, 'A2')
        Process.wait(fork { capture(client, 'B') })
      RUBY

      expect(status).to be_success, stderr
      expect(received_events).to contain_exactly('A1', 'A2', 'B')
    end

    it 'sends nothing from a forked child that flushes' do
      @response_delay = 0.5
      status, stderr = run_script(<<~RUBY)
        client = build_client(batch_size: 1)
        capture(client, 'A1')
        capture(client, 'A2')
        Process.wait(fork { client.flush })
      RUBY

      expect(status).to be_success, stderr
      expect(received_events).to contain_exactly('A1', 'A2')
    end
  end

  it 'sends queued events on SIGTERM and SIGINT' do
    %w[TERM INT].each do |signal|
      status, stderr = run_script(<<~RUBY)
        capture(build_client, 'SIG#{signal}')
        Process.kill('#{signal}', Process.pid)
        sleep
      RUBY

      expect(status.termsig).to eq(Signal.list.fetch(signal)), stderr
      expect(received_events).to eq(["SIG#{signal}"])
    end
  end

  it "sends an MCP client's event once" do
    status, stderr = run_script(<<~RUBY)
      require 'posthog/mcp'
      build_client(type: PostHog::MCP::Client).capture_tool_call('search', distinct_id: 'user')
    RUBY

    expect(status).to be_success, stderr
    expect(received_events).to eq(['$mcp_tool_call'])
  end
end
