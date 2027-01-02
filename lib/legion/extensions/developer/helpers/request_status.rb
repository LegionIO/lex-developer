# frozen_string_literal: true

require 'legion/extensions/developer/helpers/project_request'
require 'legion/extensions/developer/helpers/local_project_request'

module Legion
  module Extensions
    module Developer
      module Helpers
        # Read existing owner evidence only. No invocation, material or effect is created.
        class RequestStatus
          include Legion::Extensions::Helpers::Lex
          include Legion::Extensions::Developer::Helpers::ProjectSchema

          def self.read(project_ref:, request_ref:, task_context: nil, **)
            new(project_ref: project_ref, request_ref: request_ref, task_context: task_context).read
          end

          def initialize(project_ref:, request_ref:, task_context: nil, owner: nil, **)
            @references = { project_ref: project_ref, request_ref: request_ref }
            @context = task_context || Legion::Context.current_task_context || {}
            @owner = owner || if Legion::Extensions::Developer::Helpers::LocalProjectRequest.local_candidate?(task_context: @context)
                                Legion::Extensions::Developer::Helpers::LocalProjectRequest
                              else
                                Legion::Extensions::Developer::Helpers::ProjectRequest
                              end
          end

          def read(**)
            @references.each_value { |value| identifier(value: value) }
            @request = checked(result: @owner.resolve_request(**@references, task_context: @context))
            checked(result: @owner.initial_assignment(**@references, task_context: @context))
            @document = @request[:request]
            reject!(reason: :invalid_manifest) unless @document.is_a?(Hash) && @document[:operations].is_a?(Hash)
            result = @request.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref)
                             .merge(success: true, status: 'task.pending', outcome: :admitted)
            if @owner.equal?(Legion::Extensions::Developer::Helpers::LocalProjectRequest)
              admission = checked(result: @owner.admission_receipt(**@references, task_context: @context))
              result[:admission_receipt] = admission[:receipt] if admission[:receipt]
            end
            result.merge!(root_status)
            terminals = terminal_results
            reject!(reason: :terminal_result_ambiguous) if terminals.size > 1
            terminals.empty? ? result : result.merge(terminals.first)
          rescue Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid => e
            handle_exception(e, level: :warn, operation: :developer_request_status)
            @references.merge(success: false, status: 'unavailable', outcome: :unavailable, reason: e.reason)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :developer_request_status)
            @references.merge(success: false, status: 'unavailable', outcome: :unavailable, reason: :invalid_result_material)
          end

          private

          def checked(result:, **)
            reject!(reason: result[:reason] || :result_unavailable) unless result[:success] == true
            result
          end

          def root_status(**)
            saved = checked(result: @owner.saved_origin(**@references, task_context: @context))
            association = saved[:association]
            return {} unless association

            require 'legion/extensions/tasker/runners/task_manager'
            binding = association.fetch(:entry_binding)
            submission = checked(result: Legion::Extensions::Tasker::Runners::TaskManager.submission(
              function_id: association[:function_id], tenant_id: binding[:tenant_id], idempotency_key: association[:idempotency_key],
              args: association[:args], entry_binding: binding
            ))
            reject!(reason: :submission_unavailable) unless submission[:found] == true && submission[:task_id].is_a?(Integer)
            { root_task_id: submission[:task_id], root_status: submission[:status], entry_binding: binding,
              graph_revision: binding[:graph_revision] }
          rescue LoadError => e
            handle_exception(e, level: :warn, operation: :developer_request_submission)
            reject!(reason: :submission_unavailable)
          end

          def terminal_results(**)
            actions = %w[result factory_receipt]
            pending = %i[absent admitted submitted uncertain]
            @document[:operations].filter_map do |operation_id, operation|
              next unless actions.include?(operation[:action]) && !operation[:next_stage]

              effect = checked(result: @owner.effect(scope_ref: @request[:scope_ref], operation_id: operation_id.to_s, task_context: @context))
              next if pending.include?(effect[:state])

              reject!(reason: :effect_state_unavailable) unless effect[:state] == :completed

              terminal(operation_id: operation_id.to_s, operation: operation, effect: effect)
            end
          end

          def terminal(operation_id:, operation:, effect:, **)
            role = operation[:action] == 'result' ? 'result' : 'factory_receipt'
            evidence = committed_output(operation_id: operation_id, operation: operation, effect: effect, role: role)
            artifact = evidence[:artifact]
            expected = @request.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref).merge(operation_id: operation_id)
            claim = role == 'result' ? 'technical_result' : 'factory_receipt'
            reject!(reason: :result_identity_mismatch) unless artifact[:schema] == 1 && artifact[:claim] == claim &&
                                                              expected.all? { |key, value| artifact[key] == value }
            assignment = evidence[:assignment]
            reject!(reason: :result_identity_mismatch) unless %i[candidate_ref candidate_digest].all? do |key|
              artifact[key] == assignment[key]
            end
            outcome = role == 'result' ? artifact[:outcome] : 'recorded'
            reject!(reason: :invalid_result_material) unless outcome.is_a?(String) && !outcome.empty?
            result = evidence.slice(:operation_id, :input_ref, :input_digest).merge(
              status: 'task.completed', outcome: outcome, receipt_ref: evidence[:reference], receipt_digest: evidence[:digest],
              result: artifact, effect: effect[:receipt]
            )
            assessment = assessment(assignment: assignment)
            result[:assessment] = assessment if assessment
            result
          end

          def committed_output(operation_id:, operation:, effect:, role:, **)
            receipt = effect[:receipt]
            payload = effect_payload(operation: operation, effect: effect)
            input_digest = payload[:input][:digest]
            assignment = material(operation_id: operation_id, reference: operation[:input_ref], digest: input_digest, role: 'assignment')
            row = @request.merge(revision: @request[:request_revision])
            Legion::Extensions::Developer::Helpers::ProjectRequest.validate_assignment(
              value: assignment, row: row, operation_id: operation_id, operation: operation
            )
            predecessor(assignment: assignment)
            slot, acknowledgement = output_acknowledgement(operation: operation, payload: payload, role: role)
            artifact = material(operation_id: operation_id, reference: acknowledgement[:reference], digest: acknowledgement[:digest], role: role,
                                byte_length: acknowledgement[:byte_length], max_bytes: slot[:max_bytes])
            { reference: acknowledgement[:reference], digest: acknowledgement[:digest], artifact: artifact, assignment: assignment,
              effect: receipt, operation_id: operation_id, input_ref: operation[:input_ref], input_digest: input_digest }
          end

          def effect_payload(operation:, effect:, **)
            receipt = effect[:receipt]
            payload = receipt.is_a?(Hash) && receipt[:payload]
            reject!(reason: :effect_conflict) unless payload.is_a?(Hash) && receipt[:reference] == operation[:effect_receipt_ref] &&
                                                     digest(bytes: bytes(value: payload)) == receipt[:digest]
            expected_request = @request.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref)
            expected_request[:tenant_id] = @context[:tenant_id] if @context[:tenant_id]
            task_id = payload.dig(:effect, :task_id)
            valid = payload[:schema] == 1 && payload[:request] == expected_request && payload[:action] == operation[:action] &&
                    payload[:destination] == operation[:destination] && payload.dig(:input, :reference) == operation[:input_ref] &&
                    digest?(value: payload.dig(:input, :digest)) && task_id.is_a?(Integer) && task_id.positive?
            reject!(reason: :effect_conflict) unless valid
            payload
          end

          def output_acknowledgement(operation:, payload:, role:, **)
            slots = operation.fetch(:outputs).values.select { |slot| slot[:role] == role }
            acknowledgement = payload[:observed_result]
            reject!(reason: :effect_conflict) unless slots.size == 1 && acknowledgement.is_a?(Hash) && acknowledgement[:success] == true &&
                                                     acknowledgement[:reference] == slots.first[:reference] &&
                                                     payload.dig(:effect, :identity) == acknowledgement[:reference] &&
                                                     digest?(value: acknowledgement[:digest])
            [slots.first, acknowledgement]
          end

          def predecessor(assignment:, **)
            reference = assignment[:predecessor_effect_ref]
            expected = assignment[:predecessor_effect_digest]
            return if reference.nil? && expected.nil?

            producers = @document[:operations].select { |_id, operation| operation[:effect_receipt_ref] == reference }
            reject!(reason: :effect_conflict) unless producers.size == 1 && digest?(value: expected)
            operation_id, = producers.first
            prior = checked(result: @owner.effect(scope_ref: @request[:scope_ref], operation_id: operation_id.to_s, task_context: @context))
            receipt = prior[:receipt]
            reject!(reason: :effect_conflict) unless prior[:state] == :completed && receipt.is_a?(Hash) && receipt[:reference] == reference &&
                                                     receipt[:digest] == expected && digest(bytes: bytes(value: receipt[:payload])) == expected
          end

          def material(operation_id:, reference:, digest:, role:, byte_length: nil, max_bytes: nil, **)
            value = checked(result: @owner.read_material(scope_ref: @request[:scope_ref], operation_id: operation_id,
                                                         reference: reference, digest: digest, role: role, task_context: @context))
            encoded = value[:material]
            reject!(reason: :digest_mismatch) unless encoded.is_a?(String) && self.digest(bytes: encoded) == digest &&
                                                     (!byte_length || encoded.bytesize == byte_length) && (!max_bytes || encoded.bytesize <= max_bytes)
            decoded = json_load(encoded)
            reject!(reason: :invalid_result_material) unless decoded.is_a?(Hash)
            decoded
          end

          def assessment(assignment:, **)
            reference, expected_digest = assignment.values_at(:assessment_ref, :assessment_digest)
            return if reference.nil? && expected_digest.nil?

            reject!(reason: :assessment_unavailable) unless reference.is_a?(String) && digest?(value: expected_digest)
            producers = @document[:operations].select do |_id, operation|
              operation[:action] == 'grade' && operation[:outputs].values.any? { |slot| slot[:role] == 'assessment' && slot[:reference] == reference }
            end
            reject!(reason: :assessment_unavailable) unless producers.size == 1
            operation_id, operation = producers.first
            effect = checked(result: @owner.effect(scope_ref: @request[:scope_ref], operation_id: operation_id.to_s, task_context: @context))
            reject!(reason: :assessment_unavailable) unless effect[:state] == :completed
            evidence = committed_output(operation_id: operation_id.to_s, operation: operation, effect: effect, role: 'assessment')
            verify_assessment_identity(evidence: evidence)
            reject!(reason: :assessment_identity_mismatch) unless evidence[:reference] == reference && evidence[:digest] == expected_digest
            evidence.except(:assignment)
          end

          def verify_assessment_identity(evidence:, **)
            artifact = evidence[:artifact]
            operation_id = evidence[:operation_id]
            implementation = evidence[:assignment].slice(:implementation_ref, :implementation_digest)
            reference = implementation[:implementation_ref]
            expected_implementation_digest = implementation[:implementation_digest]
            reject!(reason: :assessment_identity_mismatch) unless reference.is_a?(String) && digest?(value: expected_implementation_digest)
            source = material(operation_id: operation_id.to_s, reference: reference, digest: expected_implementation_digest, role: 'implementation')
            expected = {
              schema_version: 2, scope_ref: @request[:scope_ref], operation_id: operation_id.to_s, input_digest: evidence[:input_digest],
              implementation_ref: { reference: reference, digest: expected_implementation_digest }, source_set_digest: source[:source_set_digest],
              parent_ref: source[:parent_ref]
            }
            reject!(reason: :assessment_identity_mismatch) unless expected.all? { |key, value| artifact[key] == value }
          end
        end
      end
    end
  end
end
