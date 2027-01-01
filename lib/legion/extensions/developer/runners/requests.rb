# frozen_string_literal: true

require 'legion/extensions/developer/helpers/project_request'

module Legion
  module Extensions
    module Developer
      module Runners
        module Requests
          include Legion::Extensions::Helpers::Lex
          extend self

          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :submit,
                       desc: 'Submit one immutable project request through the installed native workflow.',
                       inputs: { project_ref: { type: :string, required: true }, request_ref: { type: :string, required: true } },
                       outputs: {
                         success: { type: :boolean }, status: { type: :string }, outcome: { type: :string },
                         project_ref: { type: :string }, request_ref: { type: :string }, request_revision: { type: :integer, nullable: true },
                         request_digest: { type: :string, nullable: true }, scope_ref: { type: :string, nullable: true },
                         task_id: { type: :integer, nullable: true }, next: { type: :hash, nullable: true }, reason: { type: :string, nullable: true }
                       },
                       remote_invocable: true, mcp_exposed: false, idempotent: true

            definition :status,
                       desc: 'Read the existing native status for one immutable project request without dispatching work.',
                       inputs: { project_ref: { type: :string, required: true }, request_ref: { type: :string, required: true } },
                       outputs: {
                         success: { type: :boolean }, project_ref: { type: :string }, request_ref: { type: :string },
                         request_revision: { type: :integer, nullable: true }, request_digest: { type: :string, nullable: true },
                         status: { type: :string }, receipt_ref: { type: :string, nullable: true },
                         receipt_digest: { type: :string, nullable: true }, outcome: { type: :string }, reason: { type: :string, nullable: true }
                       },
                       remote_invocable: true, mcp_exposed: false, idempotent: true
          end

          def submit(project_ref:, request_ref:, **)
            hold(project_ref: project_ref, request_ref: request_ref, status: 'task.skipped')
          end

          def status(project_ref:, request_ref:, **)
            hold(project_ref: project_ref, request_ref: request_ref, status: 'unavailable')
          end

          def hold(project_ref:, request_ref:, status:, **)
            valid = [project_ref, request_ref].all? do |value|
              value.is_a?(String) && value.valid_encoding? && value.bytesize.between?(1, 255) && !value.include?("\0")
            end
            reason = valid ? :workflow_unavailable : :invalid_reference
            { success: false, project_ref: project_ref, request_ref: request_ref, status: status, outcome: :unavailable, reason: reason }
          end
        end
      end
    end
  end
end
