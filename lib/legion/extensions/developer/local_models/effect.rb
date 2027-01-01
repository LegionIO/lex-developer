# frozen_string_literal: true

require 'legion/data/helper'
require 'legion/data/local'

module Legion
  module Data
    module Model
      module Local
        module Developer
          extend Legion::Data::Helper

          class Effect < local_data_model(:developer_local_effects)
            include Legion::Logging::Helper
            extend Legion::Data::Model::Local
          end
        end
      end
    end
  end
end
