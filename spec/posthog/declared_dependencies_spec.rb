# frozen_string_literal: true

require 'spec_helper'
require 'open3'

# Each Ruby release moves libraries out of the ones an app can always load. Under Bundler, a
# gem that uses such a library without declaring it raises a LoadError in the host's app.
# This suite's own bundle hides that, because Rails brings most of them along.
describe 'the declared dependencies' do
  def require_in_a_minimal_app(library, *gems)
    script = <<~RUBY
      require 'bundler/inline'
      gemfile do
        source 'https://rubygems.org'
        gem 'posthog-ruby', path: #{File.expand_path('../..', __dir__).inspect}, require: false
        #{gems.map { |name| "gem '#{name}', '#{Gem.loaded_specs.fetch(name).version}', require: false" }.join("\n  ")}
      end
      require '#{library}'
    RUBY
    environment = { 'GEM_HOME' => Gem.dir, 'GEM_PATH' => Gem.path.join(File::PATH_SEPARATOR),
                    'BUNDLE_PATH__SYSTEM' => 'true' }
    Bundler.with_unbundled_env { Open3.capture2e(environment, RbConfig.ruby, '-e', script) }
  end

  { 'posthog' => [], 'posthog/mcp' => ['mcp'] }.each do |library, gems|
    it "cover everything that #{library} loads" do
      output, status = require_in_a_minimal_app(library, *gems)

      expect(output).not_to include('default gems')
      expect(status).to be_success, output
    end
  end
end
