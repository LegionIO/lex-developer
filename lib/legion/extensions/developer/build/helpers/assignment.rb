# frozen_string_literal: true

module Legion
  module Extensions
    module Developer
      module Build
        module Helpers
          module Assignment
            include Legion::Extensions::Helpers::Lex
            extend self

            def resolve(scope_ref:, operation_id:, input_ref:, input_digest:, action:, task_context: nil, **)
              return { success: false, reason: :invalid_reference } unless references?(scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref)
              return { success: false, reason: :invalid_digest } unless digest?(value: input_digest)

              context = task_context || Thread.current[:legion_context] || {}
              result = Legion::Extensions::Developer::Helpers::ProjectRequest.resolve_assignment(
                scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest,
                action: action, task_context: context
              )
              return result unless result[:success]

              result.merge(task_context: context)
            end

            def references?(scope_ref:, operation_id:, input_ref:, **)
              [scope_ref, operation_id, input_ref].all? do |value|
                value.is_a?(String) && value.valid_encoding? && value.bytesize.between?(1, 255) && !value.include?("\0")
              end
            end

            def digest?(value:, **)
              value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
            end
          end
        end
      end
    end
  end
end
