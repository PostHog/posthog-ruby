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
        expect(calls.size).to eq(1)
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
