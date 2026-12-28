# frozen_string_literal: true

require File.expand_path('lib/posthog/version', __dir__)

Gem::Specification.new do |spec|
  spec.name = 'posthog-ruby'
  spec.version = PostHog::VERSION
  spec.files = Dir.glob('{lib,bin}/**/*')
  spec.require_paths = ['lib']
  spec.bindir = 'bin'
  spec.executables = ['posthog']
  spec.summary = 'PostHog library'
  spec.description = 'The PostHog ruby library'
  spec.authors = ['PostHog']
  spec.email = 'engineering@posthog.com'
  spec.homepage = 'https://github.com/PostHog/posthog-ruby'
  spec.license = 'MIT'
  spec.required_ruby_version = '>= 3.2'
  spec.metadata['rubygems_mfa_required'] = 'true'

  # Ruby 3.4 stopped shipping base64 as a default gem, and Ruby 4.0 did the same for logger.
  spec.add_dependency 'base64', '~> 0.1'
  spec.add_dependency 'concurrent-ruby', '~> 1'
  spec.add_dependency 'logger', '~> 1.4'
end
