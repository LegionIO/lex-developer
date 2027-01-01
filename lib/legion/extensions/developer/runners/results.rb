# frozen_string_literal: true

require 'legion/extensions/developer/build/helpers/assignment'

module Legion
  module Extensions
    module Developer
      module Runners
        module Results
          include Legion::Extensions::Helpers::Lex
          extend self

          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :record,
                       desc: 'Record one declared technical project result through the installed native workflow.',
                       inputs: {
                         scope_ref: { type: :string, required: true }, operation_id: { type: :string, required: true },
                         input_ref: { type: :string, required: true }, input_digest: { type: :string, required: true }
                       },
                       outputs: {
                         success: { type: :boolean }, status: { type: :string }, outcome: { type: :string },
                         scope_ref: { type: :string }, operation_id: { type: :string }, input_ref: { type: :string },
                         input_digest: { type: :string }, receipt_ref: { type: :string, nullable: true },
                         receipt_digest: { type: :string, nullable: true }, reason: { type: :string, nullable: true }
                       },
                       remote_invocable: true, mcp_exposed: false, idempotent: true
          end

          def record(scope_ref:, operation_id:, input_ref:, input_digest:, **)
            if Legion::Extensions::Developer.build_enabled?
              resolved = Legion::Extensions::Developer::Build::Helpers::Assignment.resolve(
                scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest, action: 'result'
              )
              reason = resolved[:success] ? :workflow_unavailable : resolved[:reason] || :assignment_unavailable
            else
              reason = :workflow_unavailable
            end

            unavailable(scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest, reason: reason)
          end

          def unavailable(scope_ref:, operation_id:, input_ref:, input_digest:, reason:, **)
            {
              success: false, status: 'task.skipped', outcome: :unavailable,
              scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest,
              reason: reason
            }
          end
        end
      end
    end
  end
end
