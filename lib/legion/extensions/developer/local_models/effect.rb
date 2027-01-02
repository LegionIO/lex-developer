# frozen_string_literal: true

require 'sequel'
require 'legion/data/helper'
require 'legion/data/local'
require 'legion/extensions/developer/helpers/project_schema'

module Legion
  module Data
    module Model
      module Local
        module Developer
          extend Legion::Data::Helper

          class Effect < local_data_model(:developer_local_effects)
            include Legion::Logging::Helper
            extend Legion::Data::Model::Local

            TRANSITIONS = { 'absent' => %w[admitted], 'admitted' => %w[submitted refused uncertain],
                            'submitted' => %w[completed refused uncertain], 'uncertain' => %w[submitted completed refused uncertain] }.freeze

            class << self
              include Legion::Extensions::Developer::Helpers::ProjectSchema

              def read_record(owner_key:, request_id:, scope_ref:, operation_id: nil, reference: nil, **)
                reject! unless operation_id || reference

                rows = on.where(owner_key: owner_key, request_id: request_id, scope_ref: scope_ref)
                row = operation_id ? rows.first(operation_id: operation_id) : rows.first(reference: reference)
                row && snapshot(row: row)
              end

              def commit_record(owner_key:, request:, scope_ref:, operation_id:, effect:, **comparison)
                reference = effect.fetch(:reference)
                input_digest = effect.fetch(:input_digest)
                expected_state = effect.fetch(:expected_state)
                state = effect.fetch(:state)
                payload = effect.fetch(:payload)
                encoded = bytes(value: payload)
                identity = identity_bytes(payload: payload)
                key = { owner_key: owner_key, request_id: request[:id], scope_ref: scope_ref, operation_id: operation_id }
                values = {
                  reference: reference, input_digest: input_digest, identity_bytes: Sequel.blob(identity), state: state.to_s,
                  payload_bytes: Sequel.blob(encoded), payload_digest: digest(bytes: encoded),
                  evidence_bytes: state.to_s == 'completed' ? Sequel.blob(encoded) : nil,
                  evidence_digest: state.to_s == 'completed' ? digest(bytes: encoded) : nil
                }
                row = on.first(key)
                row ||= insert_intent(key: key, values: values, expected_state: expected_state.to_s)
                reject!(reason: :effect_conflict) unless row && row[:identity_bytes].to_s.b == identity.b
                return snapshot(row: row) if identical?(row: row, values: values)

                transition(
                  key: key, row: row, values: values, expected_state: expected_state.to_s,
                  expected_generation: comparison[:expected_generation], expected_receipt_digest: comparison[:expected_receipt_digest]
                )
              end

              def insert_intent(key:, values:, expected_state:, **)
                reject!(reason: :effect_conflict) unless expected_state == 'absent' && values[:state] == 'admitted'

                id = on.insert(key.merge(values, generation: 1, created_at: Time.now.utc))
                on.first(id: id)
              rescue Sequel::UniqueConstraintViolation => e
                handle_exception(e, level: :warn, operation: :commit_local_project_effect)
                on.first(key)
              end

              def transition(key:, row:, values:, expected_state:, expected_generation:, expected_receipt_digest:, **)
                permitted = TRANSITIONS.fetch(expected_state, [])
                valid = row[:state] == expected_state && row[:generation] == expected_generation &&
                        row[:payload_digest] == expected_receipt_digest && permitted.include?(values[:state])
                reject!(reason: :effect_conflict) unless valid

                changed = on.where(key.merge(generation: row[:generation], payload_digest: row[:payload_digest], state: expected_state))
                            .update(values.merge(generation: row[:generation] + 1))
                winner = on.first(key)
                reject!(reason: :effect_conflict) unless changed == 1 || (changed.zero? && identical?(row: winner, values: values))

                snapshot(row: winner)
              end

              def identical?(row:, values:, **)
                row && row[:reference] == values[:reference] && row[:input_digest] == values[:input_digest] &&
                  row[:state] == values[:state] && row[:identity_bytes].to_s.b == values[:identity_bytes].to_s.b &&
                  row[:payload_bytes].to_s.b == values[:payload_bytes].to_s.b
              end

              def identity_bytes(payload:, **)
                identity = payload.slice(:action, :destination, :request, :input)
                identity[:effect] = payload.fetch(:effect).slice(:kind, :task_id)
                bytes(value: identity)
              end

              def snapshot(row:, **)
                reject!(reason: :digest_mismatch) unless digest(bytes: row[:payload_bytes].to_s) == row[:payload_digest]

                {
                  success: true, state: row[:state].to_sym, receipt: receipt(row: row), generation: row[:generation],
                  transition_digest: row[:payload_digest],
                  transition: { reference: row[:reference], digest: row[:payload_digest], payload: json_load(row[:payload_bytes].to_s) }
                }
              end

              def receipt(row:, **)
                return unless row[:evidence_bytes]

                encoded = row[:evidence_bytes].to_s
                reject!(reason: :digest_mismatch) unless digest(bytes: encoded) == row[:evidence_digest]

                { reference: row[:reference], digest: row[:evidence_digest], payload: json_load(encoded) }
              end
            end
          end
        end
      end
    end
  end
end
