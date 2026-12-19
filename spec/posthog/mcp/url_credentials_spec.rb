# frozen_string_literal: true

require_relative 'spec_helper'

RSpec.describe PostHog::MCP::UrlCredentials do
  {
    'user info' => ['https://svc:hunter2@internal.test/doc', 'https://[redacted]@internal.test/doc'],
    'an unescaped @ in the password' => ['https://svc:hun@ter2@internal.test', 'https://[redacted]@internal.test'],
    'user info the personal data pass already cut' => ['https://svc:hun![redacted]/doc', 'https://[redacted]/doc'],
    'a sensitive query field' => ['https://a.test/?token=abc&page=2', 'https://a.test/?token=[redacted]&page=2'],
    'a signature, whatever its vendor prefix' => ['https://a.test/f?X-Amz-Signature=abc',
                                                  'https://a.test/f?X-Amz-Signature=[redacted]'],
    'an OAuth code' => ['https://a.test/cb?code=abc', 'https://a.test/cb?code=[redacted]'],
    'a fragment field' => ['https://a.test/cb#access_token=abc', 'https://a.test/cb#access_token=[redacted]'],
    'a fragment route with a query' => ['https://a.test/#/cb?token=abc', 'https://a.test/#/cb?token=[redacted]'],
    'an array field' => ['https://a.test/?token[]=abc', 'https://a.test/?token[]=[redacted]'],
    'an encoded field name' => ['https://a.test/?%74oken=abc', 'https://a.test/?%74oken=[redacted]'],
    'a field inside a value' => ['https://a.test/?a=1;token=abc', 'https://a.test/?a=[redacted]'],
    'an encoded URL in a value' => ['https://a.test/?u=https%3A%2F%2Fsvc%3Ahunter2%40b.test',
                                    'https://a.test/?u=[redacted]'],
    'a doubly encoded URL in a value' => ['https://a.test/?u=https%253A%252F%252Fsvc%253Ahunter2%2540b.test',
                                          'https://a.test/?u=[redacted]'],
    'a URL with no authority' => ['resource:guide?token=abc', 'resource:guide?token=[redacted]'],
    'every URL in a text' => ['see https://a:b@c.test and https://d.test/?sig=e',
                              'see https://[redacted]@c.test and https://d.test/?sig=[redacted]']
  }.each do |name, (text, expected)|
    it "redacts #{name}" do
      expect(described_class.redact(text)).to eq(expected)
      expect(described_class.redact(expected)).to eq(expected)
    end
  end

  it 'keeps text with nothing to redact byte for byte' do
    ['Delete project 42?', 'mailto:ada@example.com', 'https://a.test/?country_code=gr&next=%2Fhome%C3%A9',
     'https://a.test/@scope/pkg', 'time: 12:30, ratio=3', 'https://a.test/?q=50%&r=%zz'].each do |text|
      expect(described_class.redact(text)).to eq(text)
    end
  end

  it 'drops a value that stays encoded past the levels it reads' do
    value = 5.times.inject('https://svc:hunter2@b.test') { |text, _| URI.encode_www_form_component(text) }
    expect(described_class.redact("https://a.test/?u=#{value}")).to eq('https://a.test/?u=[redacted]')
    expect(described_class.redact("https://a.test/?u=%#{'25' * 20_000}41")).to eq('https://a.test/?u=[redacted]')
  end
end
