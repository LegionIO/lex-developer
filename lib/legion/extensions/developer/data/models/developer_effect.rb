# frozen_string_literal: true

require 'sequel'
require 'legion/logging/helper'
require 'legion/extensions/developer/helpers/project_schema'

module Legion
  module Extensions
    module Developer
      module Data
        module Model
          class DeveloperEffect < Sequel::Model
            include Legion::Logging::Helper
            include Legion::JSON::Helper

            TRANSITIONS = { 'absent' => %w[admitted], 'admitted' => %w[submitted refused uncertain],
                            'submitted' => %w[completed refused uncertain], 'uncertain' => %w[submitted completed refused uncertain] }.freeze

            class << self
              include Legion::Logging::Helper
              include Legion::Extensions::Developer::Helpers::ProjectSchema

              def read_record(request_id:, scope_ref:, task_context:, operation_id: nil, reference: nil, **)
                reject! unless operation_id || reference
                rows = where(tenant_id: tenant(task_context: task_context), request_id: request_id, scope_ref: scope_ref)
                row = operation_id ? rows.where(operation_id: operation_id).first : rows.where(reference: reference).first
                row&.snapshot
              end

              def material_admission(request_id:, scope_ref:, operation_id:, task_context:, **)
                record = where(tenant_id: tenant(task_context: task_context), request_id: request_id, scope_ref: scope_ref,
                               operation_id: operation_id).first
                return unless record

                record.snapshot
                payload = json_load(record[:payload_bytes].to_s)
                evidence(value: payload, terminal: false)
                original = record[:identity_bytes].to_s
                reject!(reason: :effect_conflict) unless original.b == immutable_identity(payload: payload).b
                { state: record[:state], reference: record[:reference], input_digest: record[:input_digest],
                  identity: payload.dig(:effect, :identity), intent: json_load(original) }
              end

              def commit_record(scope_ref:, operation_id:, input_digest:, expected_state:, state:, payload:, task_context:, **comparison)
                commit_transition(scope_ref: scope_ref, operation_id: operation_id, input_digest: input_digest, expected_state: expected_state,
                                  state: state, payload: payload, task_context: task_context, **comparison).snapshot
              end

              def commit_transition(scope_ref:, operation_id:, input_digest:, expected_state:, state:, payload:, task_context:,
                                    **comparison)
                tenant_id = tenant(task_context: task_context)
                has_evidence = evidence(value: payload, terminal: state.to_s == 'completed')
                encoded = bytes(value: payload)
                reject! if encoded.bytesize > Legion::Extensions::Developer::Helpers::ProjectRequest.settings[:custody][:max_material_bytes]
                identity_bytes = immutable_identity(payload: payload)
                reject!(reason: :effect_conflict) unless payload.dig(:request, :tenant_id) == tenant_id && payload.dig(:input, :digest) == input_digest
                request = effect_request(payload: payload, scope_ref: scope_ref, tenant_id: tenant_id)
                operation = request.request.fetch(:operations)[operation_id.to_sym]
                declared = operation&.slice(:action, :destination, :input_ref)
                actual = payload.slice(:action, :destination).merge(input_ref: payload.dig(:input, :reference))
                reject!(reason: :effect_conflict) unless declared == actual
                material = Legion::Extensions::Developer::Data::Model::DeveloperMaterial.where(
                  tenant_id: tenant_id, request_id: request.id, scope_ref: scope_ref, reference: payload.dig(:input, :reference), digest: input_digest
                ).first
                reject!(reason: :unavailable_material) unless material
                material.material
                assignment = Legion::Extensions::Developer::Helpers::ProjectRequest.resolve_assignment(
                  scope_ref: scope_ref, operation_id: operation_id, input_ref: operation[:input_ref], input_digest: input_digest,
                  action: operation[:action], task_context: task_context
                )
                reject!(reason: assignment[:reason]) unless assignment[:success]
                context = operation_context(task_context: task_context)
                unless context[:task_id] == payload.dig(:effect, :task_id) && (context[:master_id] || context[:task_id]) == payload.dig(:effect, :root_task_id)
                  reject!(reason: :effect_conflict)
                end
                key = { tenant_id: tenant_id, scope_ref: scope_ref, operation_id: operation_id }
                values = { request_id: request.id, reference: operation.fetch(:effect_receipt_ref), input_digest: input_digest,
                           identity_bytes: Sequel.blob(identity_bytes), state: state.to_s,
                           payload_bytes: Sequel.blob(encoded), payload_digest: digest(bytes: encoded),
                           evidence_bytes: has_evidence ? Sequel.blob(encoded) : nil, evidence_digest: has_evidence ? digest(bytes: encoded) : nil }
                transition(key: key, values: values, expected_state: expected_state.to_s,
                           expected_generation: comparison[:expected_generation], expected_receipt_digest: comparison[:expected_receipt_digest])
              end

              def immutable_identity(payload:, **)
                identity = payload.slice(:action, :destination, :request, :input)
                identity[:effect] = payload.fetch(:effect).slice(:kind, :task_id, :root_task_id)
                bytes(value: identity)
              end

              def effect_request(payload:, scope_ref:, tenant_id:, **)
                identity = payload.fetch(:request)
                query = { tenant_id: tenant_id, scope_ref: scope_ref, project_ref: identity[:project_ref], request_ref: identity[:request_ref],
                          revision: identity[:request_revision], request_digest: identity[:request_digest] }
                request = Legion::Extensions::Developer::Data::Model::DeveloperRequest.where(query).first
                reject!(reason: :effect_conflict) unless request
                request.request
                request
              end

              def insert_intent(key:, values:, expected_state:, **)
                reject!(reason: :effect_conflict) unless expected_state == 'absent' && values[:state] == 'admitted'
                create(key.merge(values, generation: 1, created_at: Time.now.utc))
              rescue Sequel::UniqueConstraintViolation => e
                handle_exception(e, level: :warn, operation: :commit_project_effect)
                where(key).first
              end

              def compare_transition(record:, values:, expected_state:, expected_generation:, expected_receipt_digest:, **)
                original = json_load(record[:payload_bytes].to_s).dig(:effect, :identity)
                proposed = json_load(values[:payload_bytes].to_s).dig(:effect, :identity)
                permitted = Legion::Extensions::Developer::Data::Model::DeveloperEffect::TRANSITIONS.fetch(expected_state, [])
                unless record[:state] == expected_state && record[:generation] == expected_generation && record[:payload_digest] == expected_receipt_digest &&
                       permitted.include?(values[:state]) && (original.nil? || original == proposed)
                  reject!(reason: :effect_conflict)
                end
              end

              def transition(key:, values:, expected_state:, expected_generation:, expected_receipt_digest:, **)
                result = where(key).first
                result ||= insert_intent(key: key, values: values, expected_state: expected_state)
                reject!(reason: :effect_conflict) unless result && result[:identity_bytes].to_s.b == values[:identity_bytes].to_s.b
                return result if result[:state] == values[:state] && result[:payload_bytes].to_s.b == values[:payload_bytes].to_s.b

                compare_transition(record: result, values: values, expected_state: expected_state,
                                   expected_generation: expected_generation, expected_receipt_digest: expected_receipt_digest)
                changed = conditional_transition(key: key, generation: result[:generation], payload_digest: result[:payload_digest],
                                                 expected_state: expected_state, values: values.merge(generation: result[:generation] + 1))
                winner = where(key).first
                reject!(reason: :effect_conflict) unless changed == 1 || (changed.zero? && identical_transition?(record: winner, values: values))
                winner
              end

              def conditional_transition(key:, generation:, payload_digest:, expected_state:, values:, **)
                attributes = values.dup
                %i[identity_bytes payload_bytes evidence_bytes].each do |field|
                  attributes[field] = Sequel.blob(attributes[field]) if attributes[field]
                end
                where(key.merge(generation: generation, payload_digest: payload_digest, state: expected_state)).update(attributes)
              end

              def identical_transition?(record:, values:, **)
                return false unless record

                record[:request_id] == values[:request_id] && record[:state] == values[:state] &&
                  record[:identity_bytes].to_s.b == values[:identity_bytes].to_s.b && record[:payload_bytes].to_s.b == values[:payload_bytes].to_s.b
              end
            end

            def snapshot(**)
              unless Legion::Extensions::Developer::Helpers::ProjectSchema.digest(bytes: self[:payload_bytes].to_s) == self[:payload_digest]
                Legion::Extensions::Developer::Helpers::ProjectSchema.reject!(reason: :digest_mismatch)
              end
              { success: true, state: self[:state].to_sym, receipt: receipt, generation: self[:generation], transition_digest: self[:payload_digest],
                transition: { reference: self[:reference], digest: self[:payload_digest], payload: json_load(self[:payload_bytes].to_s) } }
            end

            def receipt(**)
              return unless self[:evidence_bytes]

              encoded = self[:evidence_bytes].to_s
              unless Legion::Extensions::Developer::Helpers::ProjectSchema.digest(bytes: encoded) == self[:evidence_digest]
                Legion::Extensions::Developer::Helpers::ProjectSchema.reject!(reason: :digest_mismatch)
              end
              { reference: self[:reference], digest: self[:evidence_digest], payload: json_load(encoded) }
            end

            def before_update
              Legion::Extensions::Developer::Helpers::ProjectSchema.reject!(reason: :effect_conflict)
            end

            def before_destroy
              Legion::Extensions::Developer::Helpers::ProjectSchema.reject!(reason: :effect_conflict)
            end
          end
        end
      end
    end
  end
end
