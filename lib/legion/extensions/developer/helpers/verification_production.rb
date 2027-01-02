# frozen_string_literal: true

require 'legion/extensions/developer/helpers/verification_binding'
require 'legion/extensions/exec/helpers/project_verification'

module Legion
  module Extensions
    module Developer
      module Helpers
        # The existing approved LOCAL workspace is explicit immutable input, never a project-ref resolver.
        class VerificationProduction
          include Legion::Extensions::Helpers::Lex
          include Legion::Extensions::Developer::Helpers::ProjectSchema

          PRODUCER = 'Legion::Extensions::Developer::Runners::Verification.record'
          HELPER = 'Legion::Extensions::Exec::Helpers::ProjectVerification.produce'
          MINIMUM_EXEC_VERSION = '0.1.29'

          def initialize(assignment:, task_context:, owner:, **)
            @assignment = assignment
            @context = task_context
            @owner = owner
          end

          def prepare(**)
            root = @assignment[:project_root]
            binding = @assignment[:verification_binding]
            reject!(reason: :verification_workspace_unavailable) unless approved_source?(root: root, binding: binding)
            dependency = Gem.loaded_specs['lex-exec']
            reject!(reason: :verification_producer_unavailable) unless dependency && dependency.version >= Gem::Version.new(MINIMUM_EXEC_VERSION)
            reject!(reason: :verification_workspace_unavailable) unless File.directory?(root) && File.realpath(root) == root && !File.symlink?(root)
            verified = Legion::Extensions::Developer::Helpers::VerificationBinding.new(binding: binding)
            verified.verify_material!(workspace_path: root)
            expected = @assignment[:verification_expected]
            keys = %i[project_ref scope_ref operation_id implementation_ref source_set_digest check_contract_ref check_contract_digest]
            reject!(reason: :verification_identity_mismatch) unless expected.is_a?(Hash) && keys.all? { |key| binding[key] == expected[key] }
            @helper = Legion::Extensions::Exec::Helpers::ProjectVerification.new(path: root)
            true
          rescue Legion::Extensions::Developer::Helpers::VerificationBinding::Invalid => e
            handle_exception(e, level: :warn, operation: :developer_verification_source)
            reject!(reason: :invalid_verification_binding)
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :developer_verification_source)
            reject!(reason: :verification_workspace_unavailable)
          end

          def approved_source?(root:, binding:, **)
            root.is_a?(String) &&
              root.valid_encoding? && !root.include?("\0") && root.start_with?('/') && binding.is_a?(Hash) &&
              @context[:task_id].is_a?(Integer) && @context[:task_id].positive? &&
              @context[:function_id] == @assignment.dig(:destination, :function_id)
          end

          def produce(**)
            result = @helper.produce(binding: @assignment[:verification_binding])
            reject!(reason: result[:reason] || :verification_unavailable) unless result[:success] == true
            result
          end

          def marker(expected:, report_digest:, **)
            {
              schema: 1, kind: 'exec_project_verification', producer: PRODUCER, helper: HELPER,
              native_task_ref: @context[:task_id], function_id: @context[:function_id], execution_refs: expected[:execution_refs],
              source_set_digest: expected[:source_set_digest], report_digest: report_digest,
              binding_digest: digest(bytes: bytes(value: { path: @assignment[:project_root], binding: @assignment[:verification_binding] }))
            }
          end
        end
      end
    end
  end
end
