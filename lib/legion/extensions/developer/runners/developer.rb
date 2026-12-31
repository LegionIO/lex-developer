# frozen_string_literal: true

require 'legion/extensions/developer/helpers/implementation'

module Legion
  module Extensions
    module Developer
      module Runners
        module Developer
          include Legion::Extensions::Helpers::Lex
          extend self

          def implement(results: nil, work_item: nil, args: nil, **)
            Legion::Extensions::Developer::Helpers::Implementation.implement(results: results, work_item: work_item, args: args)
          end

          def incorporate_feedback(results: nil, work_item: nil, args: nil, **)
            Legion::Extensions::Developer::Helpers::Implementation.incorporate_feedback(results: results, work_item: work_item, args: args)
          end
        end
      end
    end
  end
end
