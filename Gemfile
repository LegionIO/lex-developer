# frozen_string_literal: true

source 'https://rubygems.org'
gemspec

exec_companion = File.expand_path('.ci-dependencies/lex-exec', __dir__)
github_companion = File.expand_path('.ci-dependencies/lex-github', __dir__)
validator_companion = File.expand_path('.ci-dependencies/lex-validator', __dir__)
gem 'lex-codegen', '>= 0.2.25'
gem 'lex-exec', '>= 0.1.27', path: exec_companion if File.directory?(exec_companion)
gem 'lex-github', '>= 0.3.19', path: github_companion if File.directory?(github_companion)

group :test do
  validator_source = File.directory?(validator_companion) ? { path: validator_companion } : {}
  gem 'legionio', '>= 1.9.29', require: false
  gem 'legion-transport', '>= 1.4.35'
  gem 'lex-audit', '>= 0.1.7', require: false
  gem 'lex-validator', '>= 0.2.8', require: false, **validator_source
  gem 'rake'
  gem 'rspec', '~> 3.13'
  gem 'rspec_junit_formatter'
  gem 'rubocop', '~> 1.75'
  gem 'rubocop-legion', '~> 0.1', require: false
  gem 'rubocop-rspec'
  gem 'simplecov'
  # Compile against the preview ABI instead of loading a precompiled SQLite extension.
  gem 'sqlite3', force_ruby_platform: RUBY_VERSION.start_with?('4.1.') && RUBY_PATCHLEVEL.negative?
end
