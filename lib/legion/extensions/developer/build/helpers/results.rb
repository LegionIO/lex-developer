# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/developer/build/helpers/assignment'
require 'legion/extensions/developer/helpers/recorded_material'

module Legion
  module Extensions
    module Developer
      module Build
        module Helpers
          class Results
            include Legion::Extensions::Helpers::Lex

            def initialize(scope_ref:, operation_id:, input_ref:, input_digest:, **)
              @arguments = { scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest }
            end

            def record(**)
              return unavailable(reason: :workflow_unavailable) unless Legion::Extensions::Developer.build_enabled?

              @task_context = Thread.current[:legion_context] || {}
              @owner = Legion::Extensions::Developer::Build::Helpers::Assignment.custody_owner(task_context: @task_context)
              resolve_operation
              @prior = @owner.effect(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], task_context: @task_context)
              @owner.reject!(reason: @prior[:reason]) unless @prior[:success]
              acknowledgement = @prior[:state] == :absent ? publish_result : recover_acknowledgement
              validate_acknowledgement(acknowledgement: acknowledgement)
              submit_result_effect(acknowledgement: acknowledgement) unless @prior[:state] == :completed
              result = read_result(acknowledgement: acknowledgement)
              complete_result_effect(acknowledgement: acknowledgement) unless @prior[:state] == :completed
              completed(result: result, acknowledgement: acknowledgement)
            rescue Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid => e
              handle_exception(e, level: :warn, operation: :developer_results)
              unavailable(reason: e.reason)
            rescue Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :developer_results)
              unavailable(reason: :invalid_result_material)
            end

            def resolve_operation(**)
              resolved = @owner.resolve_assignment(
                scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], input_ref: @arguments[:input_ref],
                input_digest: @arguments[:input_digest], action: 'result', task_context: @task_context
              )
              @owner.reject!(reason: resolved[:reason]) unless resolved[:success]
              @assignment = resolved.fetch(:assignment)
              @slot = @assignment.dig(:outputs, :result)
              @owner.reject!(reason: :result_contract_unavailable) unless @slot.is_a?(Hash) && @slot[:role] == 'result'
              @candidate = read_candidate if @assignment[:candidate_ref] || @assignment[:candidate_digest]
              @measurement = measurement_lineage
              @owner.reject!(reason: :result_contract_unavailable) unless @candidate || @measurement
              @factory = factory_lineage
            end

            def read_candidate(**)
              reference = @assignment[:candidate_ref]
              digest = @assignment[:candidate_digest]
              @owner.reject!(reason: :result_contract_unavailable) unless reference.is_a?(String) && digest.is_a?(String)
              material = @owner.read_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], reference: reference,
                                              digest: digest, role: 'candidate', task_context: @task_context)
              @owner.reject!(reason: material[:reason]) unless material[:success]
              @owner.reject!(reason: :digest_mismatch) unless Digest::SHA256.hexdigest(material[:material]) == digest
              candidate = Legion::Extensions::Developer::Helpers::ProjectSchema.json_load(material[:material])
              @owner.reject!(reason: :result_contract_unavailable) unless candidate.is_a?(Hash) && candidate[:claim] == 'project_candidate'
              { reference: reference, digest: digest, candidate: candidate }
            end

            def publish_result(**)
              admission = @owner.commit_effect(
                scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], input_digest: @arguments[:input_digest],
                expected_state: :absent, state: :admitted, payload: evidence(acknowledgement: nil), task_context: @task_context
              )
              @owner.reject!(reason: admission[:reason]) unless admission[:success]
              @prior = admission
              @result_bytes = Legion::Extensions::Developer::Helpers::ProjectSchema.bytes(value: result_document)
              @owner.commit_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], role: 'result',
                                     bytes: @result_bytes, expected_absence: @slot[:expected_absence], task_context: @task_context)
            end

            def result_document(**)
              outcome = if @measurement
                          { 'passed' => 'observed', 'failed' => 'failed',
                        'unassessed' => 'unassessed' }.fetch(@measurement[:status])
                        else
                          'constructed'
                        end
              result = {
                schema: 1, claim: 'technical_result', outcome: outcome, project_ref: @assignment[:project_ref],
                request_ref: @assignment[:request_ref], request_revision: @assignment[:request_revision], request_digest: @assignment[:request_digest],
                scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id]
              }
              if @candidate
                result.merge!(candidate_ref: @candidate[:reference], candidate_digest: @candidate[:digest],
                              candidate_manifest: @candidate[:candidate][:manifest])
              end
              result.merge!(@assignment.slice(:assessment_ref, :assessment_digest).compact)
              result.merge!(@measurement) if @measurement
              result.merge(@factory)
            end

            def recorded_material(**)
              return @recorded if @recorded

              original = @owner.resolve_request(project_ref: @assignment[:project_ref], request_ref: @assignment[:request_ref], task_context: @task_context)
              @owner.reject!(reason: original[:reason]) unless original[:success]
              @recorded = Legion::Extensions::Developer::Helpers::RecordedMaterial.new(request: original, owner: @owner, task_context: @task_context)
            end

            def measurement_lineage(**)
              reference, digest = @assignment.values_at(:measurement_ref, :measurement_digest)
              return if reference.nil? && digest.nil?

              evidence = recorded_material.read(reference: reference, digest: digest, role: 'project_measurement', action: 'measure')
              measurement = evidence[:artifact]
              input = evidence[:assignment]
              expected = input[:verification_expected]
              @owner.reject!(reason: :measurement_contract_unavailable) unless expected.is_a?(Hash)
              identity = expected.slice(:implementation_ref, :source_set_digest, :check_contract_ref, :check_contract_digest, :execution_refs, :report_digest)
                                 .merge(schema_version: 2, claim: 'project_verification', project_ref: @assignment[:project_ref],
                                        verification_ref: input[:verification_ref], verification_digest: input[:verification_digest],
                                        verification_operation_id: expected[:operation_id])
              valid = identity.all? { |key, value| measurement[key] == value } && %w[passed failed unassessed].include?(measurement[:status])
              @owner.reject!(reason: :measurement_identity_mismatch) unless valid
              measurement.slice(:implementation_ref, :source_set_digest, :check_contract_ref, :check_contract_digest, :verification_ref,
                                :verification_digest, :verification_operation_id, :report_digest, :execution_refs, :status, :verdict, :reason)
                         .merge(measurement_ref: reference, measurement_digest: digest)
            end

            def factory_lineage(**)
              reference = @assignment[:factory_receipt_ref]
              digest = @assignment[:factory_receipt_digest]
              return {} if reference.nil? && digest.nil?

              @owner.reject!(reason: :factory_receipt_contract_unavailable) unless selected_factory_receipt?(reference: reference, digest: digest)

              evidence = recorded_material.read(reference: reference, digest: digest, role: 'factory_receipt', action: 'factory_receipt')
              receipt = evidence[:artifact]
              @owner.reject!(reason: :factory_receipt_contract_unavailable) unless valid_factory_receipt?(receipt: receipt)
              Legion::Extensions::Developer::Helpers::ProjectSchema.bytes(value: receipt[:coverage])
              {
                terminal_selection: 'factory_receipt', terminal_selection_ref: @assignment[:terminal_selection_ref],
                terminal_selection_digest: @assignment[:terminal_selection_digest],
                factory_receipt_ref: reference, factory_receipt_digest: digest,
                project_report_ref: receipt[:project_report_ref], project_report_digest: receipt[:project_report_digest], coverage: receipt[:coverage]
              }
            end

            def selected_factory_receipt?(reference:, digest:, **)
              return false unless @candidate && reference.is_a?(String) && digest.is_a?(String) && @assignment[:terminal_selection] == 'factory_receipt'

              selection_ref = @assignment[:terminal_selection_ref]
              selection_digest = @assignment[:terminal_selection_digest]
              return false unless selection_ref.is_a?(String) && selection_digest.is_a?(String)

              material = @owner.read_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], reference: selection_ref,
                                              digest: selection_digest, role: 'terminal_selection', task_context: @task_context)
              return false unless material[:success] && Digest::SHA256.hexdigest(material[:material]) == selection_digest

              selection = Legion::Extensions::Developer::Helpers::ProjectSchema.json_load(material[:material])
              selection.is_a?(Hash) && selection[:claim] == 'terminal_selection' && selection[:target] == 'factory_receipt' &&
                selection[:candidate_ref] == @candidate[:reference] && selection[:candidate_digest] == @candidate[:digest]
            rescue Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :developer_factory_selection)
              false
            end

            def valid_factory_receipt?(receipt:, **)
              receipt.is_a?(Hash) && receipt[:claim] == 'factory_receipt' &&
                receipt[:project_report_ref].is_a?(String) && receipt[:project_report_digest].is_a?(String) && receipt[:coverage].is_a?(Hash)
            end

            def recover_acknowledgement(**)
              @owner.reject!(reason: :effect_state_unavailable) unless %i[admitted submitted uncertain completed].include?(@prior[:state])
              receipt = @prior[:receipt]
              return receipt[:payload][:observed_result] if receipt

              material = @owner.read_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], reference: @slot[:reference],
                                              digest: nil, role: 'result', task_context: @task_context)
              @owner.reject!(reason: material[:reason] || :result_publication_uncertain) unless material[:success]
              material.slice(:success, :reference, :digest, :byte_length)
            end

            def validate_acknowledgement(acknowledgement:, **)
              @owner.reject!(reason: acknowledgement[:reason] || :result_publication_uncertain) unless acknowledgement[:success] == true
              valid = acknowledgement[:reference] == @slot[:reference] && acknowledgement[:digest].is_a?(String) &&
                      acknowledgement[:digest].match?(/\A[0-9a-f]{64}\z/) && acknowledgement[:byte_length].is_a?(Integer)
              @owner.reject!(reason: :effect_conflict) unless valid
            end

            def submit_result_effect(acknowledgement:, **)
              return if @prior[:state] == :submitted

              change_effect(state: :submitted, acknowledgement: acknowledgement)
            end

            def complete_result_effect(acknowledgement:, **)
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
                schema: 1, action: @assignment[:action], destination: @assignment[:destination],
                request: request,
                input: { reference: @arguments[:input_ref], digest: @arguments[:input_digest] },
                effect: effect,
                observed_result: acknowledgement ? acknowledgement.slice(:success, :reference, :digest, :byte_length) : {}
              }
            end

            def read_result(acknowledgement:, **)
              material = @owner.read_material(
                scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], reference: acknowledgement[:reference],
                digest: acknowledgement[:digest], role: 'result', task_context: @task_context
              )
              @owner.reject!(reason: material[:reason]) unless material[:success]
              @owner.reject!(reason: :digest_mismatch) unless material[:material].bytesize == acknowledgement[:byte_length] &&
                                                              Digest::SHA256.hexdigest(material[:material]) == acknowledgement[:digest]
              @owner.reject!(reason: :digest_mismatch) if @result_bytes && material[:material].b != @result_bytes.b
              result = Legion::Extensions::Developer::Helpers::ProjectSchema.json_load(material[:material])
              @owner.reject!(reason: :effect_conflict) unless result.is_a?(Hash) && result[:claim] == 'technical_result'
              result
            end

            def completed(result:, acknowledgement:, **)
              @arguments.merge(success: true, status: 'task.completed', outcome: result[:outcome].to_sym,
                               receipt_ref: acknowledgement[:reference], receipt_digest: acknowledgement[:digest], effect: @prior[:receipt])
                        .merge(@factory).merge(result.slice(:measurement_ref, :measurement_digest, :status, :implementation_ref, :source_set_digest)
                                                  .except(:status))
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
end
