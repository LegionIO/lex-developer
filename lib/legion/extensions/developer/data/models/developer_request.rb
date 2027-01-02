# frozen_string_literal: true

require 'sequel'
require 'legion/logging/helper'
require 'legion/extensions/developer/helpers/project_schema'

module Legion
  module Extensions
    module Developer
      module Data
        module Model
          class DeveloperRequest < Sequel::Model
            include Legion::Logging::Helper
            include Legion::JSON::Helper

            class << self
              include Legion::Logging::Helper
              include Legion::Extensions::Developer::Helpers::ProjectSchema

              def available?(**)
                Legion::Data.connected? && !Legion::Data.connection.nil? && db.equal?(Legion::Data.connection)
              end

              def resolve_record(task_context:, project_ref: nil, request_ref: nil, scope_ref: nil, **)
                reject! unless scope_ref || (project_ref && request_ref)
                tenant_id = tenant(task_context: task_context)
                rows = where(tenant_id: tenant_id)
                rows = scope_ref ? rows.where(scope_ref: scope_ref) : rows.where(project_ref: project_ref, request_ref: request_ref)
                binding = operation_context(task_context: task_context)[:entry_binding]
                if binding
                  reject! unless binding.is_a?(Hash) && binding[:tenant_id] == tenant_id
                  rows = rows.where(revision: binding[:request_revision], request_digest: binding[:request_digest], scope_ref: binding[:scope_ref])
                end
                matches = rows.limit(2).all
                reject!(reason: :unavailable_material) if matches.empty?
                reject!(reason: :request_revision_ambiguous) if matches.size > 1
                matches.first.snapshot
              end

              def read_record(invocation_ref:, invocation_digest:, task_context: nil, **)
                reopen(invocation_ref: invocation_ref, invocation_digest: invocation_digest, task_context: task_context).snapshot
              end

              def record(project_ref:, request_ref:, revision:, request:, expected_revision:, task_context:, **)
                tenant_id = tenant(task_context: task_context)
                encoded = bytes(value: request)
                rows = where(tenant_id: tenant_id, project_ref: project_ref, request_ref: request_ref)
                existing = rows.where(revision: revision).first
                if existing
                  reject!(reason: :request_conflict) unless existing[:request_bytes].to_s.b == encoded.b && existing[:previous_revision] == expected_revision
                  return existing
                end

                previous = rows.order(Sequel.desc(:revision)).first
                reject!(reason: :request_conflict) unless previous&.[](:revision) == expected_revision && revision == (expected_revision || 0) + 1
                provenance = original_recording_context(request: request)
                create(tenant_id: tenant_id, original_recording_context: provenance && Sequel.blob(provenance),
                       project_ref: project_ref, request_ref: request_ref, revision: revision,
                       scope_ref: request.fetch(:scope_ref), previous_revision: expected_revision,
                       request_bytes: Sequel.blob(encoded), request_digest: digest(bytes: encoded), created_at: Time.now.utc)
              rescue Sequel::UniqueConstraintViolation => e
                handle_exception(e, level: :warn, operation: :record_project_request)
                result = rows.where(revision: revision).first
                unless result && result[:request_bytes].to_s.b == encoded.b && result[:previous_revision] == expected_revision
                  reject!(reason: :request_conflict)
                end
                result
              end

              def reopen(invocation_ref:, invocation_digest:, task_context: nil, **)
                row = where(id: invocation_ref, tenant_id: tenant(task_context: task_context)).first
                reject!(reason: :unavailable_material) unless row
                row.request
                reject!(reason: :digest_mismatch) unless row[:request_digest] == invocation_digest
                row
              end

              def freeze_invocation_association(invocation_ref:, invocation_digest:, association:, task_context: nil, **)
                row = reopen(invocation_ref: invocation_ref, invocation_digest: invocation_digest, task_context: task_context)
                encoded = bytes(value: association)
                stored = invocation_association(row: row)
                return row if stored && bytes(value: stored).b == encoded.b

                changed = where(id: row.id, tenant_id: tenant(task_context: task_context), invocation_association: nil)
                          .update(invocation_association: Sequel.blob(encoded))
                winner = where(id: row.id, tenant_id: tenant(task_context: task_context)).first
                reject!(reason: :request_conflict) unless winner && changed.between?(0, 1)
                reject!(reason: :request_conflict) unless bytes(value: invocation_association(row: winner)).b == encoded.b

                winner
              end

              def invocation_association(row:, **)
                encoded = row[:invocation_association]
                return if encoded.nil?

                value = json_load(encoded.to_s.b)
                reject!(reason: :request_conflict) unless bytes(value: value).b == encoded.to_s.b

                value
              end
            end

            def snapshot(**)
              { id: id, tenant_id: self[:tenant_id], project_ref: self[:project_ref], request_ref: self[:request_ref], revision: self[:revision],
                scope_ref: self[:scope_ref], request_digest: self[:request_digest], request: request,
                original_recording_context: self[:original_recording_context], invocation_association: self[:invocation_association] }
            end

            def request(**)
              encoded = self[:request_bytes].to_s
              unless Legion::Extensions::Developer::Helpers::ProjectSchema.digest(bytes: encoded) == self[:request_digest]
                Legion::Extensions::Developer::Helpers::ProjectSchema.reject!(reason: :digest_mismatch)
              end
              json_load(encoded)
            end

            def before_update
              # Runtime association is reserved for the later native root owner.
              Legion::Extensions::Developer::Helpers::ProjectSchema.reject!(reason: :request_conflict)
            end

            def before_destroy
              Legion::Extensions::Developer::Helpers::ProjectSchema.reject!(reason: :request_conflict)
            end
          end
        end
      end
    end
  end
end
