# frozen_string_literal: true

module Legion
  module Extensions
    module Developer
      module Runners
        module Feedback
          include Legion::Extensions::Helpers::Lex
          extend self

          def incorporate_feedback(**)
            Legion::Extensions::Developer::Runners::Developer.incorporate_feedback(**)
          end
        end
      end
    end
  end
end
