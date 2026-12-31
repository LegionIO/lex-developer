# frozen_string_literal: true

require 'bundler/setup'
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

# Stub Legion::Extensions::Helpers::Lex when running standalone
unless defined?(Legion::Extensions::Helpers::Lex)
  module Legion
    module Extensions
      module Helpers
        module Lex
          include Legion::Settings::Helper
          include Legion::Logging::Helper
          include Legion::JSON::Helper
          include Legion::Data::Helper
          include Legion::Cache::Helper

          def self.included(base)
            base.extend(ClassMethods)
            base.extend base if base.instance_of?(Module)
          end

          module ClassMethods; end
        end
      end

      module Core; end
    end
  end
end

# Stub Legion::Extensions::Helpers::Task when running standalone
unless defined?(Legion::Extensions::Helpers::Task)
  module Legion
    module Extensions
      module Helpers
        module Task
          def task_update(*); end
          def generate_task_log(**); end
        end
      end
    end
  end
end

# Stub Legion::Cache for in-memory testing
module Legion
  module Cache
    @store = {} # rubocop:disable ThreadSafety/MutableClassInstanceVariable

    def self.get(key)
      @store[key]
    end

    def self.set(key, value, **)
      @store[key] = value
    end

    def self.delete(key)
      @store.delete(key)
    end

    def self.clear
      @store.clear
    end
  end
end

# Control the model boundary without redefining a native core namespace.
module DeveloperModelFixture
  Reply = Struct.new(:message, :routing, keyword_init: true)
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
    DeveloperModelFixture::Reply.new(message: { content: DeveloperModelFixture::CONTENT.dup }, routing: { model: 'stub', provider: 'stub' })
  end
end

require 'legion/extensions/exec'
require 'legion/extensions/github/client'
require 'legion/extensions/github/runners/pull_requests'
Legion::Extensions::Github::Runners::PullRequests.include(Legion::Extensions::Helpers::Lex)

module Legion
  module Extensions
    module Github
      module Runners
        module PullRequests
          def self.mark_pr_ready(**)
            true
          end
        end

        module Labels
          def self.add_labels_to_issue(**)
            true
          end
        end

        module Issues
          def self.create_issue_comment(**)
            true
          end
        end
      end
    end

    module Audit
      module Runners
        module ApprovalQueue
          def self.submit(**)
            true
          end
        end

        module Audit
          def self.write(**)
            true
          end
        end
      end
    end
  end
end

require 'legion/extensions/developer'
require_relative 'support/owned_project'

RSpec.configure do |config|
  config.include DeveloperModelFixture
  config.example_status_persistence_file_path = '.rspec_status'
  config.disable_monkey_patching!
  config.expect_with(:rspec) { |c| c.syntax = :expect }

  config.before do
    Legion::Cache.clear
    allow(Legion::LLM::Prompt).to receive(:dispatch).and_return(synthetic_model_reply)
    allow(Legion::Extensions::Exec::Helpers::Worktree).to receive(:remove).and_return(success: true)
  end
end
