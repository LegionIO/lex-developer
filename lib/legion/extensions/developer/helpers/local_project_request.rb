# frozen_string_literal: true

require 'digest'
require 'legion/data/local'
require 'legion/extensions/developer/helpers/project_request'

module Legion
  module Extensions
    module Developer
      module Helpers
        # LOCAL custody is partitioned by a Host-resolved owner. It has no Tasker
        # edge, fleet tenant, or fallback conversion into the fleet custody tables.
        module LocalProjectRequest
          include Legion::Extensions::Helpers::Lex
          include Legion::Extensions::Developer::Helpers::ProjectSchema
          extend self

          LOCAL_OWNER_CONTEXT = 'lex-developer-local-custody-v1'
          AUTHENTICATED_SOURCES = %w[api jwt kerberos].freeze
          LOCAL_PROCESS_OWNER = 'process'

          def local?(task_context: nil, **)
            context = operation_context(task_context: task_context)
            local_candidate?(context: context) && local_owner(context: context)
          rescue Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid => e
            handle_exception(e, level: :debug, operation: :local_project_scope)
            false
          end

          def local_candidate?(task_context: nil, context: nil, **)
            context ||= operation_context(task_context: task_context)
            context[:tenant_id].nil? && no_fleet_handoff?(context: context)
          rescue Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid => e
            handle_exception(e, level: :debug, operation: :local_project_scope)
            false
          end

          def record_request(project_ref:, request_ref:, revision:, request:, expected_revision:, task_context: nil, initial_materials: [], **)
            local_custody(task_context: task_context) do |owner_key|
              identifier(value: project_ref)
              identifier(value: request_ref)
              request_revision(value: revision, expected: expected_revision)
              request_bytes = self.request(value: request, project_ref: project_ref, request_ref: request_ref, revision: revision,
                                           max_entries: custody_settings[:max_manifest_entries])
              reject!(reason: :local_tenant_forbidden) if request.key?(:tenant_id)
              reject! if request_bytes.bytesize > custody_settings[:max_material_bytes]
              declarations = request.fetch(:materials, [])
              reject! unless declarations.is_a?(Array) && initial_materials.is_a?(Array) && declarations.size == initial_materials.size
              reject! unless (declarations + initial_materials).all?(Hash)
              reject! if declarations.map { |item| item[:reference] }.uniq.size != declarations.size
              materials = Legion::Extensions::Developer::Helpers::ProjectRequest.validated_initial_materials(
                declarations: declarations, materials: initial_materials
              )
              row = Legion::Data::Model::Local::Developer::Request.record(
                owner_key: owner_key, project_ref: project_ref, request_ref: request_ref, revision: revision, request: request,
                expected_revision: expected_revision
              )
              materials.each do |material|
                Legion::Data::Model::Local::Developer::Material.commit_record(
                  owner_key: owner_key, invocation_ref: row[:id], invocation_digest: row[:request_digest], reference: material[:reference],
                  role: material[:role], bytes: material[:bytes]
                )
              end
              local_projection(row: row).merge(invocation_ref: row[:id], invocation_digest: row[:request_digest]).except(:request)
            end
          end

          def resolve_request(project_ref:, request_ref:, task_context: nil, **)
            local_custody(task_context: task_context) do |owner_key|
              identifier(value: project_ref)
              identifier(value: request_ref)
              row = Legion::Data::Model::Local::Developer::Request.resolve_record(owner_key: owner_key, project_ref: project_ref,
                                                                                  request_ref: request_ref)
              local_projection(row: row)
            end
          end

          def declared_initial_assignment(project_ref:, request_ref:, request:, task_context: nil, **)
            local_custody(task_context: task_context) do
              identifier(value: project_ref)
              identifier(value: request_ref)
              revision = request.is_a?(Hash) ? request[:request_revision] : nil
              request_revision(value: revision, expected: nil)
              self.request(value: request, project_ref: project_ref, request_ref: request_ref, revision: revision,
                           max_entries: custody_settings[:max_manifest_entries])
              reject!(reason: :local_tenant_forbidden) if request.key?(:tenant_id)
              Legion::Extensions::Developer::Helpers::ProjectRequest.initial_assignment_declaration(request: request)
              { success: true }
            end
          end

          def commit_initial_assignment(project_ref:, request_ref:, task_context: nil, **)
            local_custody(task_context: task_context) do |owner_key|
              row = Legion::Data::Model::Local::Developer::Request.resolve_record(owner_key: owner_key, project_ref: project_ref,
                                                                                  request_ref: request_ref)
              declaration, operation = Legion::Extensions::Developer::Helpers::ProjectRequest.initial_assignment_declaration(request: row[:request])
              assignment = Legion::Extensions::Developer::Helpers::ProjectRequest.initial_assignment_document(
                row: row, operation_id: declaration[:operation_id], operation: operation
              )
              bytes = self.bytes(value: assignment)
              reject!(reason: :initial_assignment_unavailable) unless bytes.bytesize <= [declaration[:max_bytes], custody_settings[:max_material_bytes]].min
              material = Legion::Data::Model::Local::Developer::Material.commit_record(
                owner_key: owner_key, invocation_ref: row[:id], invocation_digest: row[:request_digest], reference: operation[:input_ref],
                role: 'assignment', bytes: bytes
              )
              reject!(reason: :digest_mismatch) unless material[:reference] == operation[:input_ref] && material[:digest] == digest(bytes: bytes)
              Legion::Extensions::Developer::Helpers::ProjectRequest.initial_assignment_from(row: row, material: material)
            end
          end

          def initial_assignment(project_ref:, request_ref:, task_context: nil, **)
            local_custody(task_context: task_context) do |owner_key|
              row = Legion::Data::Model::Local::Developer::Request.resolve_record(owner_key: owner_key, project_ref: project_ref,
                                                                                  request_ref: request_ref)
              declaration, operation = Legion::Extensions::Developer::Helpers::ProjectRequest.initial_assignment_declaration(request: row[:request])
              material = Legion::Data::Model::Local::Developer::Material.read_record(
                owner_key: owner_key, request_id: row[:id], scope_ref: row[:scope_ref], reference: operation[:input_ref], role: 'assignment'
              )
              reject!(reason: :initial_assignment_unavailable) unless material[:byte_length] <= declaration[:max_bytes]
              Legion::Extensions::Developer::Helpers::ProjectRequest.initial_assignment_from(row: row, material: material)
            end
          end

          def local_custody(task_context: nil, **)
            reject!(reason: :local_custody_unavailable) unless custody_settings[:local_enabled] == true
            reject!(reason: :local_custody_unavailable) unless local_data_connected?
            load_local_models
            reject!(reason: :local_custody_unavailable) unless Legion::Data::Model::Local::Developer::Request.available?

            context = operation_context(task_context: task_context)
            reject!(reason: :local_fleet_handoff_forbidden) unless no_fleet_handoff?(context: context)
            owner = local_owner(context: context)
            reject!(reason: :owner_scope_unavailable) unless owner
            yield(owner_key(owner: owner))
          rescue Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid => e
            handle_exception(e, level: :warn, operation: :local_project_custody)
            { success: false, reason: e.reason }
          rescue Sequel::DatabaseError, Sequel::PoolTimeout => e
            handle_exception(e, level: :warn, operation: :local_project_custody)
            { success: false, reason: :local_custody_unavailable }
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :local_project_custody)
            { success: false, reason: :invalid_manifest }
          end

          def local_owner(context:, **)
            return verified_owner(context: context) if context[:principal_authenticated] == true
            return unless !context.key?(:principal_authenticated) && context[:operation_owner].to_s == LOCAL_PROCESS_OWNER

            process_owner(context: context)
          end

          def verified_owner(context:, **)
            return unless context[:operation_owner].nil? && AUTHENTICATED_SOURCES.include?(context[:principal_source].to_s)

            owner_from(context: context)
          end

          def process_owner(context:, **)
            return unless context[:principal_source].to_s == LOCAL_PROCESS_OWNER

            owner_from(context: context)
          end

          def owner_from(context:, **)
            principal = context[:principal_id]
            return unless context[:principal_type].to_s == 'human' && principal.is_a?(String) && principal.valid_encoding? &&
                          principal.bytesize.between?(1, 255) && !principal.empty?

            { principal_id: principal, principal_type: :human, principal_source: context[:principal_source].to_s }
          end

          def no_fleet_handoff?(context:, **)
            context[:tenant_id].nil? && context[:entry_binding].nil? && context[:relationship_id].nil? && context[:chain_id].nil? &&
              context[:parent_id].nil? && context[:master_id].nil?
          end

          def owner_key(owner:, **)
            Digest::SHA256.hexdigest(
              bytes(value: { schema: 1, context: LOCAL_OWNER_CONTEXT, principal_id: owner[:principal_id],
                             principal_type: owner[:principal_type].to_s, principal_source: owner[:principal_source] })
            )
          end

          def local_projection(row:, **)
            { success: true, project_ref: row[:project_ref], request_ref: row[:request_ref], request_revision: row[:revision],
              request_digest: row[:request_digest], scope_ref: row[:scope_ref], request: row[:request] }
          end

          def custody_settings(**)
            Legion::Extensions::Developer.settings.fetch(:custody)
          end

          def load_local_models(**)
            require 'legion/extensions/developer/local_models/request'
            require 'legion/extensions/developer/local_models/material'
            require 'legion/extensions/developer/local_models/effect'
          end
        end
      end
    end
  end
end
