# frozen_string_literal: true

require 'legion/extensions/developer/helpers/project_schema'

module Legion
  module Extensions
    module Developer
      module Helpers
        # Reads the original producer assignment, terminal effect and exact output bytes.
        class RecordedMaterial
          include Legion::Extensions::Helpers::Lex
          include Legion::Extensions::Developer::Helpers::ProjectSchema

          def initialize(request:, owner:, task_context:, origin: {}, **)
            @request = request
            @document = request.fetch(:request)
            @owner = owner
            @context = task_context
            @origin = origin
          end

          def read(reference:, digest:, role:, action:, **)
            producers = @document.fetch(:operations).select do |_id, operation|
              operation[:action] == action && operation.fetch(:outputs).values.any? do |slot|
                slot[:reference] == reference && slot[:role] == role
              end
            end
            reject!(reason: :report_producer_mismatch) unless producers.size == 1
            operation_id, operation = producers.first
            effect = checked(result: @owner.effect(scope_ref: @request[:scope_ref], operation_id: operation_id.to_s, task_context: @context, **@origin))
            reject!(reason: :effect_state_unavailable) unless effect[:state] == :completed
            evidence = output(operation_id: operation_id.to_s, operation: operation, effect: effect, role: role)
            reject!(reason: :digest_mismatch) unless evidence[:reference] == reference && evidence[:digest] == digest
            evidence
          end

          def checked(result:, **)
            reject!(reason: result[:reason] || :result_unavailable) unless result[:success] == true
            result
          end

          def output(operation_id:, operation:, effect:, role:, **)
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
            record = material(operation_id: operation_id, reference: acknowledgement[:reference], digest: acknowledgement[:digest], role: role,
                              byte_length: acknowledgement[:byte_length], max_bytes: slot[:max_bytes], raw: true)
            { reference: acknowledgement[:reference], digest: acknowledgement[:digest], artifact: record[:artifact],
              material_bytes: record[:material_bytes], assignment: assignment,
              effect: receipt, operation_id: operation_id, input_ref: operation[:input_ref], input_digest: input_digest }
          end

          def effect_payload(operation:, effect:, **)
            receipt = effect[:receipt]
            payload = receipt.is_a?(Hash) && receipt[:payload]
            reject!(reason: :effect_conflict) unless payload.is_a?(Hash) && receipt[:reference] == operation[:effect_receipt_ref] &&
                                                     digest(bytes: bytes(value: payload)) == receipt[:digest]
            expected_request = @request.slice(:project_ref, :request_ref, :request_revision, :request_digest)
            if @context[:tenant_id]
              expected_request[:tenant_id] = @context[:tenant_id]
            else
              expected_request[:scope_ref] = @request[:scope_ref]
            end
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
                                                     digest?(value: acknowledgement[:digest]) && acknowledgement[:byte_length].is_a?(Integer) &&
                                                     acknowledgement[:byte_length] >= 0
            [slots.first, acknowledgement]
          end

          def predecessor(assignment:, **)
            reference = assignment[:predecessor_effect_ref]
            expected = assignment[:predecessor_effect_digest]
            return if reference.nil? && expected.nil?

            producers = @document[:operations].select { |_id, operation| operation[:effect_receipt_ref] == reference }
            reject!(reason: :effect_conflict) unless producers.size == 1 && digest?(value: expected)
            operation_id, = producers.first
            prior = checked(result: @owner.effect(scope_ref: @request[:scope_ref], operation_id: operation_id.to_s, task_context: @context, **@origin))
            receipt = prior[:receipt]
            reject!(reason: :effect_conflict) unless prior[:state] == :completed && receipt.is_a?(Hash) && receipt[:reference] == reference &&
                                                     receipt[:digest] == expected && digest(bytes: bytes(value: receipt[:payload])) == expected
          end

          def material(operation_id:, reference:, digest:, role:, byte_length: nil, max_bytes: nil, raw: false, **)
            value = checked(result: @owner.read_material(scope_ref: @request[:scope_ref], operation_id: operation_id,
                                                         reference: reference, digest: digest, role: role, task_context: @context, **@origin))
            encoded = value[:material]
            reject!(reason: :digest_mismatch) unless encoded.is_a?(String) && self.digest(bytes: encoded) == digest &&
                                                     (!byte_length || encoded.bytesize == byte_length) && (!max_bytes || encoded.bytesize <= max_bytes)
            decoded = json_load(encoded)
            reject!(reason: :invalid_result_material) unless decoded.is_a?(Hash)
            raw ? { artifact: decoded, material_bytes: encoded } : decoded
          end
        end
      end
    end
  end
end
