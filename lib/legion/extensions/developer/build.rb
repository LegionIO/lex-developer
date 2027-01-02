# frozen_string_literal: true

require 'legion/extensions/developer/build/helpers/assignment'
require 'legion/extensions/developer/build/helpers/authoring'
require 'legion/extensions/developer/build/helpers/construction'
require 'legion/extensions/developer/build/helpers/observation'
require 'legion/extensions/developer/build/helpers/results'
require 'legion/extensions/developer/build/helpers/python_adapter'
require 'legion/extensions/developer/build/helpers/ruby_adapter'
require 'legion/extensions/developer/build/runners/construction'

module Legion
  module Extensions
    module Developer
      module Build
        extend Legion::Extensions::Core if defined?(Legion::Extensions::Core)

        def self.default_settings(**)
          { service_enabled: true }
        end

        # Build is a bundled Developer component, but Core's generic namespace
        # boundary list does not treat Build as a root boundary. Point runner
        # discovery at this component directory rather than Developer root.
        def self.extension_path(**)
          ::File.join(Legion::Extensions::Developer.extension_path, 'build')
        end

        def self.enabled?(**)
          Legion::Extensions::Developer.build_enabled?
        end
      end
    end
  end
end
