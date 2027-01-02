# frozen_string_literal: true

require 'legion/extensions/developer/build/helpers/assignment'

module Legion
  module Extensions
    module Developer
      module Build
        module Runners
          module Construction
            include Legion::Extensions::Helpers::Lex
            extend self

            if Legion::Extensions.const_defined?(:Definitions, false)
              extend Legion::Extensions::Definitions

              definition :construct,
                         desc: 'Construct a declared project candidate through the installed native workflow.',
                         inputs: {
                           scope_ref: { type: :string, required: true }, operation_id: { type: :string, required: true },
                           input_ref: { type: :string, required: true }, input_digest: { type: :string, required: true }
                         },
                         outputs: {
                           success: { type: :boolean, persist: true }, status: { type: :string, persist: true }, outcome: { type: :string, persist: true },
                           scope_ref: { type: :string, persist: true }, operation_id: { type: :string, persist: true },
                           input_ref: { type: :string, persist: true }, input_digest: { type: :string, persist: true },
                           affected_paths: { type: :array, nullable: true, persist: true },
                           implementation_ref: { type: :string, nullable: true, persist: true },
                           implementation_digest: { type: :string, nullable: true, persist: true },
                           implementation_source_set_digest: { type: :string, nullable: true, persist: true },
                           candidate_ref: { type: :string, nullable: true, persist: true }, candidate_digest: { type: :string, nullable: true, persist: true },
                           construction_policy: { type: :string, nullable: true, persist: true },
                           terminal_selection: { type: :string, nullable: true, persist: true },
                           terminal_selection_ref: { type: :string, nullable: true, persist: true },
                           terminal_selection_digest: { type: :string, nullable: true, persist: true }, effect: { type: :hash, nullable: true, persist: true },
                           consumed_context_ref: { type: :string, nullable: true, persist: true },
                           consumed_context_digest: { type: :string, nullable: true, persist: true },
                           receipt_ref: { type: :string, nullable: true, persist: true }, receipt_digest: { type: :string, nullable: true, persist: true },
                           next: { type: :hash, nullable: true, persist: true }, reason: { type: :string, nullable: true, persist: true }
                         },
                         remote_invocable: true, mcp_exposed: false, idempotent: true

              definition :observe,
                         desc: 'Observe declared project material through the installed native workflow.',
                         inputs: {
                           scope_ref: { type: :string, required: true }, operation_id: { type: :string, required: true },
                           input_ref: { type: :string, required: true }, input_digest: { type: :string, required: true }
                         },
                         outputs: {
                           success: { type: :boolean }, status: { type: :string }, outcome: { type: :string },
                           scope_ref: { type: :string }, operation_id: { type: :string }, input_ref: { type: :string }, input_digest: { type: :string },
                           construction_policy: { type: :string, nullable: true }, execution: { type: :hash, nullable: true },
                           terminal_selection: { type: :string, nullable: true }, terminal_selection_ref: { type: :string, nullable: true },
                           terminal_selection_digest: { type: :string, nullable: true },
                           observation_ref: { type: :string, nullable: true }, observation_digest: { type: :string, nullable: true },
                           effect: { type: :hash, nullable: true }, next: { type: :hash, nullable: true }, reason: { type: :string, nullable: true }
                         },
                         remote_invocable: true, mcp_exposed: false, idempotent: true
            end

            def construct(scope_ref:, operation_id:, input_ref:, input_digest:, proposal: nil, **)
              Legion::Extensions::Developer::Build::Helpers::Construction.new(
                scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest, proposal: proposal
              ).construct
            end

            def observe(scope_ref:, operation_id:, input_ref:, input_digest:, **)
              Legion::Extensions::Developer::Build::Helpers::Observation.new(
                scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest
              ).observe
            end

            def hold(scope_ref:, operation_id:, input_ref:, input_digest:, action:, **)
              if Legion::Extensions::Developer::Build.enabled?
                resolved = Legion::Extensions::Developer::Build::Helpers::Assignment.resolve(
                  scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest, action: action
                )
                reason = resolved[:success] ? :workflow_unavailable : resolved[:reason] || :assignment_unavailable
              else
                reason = :workflow_unavailable
              end

              unavailable(scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest,
                          reason: reason)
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
end
