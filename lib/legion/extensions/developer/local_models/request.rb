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

          class Request < local_data_model(:developer_local_requests)
            include Legion::Logging::Helper
            include Legion::JSON::Helper
            extend Legion::Data::Helper
            extend Legion::Data::Model::Local

            class << self
              include Legion::Extensions::Developer::Helpers::ProjectSchema

              def available?(**) = local_data_connected?

              def record(owner_key:, project_ref:, request_ref:, revision:, request:, expected_revision:, **)
                encoded = bytes(value: request)
                rows = on.where(owner_key: owner_key, project_ref: project_ref, request_ref: request_ref)
                existing = rows.where(revision: revision).first
                if existing
                  reject!(reason: :request_conflict) unless existing[:request_bytes].to_s.b == encoded.b && existing[:previous_revision] == expected_revision

                  return snapshot(row: existing)
                end

                previous = rows.order(Sequel.desc(:revision)).first
                reject!(reason: :request_conflict) unless previous&.[](:revision) == expected_revision && revision == (expected_revision || 0) + 1
                provenance = original_recording_context(request: request)
                id = on.insert(owner_key: owner_key, original_recording_context: provenance && Sequel.blob(provenance),
                               project_ref: project_ref, request_ref: request_ref, revision: revision,
                               scope_ref: request.fetch(:scope_ref), previous_revision: expected_revision, request_bytes: Sequel.blob(encoded),
                               request_digest: digest(bytes: encoded), created_at: Time.now.utc)
                snapshot(row: on.first(id: id))
              rescue Sequel::UniqueConstraintViolation => e
                handle_exception(e, level: :warn, operation: :record_local_project_request)
                winner = rows.where(revision: revision).first
                unless winner && winner[:request_bytes].to_s.b == encoded.b && winner[:previous_revision] == expected_revision
                  reject!(reason: :request_conflict)
                end

                snapshot(row: winner)
              end

              def resolve_record(owner_key:, project_ref: nil, request_ref: nil, scope_ref: nil, task_context: nil, **)
                reject! unless scope_ref || (project_ref && request_ref)

                rows = on.where(owner_key: owner_key)
                rows = scope_ref ? rows.where(scope_ref: scope_ref) : rows.where(project_ref: project_ref, request_ref: request_ref)
                binding = operation_context(task_context: task_context)[:entry_binding]
                if binding
                  reject!(reason: :request_revision_mismatch) unless binding.is_a?(Hash) && binding[:tenant_id].nil?
                  rows = rows.where(revision: binding[:request_revision], request_digest: binding[:request_digest], scope_ref: binding[:scope_ref])
                end
                matches = rows.limit(2).all
                reject!(reason: :unavailable_material) if matches.empty?
                reject!(reason: :request_revision_ambiguous) if matches.size > 1

                snapshot(row: matches.first)
              end

              def reopen(owner_key:, invocation_ref:, invocation_digest:, **)
                row = on.first(id: invocation_ref, owner_key: owner_key)
                reject!(reason: :unavailable_material) unless row
                request(row: row)
                reject!(reason: :digest_mismatch) unless row[:request_digest] == invocation_digest

                snapshot(row: row)
              end

              def freeze_invocation_association(owner_key:, invocation_ref:, invocation_digest:, association:, **)
                row = on.first(id: invocation_ref, owner_key: owner_key)
                reject!(reason: :unavailable_material) unless row
                request(row: row)
                reject!(reason: :digest_mismatch) unless row[:request_digest] == invocation_digest

                encoded = bytes(value: association)
                stored = invocation_association(row: row)
                return snapshot(row: row) if stored && bytes(value: stored).b == encoded.b

                changed = on.where(id: row[:id], owner_key: owner_key, invocation_association: nil)
                            .update(invocation_association: Sequel.blob(encoded))
                winner = on.first(id: row[:id], owner_key: owner_key)
                reject!(reason: :request_conflict) unless winner && changed.between?(0, 1)
                reject!(reason: :request_conflict) unless bytes(value: invocation_association(row: winner)).b == encoded.b

                snapshot(row: winner)
              end

              def invocation_association(row:, **)
                encoded = row[:invocation_association]
                return if encoded.nil?

                value = json_load(encoded.to_s.b)
                reject!(reason: :request_conflict) unless bytes(value: value).b == encoded.to_s.b

                value
              end

              def read_invocation_association(owner_key:, invocation_ref:, invocation_digest:, **)
                row = on.first(id: invocation_ref, owner_key: owner_key)
                reject!(reason: :unavailable_material) unless row
                request(row: row)
                reject!(reason: :digest_mismatch) unless row[:request_digest] == invocation_digest

                invocation_association(row: row)
              end

              def request(row:, **)
                encoded = row[:request_bytes].to_s.b
                reject!(reason: :digest_mismatch) unless digest(bytes: encoded) == row[:request_digest]

                json_load(encoded)
              end

              def snapshot(row:, **)
                { id: row[:id], owner_key: row[:owner_key], project_ref: row[:project_ref], request_ref: row[:request_ref], revision: row[:revision],
                  scope_ref: row[:scope_ref], request_digest: row[:request_digest], request: request(row: row),
                  original_recording_context: row[:original_recording_context] }
              end
            end
          end
        end
      end
    end
  end
end
