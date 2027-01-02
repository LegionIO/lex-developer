# frozen_string_literal: true

require 'bundler/setup'
require 'legion'
require 'legion/fleet/settings'
require 'json'
require 'legion/logging'
require 'legion/json'
require 'legion/cache'
require 'legion/cache/helper'
require 'legion/crypt'
require 'legion/data'
require 'legion/data/helper'
require 'legion/settings'
require 'legion/settings/helper'
require 'legion/transport'
require 'legion/llm'

# Control the model boundary without redefining a native core namespace.
module DeveloperModelFixture
  Reply = Struct.new(:message, :routing, :audit, :request_id, keyword_init: true)
  CONTENT = <<~RESPONSE
    I'll fix the sandbox timeout issue.

    ```ruby
    # file: lib/sandbox.rb
    # frozen_string_literal: true

    class Sandbox
      def timeout
        @timeout || 60
      end
    end
    ```

    ```ruby
    # file: spec/sandbox_spec.rb
    # frozen_string_literal: true

    require_relative '../lib/sandbox'

    RSpec.describe Sandbox do
      it 'defaults to 60 second timeout' do
        expect(described_class.new.timeout).to eq(60)
      end
    end
    ```
  RESPONSE

  def synthetic_model_reply
    DeveloperModelFixture::Reply.new(
      message: { content: DeveloperModelFixture::CONTENT.dup }, routing: { model: 'stub', provider: 'stub' }, audit: {}, request_id: 'stub-request'
    )
  end
end

require 'legion/extensions/exec'
require 'legion/extensions/github/client'
require 'legion/extensions/github/runners/pull_requests'
require 'legion/extensions/audit'
require 'legion/extensions/audit/runners/audit'

require 'legion/extensions/developer'
require_relative 'support/owned_project'

RSpec.configure do |config|
  config.include DeveloperModelFixture
  config.example_status_persistence_file_path = '.rspec_status'
  config.disable_monkey_patching!
  config.expect_with(:rspec) { |c| c.syntax = :expect }

  config.before(:suite) do
    original_mode = ENV.fetch('LEGION_MODE', nil)
    ENV['LEGION_MODE'] = 'lite'
    Legion::Cache.setup
  ensure
    original_mode.nil? ? ENV.delete('LEGION_MODE') : ENV['LEGION_MODE'] = original_mode
  end

  config.after(:suite) { Legion::Cache.shutdown }

  config.before do
    Legion::Cache.flush
    allow(Legion::LLM::Prompt).to receive(:dispatch).and_return(synthetic_model_reply)
    allow(Legion::LLM).to receive(:chat).and_return(synthetic_model_reply)
    allow(Legion::Extensions::Exec::Helpers::Worktree).to receive(:remove).and_return(success: true)
  end

  config.around do |example|
    Legion::Settings.with_overlay(fleet: Legion::Fleet::Settings::FLEET_DEFAULTS) { example.run }
  end
end
