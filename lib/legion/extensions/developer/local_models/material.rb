# frozen_string_literal: true

require 'sequel'
require 'legion/data/helper'
require 'legion/data/local'
require 'legion/extensions/developer/helpers/project_schema'
require 'legion/extensions/developer/local_models/request'

module Legion
  module Data
    module Model
      module Local
        module Developer
          extend Legion::Data::Helper

          class Material < local_data_model(:developer_local_materials)
            include Legion::Logging::Helper
            extend Legion::Data::Model::Local

            class << self
              include Legion::Extensions::Developer::Helpers::ProjectSchema

              def commit_record(owner_key:, invocation_ref:, invocation_digest:, reference:, role:, bytes:, **)
                request = Legion::Data::Model::Local::Developer::Request.reopen(
                  owner_key: owner_key, invocation_ref: invocation_ref, invocation_digest: invocation_digest
                )
                commit(owner_key: owner_key, request: request, reference: reference, role: role, bytes: bytes)
              end

              def read_record(owner_key:, request_id:, scope_ref:, reference:, digest: nil, role: nil, **)
                row = on.first(owner_key: owner_key, request_id: request_id, scope_ref: scope_ref, reference: reference)
                reject!(reason: :unavailable_material) unless row && (!role || row[:role] == role)
                reject!(reason: :digest_mismatch) if digest && row[:digest] != digest

                snapshot(row: row)
              end

              def optional_record(owner_key:, request_id:, scope_ref:, reference:, role:, **)
                row = on.first(owner_key: owner_key, request_id: request_id, scope_ref: scope_ref, reference: reference)
                row && row[:role] == role ? snapshot(row: row) : nil
              end

              def commit(owner_key:, request:, reference:, role:, bytes:, **)
                reject! unless bytes.is_a?(String) && request[:owner_key] == owner_key

                attributes = { owner_key: owner_key, request_id: request[:id], scope_ref: request[:scope_ref], reference: reference, role: role,
                               bytes: Sequel.blob(bytes.b), byte_length: bytes.bytesize, digest: digest(bytes: bytes), created_at: Time.now.utc }
                key = attributes.slice(:owner_key, :scope_ref, :reference)
                row = on.first(key)
                unless row
                  begin
                    id = on.insert(attributes)
                    row = on.first(id: id)
                  rescue Sequel::UniqueConstraintViolation => e
                    handle_exception(e, level: :warn, operation: :commit_local_project_material)
                    row = on.first(key)
                  end
                end
                matching = row && %i[request_id role byte_length digest].all? { |field| row[field] == attributes[field] }
                reject!(reason: :material_conflict) unless matching && row[:bytes].to_s.b == bytes.b

                snapshot(row: row)
              end

              def snapshot(row:, **)
                { id: row[:id], reference: row[:reference], role: row[:role], digest: row[:digest], byte_length: row[:byte_length],
material: material(row: row) }
              end

              def material(row:, **)
                value = row[:bytes].to_s.b
                reject!(reason: :digest_mismatch) unless value.bytesize == row[:byte_length] && digest(bytes: value) == row[:digest]

                value
              end
            end
          end
        end
      end
    end
  end
end
