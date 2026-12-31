# frozen_string_literal: true

require 'legion/extensions/developer/helpers/shipping'

module Legion
  module Extensions
    module Developer
      module Runners
        module Ship
          include Legion::Extensions::Helpers::Lex
          extend self

          RESUME_ROUTING_KEY = Legion::Extensions::Developer::Helpers::Shipping::RESUME_ROUTING_KEY
          RESUME_EXCHANGE = Legion::Extensions::Developer::Helpers::Shipping::RESUME_EXCHANGE

          def finalize(results: nil, work_item: nil, args: nil, **)
            Legion::Extensions::Developer::Helpers::Shipping.finalize(results: results, work_item: work_item, args: args)
          end
        end
      end
    end
  end
end
