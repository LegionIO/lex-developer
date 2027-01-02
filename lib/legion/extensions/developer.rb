# frozen_string_literal: true

require 'legion/extensions/developer/version'
require 'legion/settings/helper'
require 'legion/transport'
require 'legion/data/local'
require 'legion/extensions/developer/data'
require 'legion/extensions/developer/helpers/verification_handoff'
require 'legion/extensions/developer/helpers/verification'
require 'legion/extensions/developer/helpers/project_request'
require 'legion/extensions/developer/helpers/local_project_request'
require 'legion/extensions/developer/helpers/change_parser'
require 'legion/extensions/developer/helpers/prompt_builder'
require 'legion/extensions/developer/helpers/repo_materializer'
require 'legion/extensions/developer/helpers/feedback_summarizer'
require 'legion/extensions/developer/build'
require 'legion/extensions/developer/runners/developer'
require 'legion/extensions/developer/runners/feedback'
require 'legion/extensions/developer/runners/ship'
require 'legion/extensions/developer/runners/requests'
require 'legion/extensions/developer/runners/results'
require 'legion/extensions/developer/runners/verification'

require 'legion/extensions/developer/transport/exchanges/developer'
require 'legion/extensions/developer/transport/queues/developer'
require 'legion/extensions/developer/transport/queues/ship'
require 'legion/extensions/developer/transport/queues/feedback'

require 'legion/extensions/developer/actors/developer'
require 'legion/extensions/developer/actors/feedback'

module Legion
  module Extensions
    module Developer
      extend Legion::Extensions::Core if defined?(Legion::Extensions::Core)
      extend Legion::Settings::Helper

      def self.default_settings(**)
        {
          custody: { enabled: true, local_enabled: true, max_material_bytes: 1_048_576, max_manifest_entries: 1024 },
          build:   { enabled: true, service_enabled: true }
        }
      end

      def self.data_required?(**)
        settings&.dig(:custody, :enabled) == true
      end

      def self.llm_required?(**)
        true
      end

      def self.build_enabled?(**)
        settings[:build][:enabled] == true && settings[:build][:service_enabled] == true
      end
    end
  end
end

Legion::Data::Local.register_migrations(
  name: :developer,
  path: File.join(__dir__, 'developer', 'local_migrations')
)
