# frozen_string_literal: true

require 'legion/extensions/transport'

module Legion
  module Extensions
    module Developer
      module Transport
        extend Legion::Extensions::Transport

        def self.e_to_q
          [
            { from: 'developer', to: 'developer', routing_key: 'lex.developer.runners.developer.implement' },
            { from: 'developer', to: 'feedback', routing_key: 'lex.developer.runners.developer.incorporate_feedback' },
            { from: 'developer', to: 'feedback', routing_key: 'lex.developer.runners.feedback.#' },
            { from: 'developer', to: 'ship', routing_key: 'lex.developer.runners.ship.#' }
          ]
        end
      end
    end
  end
end
