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
          { service_enabled: false }
        end

        def self.enabled?(**)
          Legion::Extensions::Developer.build_enabled?
        end
      end
    end
  end
end
