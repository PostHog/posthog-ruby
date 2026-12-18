# frozen_string_literal: true

require 'spec_helper'

module PostHog
  describe Client, 'flush after failed delivery' do
    [nil, 5].each do |timeout|
      it "stops a failed flush with timeout #{timeout.inspect} when on_error captures another event" do
        client = nil
        client = described_class.new(
          api_key: API_KEY,
          flush_interval_seconds: 60,
          on_error: proc { |_status, _error| client.capture(distinct_id: 'd', event: 'send_failed') }
        )
        worker = client.instance_variable_get(:@worker)
        transport = worker.instance_variable_get(:@transport)
        calls = Queue.new
        allow(transport).to receive(:send) do
          calls << true
          PostHog::Response.new(500, 'unavailable')
        end

        client.capture(distinct_id: 'd', event: 'original')
        flushing = Thread.new { client.flush(timeout: timeout) }

        expect(flushing.join(2)).to eq(flushing), 'failed flush kept draining callback events'
        expect(flushing.value).to eq(false)
        expect(calls.size).to eq(2)
        expect(worker.instance_variable_get(:@flush_requested)).to eq(false)

        allow(transport).to receive(:send).and_return(PostHog::Response.new(200))
        expect(client.flush(timeout: 2)).to eq(true)
        expect(client.queued_messages).to eq(0)
      ensure
        flushing&.kill if flushing&.alive?
        flushing&.join
        client&.shutdown(timeout: 0.2)
      end
    end

    [
      ['shutdown after a rejected first batch', :shutdown, [0], [], false],
      ['shutdown when every upload fails', :shutdown, [0, 1, 2, 3, 4], [], false],
      ['shutdown with an unserializable event', :shutdown, [], [12], true],
      ['flush with unserializable events', :flush, [], [12, 13], true],
      ['flush with successful uploads between failures', :flush, [0, 2], [], false]
    ].each do |description, operation, failed_batches, invalid_events, expected_result|
      it "drains several batches during #{description}" do
        errors = Queue.new
        client = described_class.new(
          api_key: API_KEY,
          batch_size: 10,
          flush_interval_seconds: 60,
          on_error: proc { |status, error| errors << [status, error] }
        )
        worker = client.instance_variable_get(:@worker)
        transport = worker.instance_variable_get(:@transport)
        requests = Queue.new
        first_entered = Queue.new
        first_release = Queue.new
        fourth_entered = Queue.new
        fourth_release = Queue.new
        flush_requested = Queue.new
        allow(worker).to receive(:request_flush).and_wrap_original do |original|
          flush_requested << true
          original.call
        end
        allow(transport).to receive(:send) do |_api_key, batch|
          index = requests.size
          requests << JSON.parse(batch.to_json)
          if index.zero?
            first_entered << true
            first_release.pop
          elsif index == 3
            fourth_entered << true
            fourth_release.pop
          end
          status = failed_batches.include?(index) ? 400 : 200
          PostHog::Response.new(status, 'rejected')
        end

        50.times do |index|
          properties = invalid_events.include?(index) ? { invalid: "\xFF".dup.force_encoding(Encoding::UTF_8) } : {}
          client.capture(distinct_id: 'd', event: "event-#{index}", properties: properties)
        end
        eventually { expect(first_entered).not_to be_empty }
        flushing = Thread.new { client.public_send(operation, timeout: 3) }
        eventually { expect(flush_requested).not_to be_empty }
        first_release << true
        eventually { expect(fourth_entered).not_to be_empty }
        expect(flushing.join(0.2)).to be_nil, 'flush returned while a later batch was still in flight'
        fourth_release << true

        expect(flushing.join(3)).to eq(flushing), 'flush did not finish draining the remaining batches'
        expect(flushing.value).to eq(expected_result)
        batches = requests.size.times.map { requests.pop }
        expect(batches.length).to eq(5)
        expected_events = (0...50).reject { |index| invalid_events.include?(index) }.map { |index| "event-#{index}" }
        expect(batches.flatten.map { |event| event['event'] }).to eq(expected_events)
        delivered = batches.each_with_index.reject { |_batch, index| failed_batches.include?(index) }
                           .flat_map { |batch, _index| batch }
        expect(delivered.length).to eq(expected_events.length - (failed_batches.length * 10))
        expect(errors.size).to eq(failed_batches.length + invalid_events.length)
      ensure
        first_release&.push(true)
        fourth_release&.push(true)
        flushing&.kill if flushing&.alive?
        flushing&.join
        client&.shutdown(timeout: 0.5)
      end
    end

    it 'does not carry a past upload failure into a later successful flush' do
      client = described_class.new(api_key: API_KEY, flush_interval_seconds: 60)
      transport = client.instance_variable_get(:@worker).instance_variable_get(:@transport)
      allow(transport).to receive(:send).and_return(PostHog::Response.new(500, 'unavailable'))
      client.capture(distinct_id: 'd', event: 'failed')
      expect(client.flush(timeout: 2)).to eq(false)

      allow(transport).to receive(:send).and_return(PostHog::Response.new(200))
      client.capture(distinct_id: 'd', event: 'later')
      expect(client.flush(timeout: 2)).to eq(true)
    ensure
      client&.shutdown(timeout: 0.2)
    end
  end
end
