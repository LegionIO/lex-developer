# frozen_string_literal: true

require 'legion/extensions/developer/build/helpers/assignment'
require 'legion/extensions/developer/helpers/successor_input'

module Legion
  module Extensions
    module Developer
      module Helpers
        # Commits a report returned by the registered Exec producer. It never
        # invokes Exec or Validator; normal task delivery supplies the report.
        class Verification
          include Legion::Extensions::Helpers::Lex

          def initialize(scope_ref:, operation_id:, input_ref:, input_digest:, producer_result:, **)
            @arguments = { scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest }
            @producer_result = producer_result
          end

          def record(**)
            return unavailable(reason: :workflow_unavailable) unless Legion::Extensions::Developer.build_enabled?

            @task_context = Legion::Context.current_task_context || {}
            @owner = Legion::Extensions::Developer::Build::Helpers::Assignment.custody_owner(task_context: @task_context)
            resolve_operation
            @prior = @owner.effect(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], task_context: @task_context)
            @owner.reject!(reason: @prior[:reason]) unless @prior[:success]
            replay = @prior[:state] == :completed
            acknowledgement = @prior[:state] == :absent ? publish_report : recover_acknowledgement
            validate_acknowledgement(acknowledgement: acknowledgement)
            restore_verification(acknowledgement: acknowledgement)
            submit_effect(acknowledgement: acknowledgement) unless replay
            complete_effect(acknowledgement: acknowledgement) unless replay
            successor = commit_successor
            completed(acknowledgement: acknowledgement, successor: successor)
          rescue Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid => e
            handle_exception(e, level: :warn, operation: :developer_verification)
            unavailable(reason: e.reason)
          end

          def resolve_operation(**)
            resolved = @owner.resolve_assignment(
              scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], input_ref: @arguments[:input_ref],
              input_digest: @arguments[:input_digest], action: 'verify', task_context: @task_context
            )
            @owner.reject!(reason: resolved[:reason]) unless resolved[:success]
            @assignment = resolved.fetch(:assignment)
            @slot = @assignment.dig(:outputs, :project_verification)
            valid = @slot.is_a?(Hash) && @slot[:role] == 'project_verification' && @slot[:expected_absence] == true
            @owner.reject!(reason: :verification_contract_unavailable) unless valid
          end

          def publish_report(**)
            admitted = @owner.commit_effect(
              scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], input_digest: @arguments[:input_digest],
              expected_state: :absent, state: :admitted, payload: evidence(acknowledgement: nil), task_context: @task_context
            )
            @owner.reject!(reason: admitted[:reason]) unless admitted[:success]
            @prior = admitted
            committed = @owner.commit_verification_report(
              scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], input_ref: @arguments[:input_ref],
              input_digest: @arguments[:input_digest], producer_result: @producer_result, task_context: @task_context
            )
            @owner.reject!(reason: committed[:reason]) unless committed[:success]
            @verification = committed.slice(:reference, :digest, :verification_expected)
            @report_digest = committed[:report_digest]
            committed.slice(:success, :reference, :digest, :byte_length)
          end

          def recover_acknowledgement(**)
            @owner.reject!(reason: :effect_state_unavailable) unless %i[admitted submitted uncertain completed].include?(@prior[:state])
            receipt = @prior[:receipt]
            return receipt[:payload][:observed_result] if receipt

            material = @owner.read_material(
              scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], reference: @slot[:reference],
              digest: nil, role: 'project_verification', task_context: @task_context
            )
            @owner.reject!(reason: material[:reason] || :verification_publication_uncertain) unless material[:success]
            material.slice(:success, :reference, :digest, :byte_length)
          end

          def validate_acknowledgement(acknowledgement:, **)
            @owner.reject!(reason: acknowledgement[:reason] || :verification_publication_uncertain) unless acknowledgement[:success] == true
            valid = acknowledgement[:reference] == @slot[:reference] && acknowledgement[:digest].is_a?(String) &&
                    acknowledgement[:digest].match?(/\A[0-9a-f]{64}\z/) && acknowledgement[:byte_length].is_a?(Integer)
            @owner.reject!(reason: :effect_conflict) unless valid
          end

          def submit_effect(acknowledgement:, **)
            return if @prior[:state] == :submitted

            change_effect(state: :submitted, acknowledgement: acknowledgement)
          end

          def complete_effect(acknowledgement:, **)
            change_effect(state: :completed, acknowledgement: acknowledgement)
            @owner.reject!(reason: :effect_conflict) unless @prior[:receipt]&.dig(:payload, :observed_result) == acknowledgement
          end

          def change_effect(state:, acknowledgement:, **)
            changed = @owner.commit_effect(
              scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], input_digest: @arguments[:input_digest],
              expected_state: @prior[:state], state: state, payload: evidence(acknowledgement: acknowledgement),
              expected_generation: @prior[:generation], expected_receipt_digest: @prior[:transition_digest], task_context: @task_context
            )
            @owner.reject!(reason: changed[:reason]) unless changed[:success]
            @prior = changed
          end

          def restore_verification(acknowledgement:, **)
            material = @owner.read_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id],
                                            reference: acknowledgement[:reference], digest: acknowledgement[:digest],
                                            role: 'project_verification', task_context: @task_context)
            @owner.reject!(reason: material[:reason]) unless material[:success]
            encoded = material[:material]
            @owner.reject!(reason: :digest_mismatch) unless encoded.is_a?(String) && encoded.bytesize == acknowledgement[:byte_length] &&
                                                            Digest::SHA256.hexdigest(encoded) == acknowledgement[:digest]
            report = Legion::Extensions::Developer::Helpers::ProjectSchema.json_load(encoded)
            @owner.reject!(reason: :invalid_verification_report) unless report.is_a?(Hash) && report[:executions].is_a?(Array)
            declaration = @assignment[:verification_expected]
            expected = declaration.slice(*Legion::Extensions::Developer::Helpers::VerificationHandoff::EXPECTED_FIELDS).merge(
              execution_refs: report[:executions].map { |execution| execution[:start_id] }, report_digest: report[:report_digest]
            )
            accepted = Legion::Extensions::Developer::Helpers::VerificationHandoff.producer_result(
              result:      { report: report, report_bytes: encoded, report_digest: report[:report_digest], verification_expected: expected },
              declaration: declaration
            )
            @owner.reject!(reason: accepted[:reason]) unless accepted[:success]
            @verification = acknowledgement.slice(:reference, :digest).merge(verification_expected: accepted[:verification_expected])
            @report_digest = accepted[:report_digest]
          end

          def commit_successor(**)
            return unless @assignment[:next_stage] || @assignment.dig(:outputs, :next_input)

            original = @owner.resolve_request(project_ref: @assignment[:project_ref], request_ref: @assignment[:request_ref], task_context: @task_context)
            @owner.reject!(reason: original[:reason]) unless original[:success]
            prepared = Legion::Extensions::Developer::Helpers::VerificationHandoff.successor_assignment(
              request: original[:request], request_digest: original[:request_digest], verification_operation_id: @arguments[:operation_id],
              verification: { ref: @verification[:reference], digest: @verification[:digest], expected: @verification[:verification_expected] },
              predecessor: { ref: @prior[:receipt][:reference], digest: @prior[:receipt][:digest] }
            )
            @owner.reject!(reason: prepared[:reason]) unless prepared[:success]
            Legion::Extensions::Developer::Helpers::SuccessorInput.new(
              owner: @owner, assignment: @assignment, arguments: @arguments, task_context: @task_context, effect: @prior[:receipt],
              additions: prepared[:assignment].slice(:verification_ref, :verification_digest, :verification_expected)
            ).commit
          end

          def evidence(acknowledgement:, **)
            request = {
              project_ref: @assignment[:project_ref], request_ref: @assignment[:request_ref], request_revision: @assignment[:request_revision],
              request_digest: @assignment[:request_digest]
            }
            effect = { kind: 'material', identity: acknowledgement&.dig(:reference), task_id: @task_context[:task_id] }
            if local_owner?
              request[:scope_ref] = @arguments[:scope_ref]
            else
              request[:tenant_id] = @task_context[:tenant_id]
              effect[:root_task_id] = @task_context[:master_id] || @task_context[:task_id]
            end
            {
              schema: 1, action: @assignment[:action], destination: @assignment[:destination], request: request,
              input: { reference: @arguments[:input_ref], digest: @arguments[:input_digest] }, effect: effect,
              observed_result: acknowledgement ? acknowledgement.slice(:success, :reference, :digest, :byte_length) : {}
            }
          end

          def completed(acknowledgement:, successor:, **)
            result = @arguments.merge(success: true, status: 'task.completed', outcome: :recorded,
                                      verification_ref: acknowledgement[:reference], verification_digest: acknowledgement[:digest],
                                      effect: @prior[:receipt])
            result[:report_digest] = @report_digest if @report_digest
            result[:next] = successor[:next] if successor && successor[:next]
            result
          end

          def unavailable(reason:, **)
            @arguments.merge(success: false, status: 'task.skipped', outcome: :unavailable, reason: reason)
          end

          def local_owner?(**)
            @owner.equal?(Legion::Extensions::Developer::Helpers::LocalProjectRequest)
          end
        end
      end
    end
  end
end
