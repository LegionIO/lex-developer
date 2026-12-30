# frozen_string_literal: true

require 'legion/extensions/developer/helpers/project_schema'

module Legion
  module Extensions
    module Developer
      module Helpers
        module ProjectRequest
          include Legion::Extensions::Helpers::Lex
          include Legion::Extensions::Developer::Helpers::ProjectSchema
          extend self

          def record_request(project_ref:, request_ref:, revision:, request:, expected_revision:, task_context: nil, initial_materials: [], **)
            custody(task_context: task_context) do
              identifier(value: project_ref)
              identifier(value: request_ref)
              request_revision(value: revision, expected: expected_revision)
              request_bytes = self.request(value: request, project_ref: project_ref, request_ref: request_ref, revision: revision,
                                           max_entries: settings[:custody][:max_manifest_entries])
              reject! if request.key?(:tenant_id) && request[:tenant_id] != tenant(task_context: task_context)
              reject! if request_bytes.bytesize > settings[:custody][:max_material_bytes]
              declarations = request.fetch(:materials, [])
              reject! unless declarations.is_a?(Array) && initial_materials.is_a?(Array) && declarations.size == initial_materials.size
              reject! unless (declarations + initial_materials).all?(Hash)
              reject! if declarations.map { |item| item[:reference] }.uniq.size != declarations.size
              result = nil
              Legion::Data::Model::Developer::DeveloperRequest.db.transaction(mode: data_connection.database_type == :sqlite ? :immediate : nil) do
                row = Legion::Data::Model::Developer::DeveloperRequest.record(project_ref: project_ref, request_ref: request_ref, revision: revision,
                                                                              request: request, expected_revision: expected_revision,
                                                                              task_context: task_context)
                store_initial_materials(row: row, declarations: declarations, materials: initial_materials, task_context: task_context)
                result = request_projection(row: row).merge(invocation_ref: row.id, invocation_digest: row[:request_digest]).except(:request)
              end
              result
            end
          end

          def resolve_request(project_ref:, request_ref:, task_context: nil, **)
            custody(task_context: task_context) do
              identifier(value: project_ref)
              identifier(value: request_ref)
              rows = Legion::Data::Model::Developer::DeveloperRequest.where(tenant_id: tenant(task_context: task_context), project_ref: project_ref,
                                                                            request_ref: request_ref)
              row = select_request(rows: rows, task_context: task_context)
              request_projection(row: row)
            end
          end

          def resolve_assignment(scope_ref:, operation_id:, input_ref:, input_digest:, action:, task_context:, **)
            custody(task_context: task_context) do
              row, operation = operation_record(scope_ref: scope_ref, operation_id: operation_id, task_context: task_context)
              context = operation_context(task_context: task_context)
              unless operation[:action] == action && operation[:input_ref] == input_ref && context[:function_id] == operation.dig(:destination, :function_id)
                reject!(reason: :invalid_manifest)
              end
              material = material_record(row: row, reference: input_ref, digest: input_digest, role: 'assignment')
              assignment = json_load(material.material)
              validate_assignment(value: assignment, row: row, operation_id: operation_id, operation: operation)
              if assignment[:predecessor_effect_ref]
                predecessor = Legion::Data::Model::Developer::DeveloperEffect.where(tenant_id: row[:tenant_id], request_id: row.id, scope_ref: scope_ref,
                                                                                    reference: assignment[:predecessor_effect_ref]).first
                receipt = predecessor&.receipt
                unless predecessor && %w[completed
                                         refused].include?(predecessor[:state]) && receipt && receipt[:digest] == assignment[:predecessor_effect_digest] &&
                       receipt.dig(:payload, :effect, :task_id) == context[:parent_id] && receipt.dig(:payload, :effect, :root_task_id) == context[:master_id]
                  reject!(reason: :effect_conflict)
                end
              elsif !context[:task_id].is_a?(Integer) || !context[:master_id].is_a?(Integer) || context[:parent_id] != context[:master_id]
                reject!(reason: :effect_conflict)
              end
              { success: true, assignment: assignment, assignment_ref: input_ref, assignment_digest: input_digest }
            end
          end

          def read_material(scope_ref:, operation_id:, reference:, digest:, role:, task_context:, **)
            custody(task_context: task_context) do
              row, operation = operation_record(scope_ref: scope_ref, operation_id: operation_id, task_context: task_context)
              references = [operation[:input_ref], *operation.fetch(:materials, []), *operation[:outputs].values.map { |output| output[:reference] }]
              reject!(reason: :invalid_manifest) unless references.include?(reference)
              material = material_record(row: row, reference: reference, digest: digest, role: role)
              { success: true, material: material.material, reference: reference, digest: digest }
            end
          end

          def effect(scope_ref:, operation_id:, task_context:, **)
            custody(task_context: task_context) do
              row, = operation_record(scope_ref: scope_ref, operation_id: operation_id, task_context: task_context)
              record = Legion::Data::Model::Developer::DeveloperEffect.where(tenant_id: row[:tenant_id], request_id: row.id, scope_ref: scope_ref,
                                                                             operation_id: operation_id).first
              effect_projection(record: record)
            end
          end

          def commit_effect(scope_ref:, operation_id:, input_digest:, expected_state:, state:, payload:, task_context:,
                            **comparison)
            custody(task_context: task_context) do
              reject! unless bytes(value: payload).bytesize <= settings[:custody][:max_material_bytes]
              row, operation = operation_record(scope_ref: scope_ref, operation_id: operation_id, task_context: task_context)
              verify_current_assignment(row: row, operation: operation, operation_id: operation_id, input_digest: input_digest, task_context: task_context)
              record = Legion::Data::Model::Developer::DeveloperEffect.commit_transition(scope_ref: scope_ref, operation_id: operation_id,
                                                                                         input_digest: input_digest,
                                                                                         expected_state: expected_state, state: state, payload: payload,
                                                                                         task_context: task_context,
                                                                                         expected_generation: comparison[:expected_generation],
                                                                                         expected_receipt_digest: comparison[:expected_receipt_digest])
              effect_projection(record: record)
            end
          end

          def commit_material(scope_ref:, operation_id:, role:, bytes:, expected_absence:, task_context:, **)
            custody(task_context: task_context) do
              row, operation = operation_record(scope_ref: scope_ref, operation_id: operation_id, task_context: task_context)
              verify_current_assignment(row: row, operation: operation, operation_id: operation_id, task_context: task_context)
              slots = operation.fetch(:outputs).values.select { |output| output[:role] == role }
              reject! unless expected_absence == true && slots.size == 1 && bytes.is_a?(String)
              slot = slots.first
              reject! unless bytes.bytesize <= [slot[:max_bytes], settings[:custody][:max_material_bytes]].min
              validate_successor(row: row, slot: slot, bytes: bytes, operation_id: operation_id) if role == 'assignment'
              material = Legion::Data::Model::Developer::DeveloperMaterial.commit(request: row, reference: slot[:reference], role: role, bytes: bytes,
                                                                                  task_context: task_context)
              { success: true, reference: material[:reference], digest: material[:digest], byte_length: material[:byte_length] }
            end
          end

          private

          def store_initial_materials(row:, declarations:, materials:, task_context:)
            declarations.each do |declaration|
              reject! unless declaration.is_a?(Hash)
              item = materials.find { |material| material.is_a?(Hash) && material[:reference] == declaration[:reference] }
              identifier(value: declaration[:reference])
              identifier(value: declaration[:role])
              unless item && item[:role] == declaration[:role] && item[:bytes].is_a?(String) && item[:bytes].bytesize == declaration[:byte_length] &&
                     digest(bytes: item[:bytes]) == declaration[:sha256] && item[:bytes].bytesize <= settings[:custody][:max_material_bytes]
                reject!(reason: :digest_mismatch)
              end
              Legion::Data::Model::Developer::DeveloperMaterial.commit(request: row, reference: item[:reference], role: item[:role],
                                                                       bytes: item[:bytes], task_context: task_context)
            end
          end

          def validate_successor(row:, slot:, bytes:, operation_id:)
            assignment = json_load(bytes)
            schema(value: assignment)
            next_operation = row.request.fetch(:operations)[assignment[:operation_id]&.to_sym]
            reject! unless next_operation && next_operation[:input_ref] == slot[:reference] && assignment[:operation_id] != operation_id
            validate_assignment(value: assignment, row: row, operation_id: assignment[:operation_id], operation: next_operation)
            predecessor = Legion::Data::Model::Developer::DeveloperEffect.where(tenant_id: row[:tenant_id], request_id: row.id, scope_ref: row[:scope_ref],
                                                                                operation_id: operation_id).first
            receipt = predecessor&.receipt
            unless predecessor && %w[completed
                                     refused].include?(predecessor[:state]) && receipt && assignment[:predecessor_effect_ref] == receipt[:reference] &&
                   assignment[:predecessor_effect_digest] == receipt[:digest]
              reject!(reason: :effect_conflict)
            end
            reject!(reason: :digest_mismatch) unless self.bytes(value: assignment).b == bytes.b
          end

          def custody(task_context:)
            reject!(reason: :custody_unavailable) unless settings.dig(:custody, :enabled) == true
            tenant(task_context: task_context)
            unless data_connection && defined?(Legion::Data::Model::Developer::DeveloperRequest) &&
                   Legion::Data::Model::Developer::DeveloperRequest.db.equal?(data_connection)
              reject!(reason: :custody_unavailable)
            end
            yield
          rescue Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid => e
            handle_exception(e, level: :warn, operation: :project_custody)
            { success: false, reason: e.reason }
          rescue Sequel::DatabaseError, Sequel::PoolTimeout => e
            handle_exception(e, level: :warn, operation: :project_custody)
            { success: false, reason: :custody_unavailable }
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :project_custody)
            { success: false, reason: :invalid_manifest }
          end

          def select_request(rows:, task_context:)
            context = operation_context(task_context: task_context)
            binding = context[:entry_binding]
            if binding
              reject!(reason: :invalid_manifest) unless binding.is_a?(Hash) && binding[:tenant_id] == tenant(task_context: task_context)
              rows = rows.where(revision: binding[:request_revision], request_digest: binding[:request_digest], scope_ref: binding[:scope_ref])
            end
            matches = rows.limit(2).all
            reject!(reason: :unavailable_material) if matches.empty?
            reject!(reason: :request_revision_ambiguous) if matches.size > 1
            matches.first
          end

          def operation_record(scope_ref:, operation_id:, task_context:)
            identifier(value: scope_ref)
            identifier(value: operation_id)
            rows = Legion::Data::Model::Developer::DeveloperRequest.where(tenant_id: tenant(task_context: task_context), scope_ref: scope_ref)
            row = select_request(rows: rows, task_context: task_context)
            operation = row.request.fetch(:operations)[operation_id.to_sym]
            reject! unless operation
            [row, operation]
          end

          def material_record(row:, reference:, digest:, role:)
            record = Legion::Data::Model::Developer::DeveloperMaterial.where(tenant_id: row[:tenant_id], request_id: row.id, scope_ref: row[:scope_ref],
                                                                             reference: reference).first
            reject!(reason: :unavailable_material) unless record && record[:role] == role
            reject!(reason: :digest_mismatch) unless record[:digest] == digest
            record.material
            record
          end

          def verify_current_assignment(row:, operation:, operation_id:, task_context:, input_digest: nil)
            record = Legion::Data::Model::Developer::DeveloperMaterial.where(tenant_id: row[:tenant_id], request_id: row.id, scope_ref: row[:scope_ref],
                                                                             reference: operation[:input_ref]).first
            reject!(reason: :unavailable_material) unless record
            result = resolve_assignment(scope_ref: row[:scope_ref], operation_id: operation_id, input_ref: operation[:input_ref],
                                        input_digest: input_digest || record[:digest], action: operation[:action], task_context: task_context)
            reject!(reason: result[:reason]) unless result[:success]
          end

          def validate_assignment(value:, row:, operation_id:, operation:)
            schema(value: value)
            identity = operation.except(:input_ref, :materials).merge(
              project_ref: row[:project_ref], request_ref: row[:request_ref], request_revision: row[:revision], request_digest: row[:request_digest],
              scope_ref: row[:scope_ref], operation_id: operation_id, action: operation[:action], destination: operation[:destination],
              output_scope: row[:scope_ref], outputs: operation[:outputs], effect_receipt_ref: operation[:effect_receipt_ref]
            )
            request = row.request
            identity[:construction_policy] = request[:construction_policy] if request[:request_kind] == 'construct'
            reject! unless identity.all? { |key, item| value[key] == item }
            reject! if value.key?(:input_digest) || value.key?(:input_ref)
          end

          def request_projection(row:)
            { success: true, project_ref: row[:project_ref], request_ref: row[:request_ref], request_revision: row[:revision],
              request_digest: row[:request_digest], scope_ref: row[:scope_ref], request: row.request }
          end

          def effect_projection(record:)
            return { success: true, state: :absent, receipt: nil } unless record

            reject!(reason: :digest_mismatch) unless digest(bytes: record[:payload_bytes].to_s) == record[:payload_digest]
            { success: true, state: record[:state].to_sym, receipt: record.receipt,
              generation: record[:generation], transition_digest: record[:payload_digest] }
          end
        end
      end
    end
  end
end
