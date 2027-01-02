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
                         receipt_digest: { type: :string, nullable: true }, effect: { type: :hash, nullable: true },
                         measurement_ref: { type: :string, nullable: true }, measurement_digest: { type: :string, nullable: true },
                         implementation_ref: { type: :string, nullable: true }, source_set_digest: { type: :string, nullable: true },
                         project_report_ref: { type: :string, nullable: true },
                         project_report_digest: { type: :string, nullable: true }, coverage: { type: :hash, nullable: true },
                         reason: { type: :string, nullable: true }
                       },
                       remote_invocable: true, mcp_exposed: false, idempotent: true
          end

          def record(scope_ref:, operation_id:, input_ref:, input_digest:, **)
            Legion::Extensions::Developer::Build::Helpers::Results.new(
              scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest
            ).record
          end
        end
      end
    end
  end
end
