# frozen_string_literal: true

require 'sequel'
require 'legion/logging/helper'
require 'legion/extensions/developer/helpers/project_schema'

module Legion
  module Data
    module Model
      module Developer
        class DeveloperRequest < Sequel::Model
          include Legion::Logging::Helper
          include Legion::JSON::Helper

          class << self
            include Legion::Logging::Helper
            include Legion::Extensions::Developer::Helpers::ProjectSchema

            def record(project_ref:, request_ref:, revision:, request:, expected_revision:, task_context:, **)
              tenant_id = tenant(task_context: task_context)
              encoded = bytes(value: request)
              result = nil
              db.transaction(mode: db.database_type == :sqlite ? :immediate : nil) do
                rows = where(tenant_id: tenant_id, project_ref: project_ref, request_ref: request_ref)
                existing = rows.where(revision: revision).first
                if existing
                  reject!(reason: :request_conflict) unless existing[:request_bytes].to_s.b == encoded.b && existing[:previous_revision] == expected_revision
                  result = existing
                  next
                end
                previous = rows.order(Sequel.desc(:revision)).for_update.first
                reject!(reason: :request_conflict) unless previous&.[](:revision) == expected_revision && revision == (expected_revision || 0) + 1
                begin
                  db.transaction(savepoint: true) do
                    result = create(tenant_id: tenant_id, project_ref: project_ref, request_ref: request_ref, revision: revision,
                                    scope_ref: request.fetch(:scope_ref), previous_revision: expected_revision,
                                    request_bytes: Sequel.blob(encoded), request_digest: digest(bytes: encoded), created_at: Time.now.utc)
                  end
                rescue Sequel::UniqueConstraintViolation => e
                  handle_exception(e, level: :warn, operation: :record_project_request)
                  result = rows.where(revision: revision).for_update.first
                  unless result && result[:request_bytes].to_s.b == encoded.b && result[:previous_revision] == expected_revision
                    reject!(reason: :request_conflict)
                  end
                end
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
