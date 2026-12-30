# frozen_string_literal: true

require 'sequel'
require 'legion/logging/helper'
require 'legion/extensions/developer/helpers/project_schema'

module Legion
  module Data
    module Model
      module Developer
        class DeveloperMaterial < Sequel::Model
          include Legion::Logging::Helper

          class << self
            include Legion::Logging::Helper
            include Legion::Extensions::Developer::Helpers::ProjectSchema

            def commit(request:, reference:, role:, bytes:, task_context:, **)
              tenant_id = tenant(task_context: task_context)
              reject! unless bytes.is_a?(String) && request[:tenant_id] == tenant_id
              attributes = { tenant_id: tenant_id, request_id: request.id, scope_ref: request[:scope_ref], reference: reference,
                             role: role, bytes: Sequel.blob(bytes.b), byte_length: bytes.bytesize,
                             digest: digest(bytes: bytes), created_at: Time.now.utc }
              result = nil
              db.transaction(mode: db.database_type == :sqlite ? :immediate : nil) do
                key = attributes.slice(:tenant_id, :scope_ref, :reference)
                result = where(key).first
                unless result
                  begin
                    db.transaction(savepoint: true) { result = create(attributes) }
                  rescue Sequel::UniqueConstraintViolation => e
                    handle_exception(e, level: :warn, operation: :commit_project_material)
                    result = where(key).for_update.first
                  end
                end
                matching = result && %i[request_id role byte_length digest].all? { |field| result[field] == attributes[field] }
                reject!(reason: :material_conflict) unless matching && result[:bytes].to_s.b == bytes.b
              end
              result
            end
          end

          def material(**)
            result = self[:bytes].to_s.b
            unless result.bytesize == self[:byte_length] && Legion::Extensions::Developer::Helpers::ProjectSchema.digest(bytes: result) == self[:digest]
              Legion::Extensions::Developer::Helpers::ProjectSchema.reject!(reason: :digest_mismatch)
            end
            result
          end

          def before_update
            Legion::Extensions::Developer::Helpers::ProjectSchema.reject!(reason: :material_conflict)
          end

          def before_destroy
            Legion::Extensions::Developer::Helpers::ProjectSchema.reject!(reason: :material_conflict)
          end
        end
      end
    end
  end
end
