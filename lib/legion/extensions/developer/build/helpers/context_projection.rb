# frozen_string_literal: true

module Legion
  module Extensions
    module Developer
      module Build
        module Helpers
          # Ordinary project data: a raw producer String becomes one declared context item.
          module ContextProjection
            include Legion::Extensions::Helpers::Lex
            include Legion::Extensions::Developer::Helpers::ProjectSchema
            extend self

            def validate(specification:, **)
              keys = %i[label max_bytes required schema]
              valid = specification.is_a?(Hash) && specification.keys.sort == keys && specification[:schema] == 1 &&
                      [true, false].include?(specification[:required]) && specification[:max_bytes].is_a?(Integer) && specification[:max_bytes].positive?
              reject!(reason: :invalid_context) unless valid
              identifier(value: specification[:label])
              true
            end

            def build(specification:, assignment:, acknowledgement:, observation_acknowledgement:, envelope:, task_context:, **)
              validate(specification: specification)
              reject!(reason: :context_limit) if acknowledgement[:byte_length] > specification[:max_bytes]
              observation = envelope.fetch(:observation)
              lineage = {
                producer: 'Legion::Extensions::Developer::Build::Runners::Construction.observe', task_id: task_context[:task_id],
                input_ref: assignment[:public_input_ref], input_digest: assignment[:public_input_digest],
                output_ref: acknowledgement[:reference], output_digest: acknowledgement[:digest],
                observation_ref: observation_acknowledgement[:reference], observation_digest: observation_acknowledgement[:digest],
                raw_string_sha256: observation[:raw_string_sha256], serialized_output_digest: observation[:output_digest],
                source_set_digest: observation[:source_set_digest], implementation_digest: observation[:implementation_digest],
                execution_ref: envelope.dig(:execution, :start_id)
              }.compact
              {
                schema: 1, required: specification[:required], max_bytes: specification[:max_bytes],
                items: [{ label: specification[:label], reference: acknowledgement[:reference], digest: acknowledgement[:digest],
                          byte_length: acknowledgement[:byte_length], role: 'context', lineage: lineage }]
              }
            end
          end
        end
      end
    end
  end
end
