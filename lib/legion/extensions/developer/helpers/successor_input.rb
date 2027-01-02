# frozen_string_literal: true

require 'legion/extensions/developer/helpers/project_request'

module Legion
  module Extensions
    module Developer
      module Helpers
        # Commits one declared successor input. Native Tasker owns every later task.
        class SuccessorInput
          include Legion::Extensions::Helpers::Lex
          include Legion::Extensions::Developer::Helpers::ProjectSchema

          COMMITMENTS = %i[
            construction_policy candidate_ref candidate_digest evaluator_ref evaluator_digest implementation_ref implementation_digest
            terminal_selection terminal_selection_ref terminal_selection_digest assessment_ref assessment_digest
            verification_ref verification_digest verification_expected measurement_ref measurement_digest project_report_ref project_report_digest
          ].freeze

          def initialize(owner:, assignment:, arguments:, task_context:, effect:, additions: {}, **)
            @owner = owner
            @assignment = assignment
            @arguments = arguments
            @context = task_context
            @effect = effect
            @additions = additions
          end

          def commit(**)
            stage = @assignment[:next_stage]
            slot = @assignment.dig(:outputs, :next_input)
            return { success: true } if stage.nil? && slot.nil?

            valid = stage.is_a?(String) && stage != @arguments[:operation_id] && slot.is_a?(Hash) && slot[:role] == 'assignment'
            reject!(reason: :invalid_manifest) unless valid
            original = checked(result: @owner.resolve_request(project_ref: @assignment[:project_ref], request_ref: @assignment[:request_ref],
                                                              task_context: @context))
            operation = original.fetch(:request).fetch(:operations)[stage.to_sym]
            reject!(reason: :invalid_manifest) unless operation.is_a?(Hash) && operation[:input_ref] == slot[:reference]
            standalone = @owner.equal?(Legion::Extensions::Developer::Helpers::LocalProjectRequest) && !@owner.bound_local_operation?(task_context: @context)
            verify_relationship(operation: operation) unless standalone
            inherited = @assignment.slice(*COMMITMENTS).compact.merge(@additions)
            reject!(reason: :next_input_conflict) if inherited.any? { |key, value| operation.key?(key) && operation[key] != value }
            committed = commit_document(operation: operation, original: original, stage: stage, slot: slot, inherited: inherited)
            result = { success: true, reference: committed[:reference], digest: committed[:digest] }
            unless standalone
              result[:next] =
                { scope_ref: original[:scope_ref], operation_id: stage, input_ref: committed[:reference], input_digest: committed[:digest] }
            end
            result
          end

          private

          def commit_document(operation:, original:, stage:, slot:, inherited:, **)
            document = operation.except(:input_ref, :materials).merge(
              schema: 1, project_ref: original[:project_ref], request_ref: original[:request_ref], request_revision: original[:request_revision],
              request_digest: original[:request_digest], scope_ref: original[:scope_ref], operation_id: stage, output_scope: original[:scope_ref],
              predecessor_effect_ref: @effect.fetch(:reference), predecessor_effect_digest: @effect.fetch(:digest)
            ).merge(inherited)
            encoded = bytes(value: document)
            committed = checked(result: @owner.commit_material(
              scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], role: 'assignment', bytes: encoded,
              expected_absence: slot[:expected_absence], task_context: @context
            ))
            reject!(reason: :digest_mismatch) unless committed[:reference] == slot[:reference] && committed[:digest] == digest(bytes: encoded)
            committed
          end

          def checked(result:, **)
            reject!(reason: result[:reason] || :next_input_unavailable) unless result[:success] == true
            result
          end

          def verify_relationship(operation:, **)
            dependency = Gem.loaded_specs['lex-tasker'] || Gem::Specification.find_all_by_name('lex-tasker', '>= 0.4.19').max_by(&:version)
            reject!(reason: :next_binding_unavailable) unless dependency && dependency.version >= Gem::Version.new('0.4.19')

            require 'legion/extensions/tasker/runners/task_manager'
            proof = checked(result: Legion::Extensions::Tasker::Runners::TaskManager.next_assignment(
              task_id: @context[:task_id], function_id: operation.dig(:destination, :function_id)
            ))
            valid = proof_identity?(proof: proof) && relationship?(proof: proof, operation: operation)
            reject!(reason: :chain_binding_mismatch) unless valid
          rescue LoadError => e
            handle_exception(e, level: :warn, operation: :developer_successor_input)
            reject!(reason: :next_binding_unavailable)
          end

          def proof_identity?(proof:, **)
            binding = @context[:entry_binding]
            binding.is_a?(Hash) && proof[:task_id] == @context[:task_id] && proof[:tenant_id] == @context[:tenant_id] &&
              proof[:chain_id] == @context[:chain_id] && proof[:entry_binding] == binding && proof[:graph_revision] == binding[:graph_revision]
          end

          def relationship?(proof:, operation:, **)
            relationship = proof[:relationship]
            relationship.is_a?(Hash) && relationship[:trigger_id] == @context[:function_id] &&
              relationship[:action_id] == operation.dig(:destination, :function_id) &&
              relationship[:engine] == 'jsonpath' && relationship[:transformation] == '$.results.next'
          end
        end
      end
    end
  end
end
