# frozen_string_literal: true

require 'legion/extensions/developer/helpers/verification'

module Legion
  module Extensions
    module Developer
      module Runners
        module Verification
          include Legion::Extensions::Helpers::Lex
          extend self

          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :record,
                       desc: 'Produce and commit one declared approved LOCAL project verification in the current native job.',
                       inputs: {
                         scope_ref: { type: :string, required: true }, operation_id: { type: :string, required: true },
                         input_ref: { type: :string, required: true }, input_digest: { type: :string, required: true },
                         producer_result: { type: :object, required: false, nullable: true }
                       },
                       outputs: {
                         success: { type: :boolean }, status: { type: :string }, outcome: { type: :string },
                         verification_ref: { type: :string, nullable: true }, verification_digest: { type: :string, nullable: true },
                         report_digest: { type: :string, nullable: true }, effect: { type: :hash, nullable: true },
                         next: { type: :hash, nullable: true }, reason: { type: :string, nullable: true }
                       },
                       remote_invocable: true, mcp_exposed: false, idempotent: true
          end

          def record(scope_ref:, operation_id:, input_ref:, input_digest:, producer_result: nil, **)
            Legion::Extensions::Developer::Helpers::Verification.new(
              scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest,
              producer_result: producer_result
            ).record
          end
        end
      end
    end
  end
end
