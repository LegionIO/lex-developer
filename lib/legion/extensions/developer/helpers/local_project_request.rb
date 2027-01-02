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
            handle_exception(e, level: :warn, operation: :local_project_scope)
            false
          end

          def local_candidate?(task_context: nil, context: nil, **)
            context ||= operation_context(task_context: task_context)
            context[:tenant_id].nil? && local_execution_context?(context: context)
          rescue Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid => e
            handle_exception(e, level: :warn, operation: :local_project_scope)
            false
          end

          # `local_operation` enters this context only after Host reopens and
          # validates a persisted local root or relationship child. It is not
          # accepted from an API body, header, or runner argument. A plain
          # tenantless context remains standalone; a lineage-bearing context
          # must satisfy this complete saved-binding shape.
          def bound_local_operation?(task_context: nil, context: nil, **)
            context ||= operation_context(task_context: task_context)
            binding = context[:entry_binding]
            context[:tenant_id].nil? && context[:local_operation] == true && binding.is_a?(Hash) &&
              valid_bound_local_binding?(binding: binding, context: context) && valid_local_lineage?(context: context)
          rescue Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid => e
            handle_exception(e, level: :warn, operation: :local_project_scope)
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
              Legion::Extensions::Developer::Helpers::VerificationHandoff.validate_request(request: request, materials: materials)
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

          def resolve_request(project_ref:, request_ref:, task_context: nil, invocation_ref: nil, invocation_digest: nil, **)
            local_custody(task_context: task_context) do |owner_key|
              identifier(value: project_ref)
              identifier(value: request_ref)
              row = read_request_row(owner_key: owner_key, project_ref: project_ref, request_ref: request_ref,
                                     task_context: task_context, invocation_ref: invocation_ref, invocation_digest: invocation_digest)
              local_projection(row: row)
            end
          end

          # A trusted owner records this association before asking Host/Tasker
          # to persist a bound LOCAL root. Public local_operation requests do
          # not pass any of these fields.
          def freeze_origin(invocation_ref:, invocation_digest:, function_id:, args:, idempotency_key:, entry_binding:, task_context: nil, **)
            local_custody(task_context: task_context) do |owner_key|
              row = Legion::Data::Model::Local::Developer::Request.reopen(
                owner_key: owner_key, invocation_ref: invocation_ref, invocation_digest: invocation_digest
              )
              association = Legion::Extensions::Developer::Helpers::ProjectRequest.origin_association_document(
                row: row, function_id: function_id, args: args, idempotency_key: idempotency_key, entry_binding: entry_binding
              )
              stored = Legion::Data::Model::Local::Developer::Request.freeze_invocation_association(
                owner_key: owner_key, invocation_ref: invocation_ref, invocation_digest: invocation_digest, association: association
              )
              Legion::Extensions::Developer::Helpers::ProjectRequest.origin_receipt(row: stored, association: association)
            end
          end

          def saved_origin(project_ref:, request_ref:, task_context: nil, invocation_ref: nil, invocation_digest: nil, **)
            local_custody(task_context: task_context) do |owner_key|
              row = read_request_row(owner_key: owner_key, project_ref: project_ref, request_ref: request_ref,
                                     task_context: task_context, invocation_ref: invocation_ref, invocation_digest: invocation_digest)
              association = Legion::Data::Model::Local::Developer::Request.read_invocation_association(
                owner_key: owner_key, invocation_ref: row[:id], invocation_digest: row[:request_digest]
              )
              if association
                association = Legion::Extensions::Developer::Helpers::ProjectRequest.validated_origin_association(
                  row: row, association: association, function_id: association[:function_id],
                  args: { project_ref: project_ref, request_ref: request_ref }
                )
              end
              { success: true, invocation_ref: row[:id], invocation_digest: row[:request_digest], association: association }
            end
          end

          def prepare_origin(function_id:, args:, origin:, task_context: nil, **)
            local_custody(task_context: task_context) do |owner_key|
              invocation_ref, invocation_digest = Legion::Extensions::Developer::Helpers::ProjectRequest.origin_references(origin: origin)
              row = Legion::Data::Model::Local::Developer::Request.reopen(
                owner_key: owner_key, invocation_ref: invocation_ref, invocation_digest: invocation_digest
              )
              Legion::Extensions::Developer::Helpers::ProjectRequest.origin_preparation(row: row, function_id: function_id, args: args)
            end
          end

          def resolve_origin(function_id:, args:, origin:, task_context: nil, **)
            local_custody(task_context: task_context) do |owner_key|
              invocation_ref, invocation_digest = Legion::Extensions::Developer::Helpers::ProjectRequest.origin_references(origin: origin)
              row = Legion::Data::Model::Local::Developer::Request.reopen(
                owner_key: owner_key, invocation_ref: invocation_ref, invocation_digest: invocation_digest
              )
              association = Legion::Data::Model::Local::Developer::Request.read_invocation_association(
                owner_key: owner_key, invocation_ref: invocation_ref, invocation_digest: invocation_digest
              )
              reject!(reason: :origin_unavailable) unless association
              association = Legion::Extensions::Developer::Helpers::ProjectRequest.validated_origin_association(
                row: row, association: association, function_id: function_id, args: args
              )

              Legion::Extensions::Developer::Helpers::ProjectRequest.origin_resolution(row: row, association: association)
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

          def commit_initial_assignment(project_ref:, request_ref:, task_context: nil, invocation_ref: nil, invocation_digest: nil, **)
            local_custody(task_context: task_context) do |owner_key|
              row = read_request_row(owner_key: owner_key, project_ref: project_ref, request_ref: request_ref,
                                     task_context: task_context, invocation_ref: invocation_ref, invocation_digest: invocation_digest)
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

          def initial_assignment(project_ref:, request_ref:, task_context: nil, invocation_ref: nil, invocation_digest: nil, **)
            local_custody(task_context: task_context) do |owner_key|
              row = read_request_row(owner_key: owner_key, project_ref: project_ref, request_ref: request_ref,
                                     task_context: task_context, invocation_ref: invocation_ref, invocation_digest: invocation_digest)
              declaration, operation = Legion::Extensions::Developer::Helpers::ProjectRequest.initial_assignment_declaration(request: row[:request])
              material = Legion::Data::Model::Local::Developer::Material.read_record(
                owner_key: owner_key, request_id: row[:id], scope_ref: row[:scope_ref], reference: operation[:input_ref], role: 'assignment'
              )
              reject!(reason: :initial_assignment_unavailable) unless material[:byte_length] <= declaration[:max_bytes]
              Legion::Extensions::Developer::Helpers::ProjectRequest.initial_assignment_from(row: row, material: material)
            end
          end

          def admission_receipt(project_ref:, request_ref:, task_context: nil, invocation_ref: nil, invocation_digest: nil, **)
            local_custody(task_context: task_context) do |owner_key|
              row = read_request_row(owner_key: owner_key, project_ref: project_ref, request_ref: request_ref,
                                     task_context: task_context, invocation_ref: invocation_ref, invocation_digest: invocation_digest)
              declaration, = Legion::Extensions::Developer::Helpers::ProjectRequest.initial_assignment_declaration(request: row[:request])
              assignment = initial_assignment_receipt(row: row, owner_key: owner_key, declaration: declaration)
              materials = declared_material_receipts(row: row, owner_key: owner_key)
              {
                success: true,
                receipt: {
                  schema:                 1,
                  request:                receipt_request(row: row),
                  initial_assignment:     assignment,
                  materials:              materials,
                  technical_need:         technical_need_receipt(request: row[:request], materials: materials),
                  verification_materials: verification_material_receipts(row: row, owner_key: owner_key),
                  result_assignments:     result_assignment_receipts(row: row, owner_key: owner_key)
                }.compact
              }
            end
          end

          def resolve_assignment(scope_ref:, operation_id:, input_ref:, input_digest:, action:, task_context:, **)
            local_custody(task_context: task_context) do |owner_key|
              row, operation = local_operation_record(owner_key: owner_key, scope_ref: scope_ref, operation_id: operation_id)
              context = operation_context(task_context: task_context)
              valid = operation[:action] == action && operation[:input_ref] == input_ref &&
                      context[:function_id] == operation.dig(:destination, :function_id) && context[:task_id].is_a?(Integer) &&
                      context[:task_id].positive?
              reject!(reason: :invalid_manifest) unless valid
              material = Legion::Data::Model::Local::Developer::Material.read_record(
                owner_key: owner_key, request_id: row[:id], scope_ref: row[:scope_ref], reference: input_ref, digest: input_digest, role: 'assignment'
              )
              assignment = json_load(material[:material])
              Legion::Extensions::Developer::Helpers::ProjectRequest.validate_assignment(
                value: assignment, row: row, operation_id: operation_id, operation: operation
              )
              validate_local_predecessor(row: row, owner_key: owner_key, assignment: assignment) if assignment[:predecessor_effect_ref] ||
                                                                                                    assignment[:predecessor_effect_digest]

              { success: true, assignment: assignment, assignment_ref: input_ref, assignment_digest: input_digest }
            end
          end

          def read_material(scope_ref:, operation_id:, reference:, digest:, role:, task_context:, **options)
            invocation_ref = options[:invocation_ref]
            invocation_digest = options[:invocation_digest]
            local_custody(task_context: task_context) do |owner_key|
              reject!(reason: :archive_material_digest_required) if (invocation_ref || invocation_digest) && digest.nil?
              row, operation = local_operation_record(owner_key: owner_key, scope_ref: scope_ref, operation_id: operation_id,
                                                      task_context: task_context, invocation_ref: invocation_ref, invocation_digest: invocation_digest)
              references = [operation[:input_ref], *operation.fetch(:materials, []), *operation.fetch(:outputs, {}).values.map { |slot| slot[:reference] }]
              reject!(reason: :invalid_manifest) unless references.include?(reference)
              material = Legion::Data::Model::Local::Developer::Material.read_record(
                owner_key: owner_key, request_id: row[:id], scope_ref: row[:scope_ref], reference: reference, digest: digest, role: role
              )
              { success: true, material: material[:material], reference: material[:reference], digest: material[:digest],
byte_length: material[:byte_length] }.merge(initial_material_source(row: row, reference: reference, role: role,
                                                                    material_digest: material[:digest], byte_length: material[:byte_length]))
            end
          end

          def effect(scope_ref:, operation_id:, task_context:, invocation_ref: nil, invocation_digest: nil, **)
            local_custody(task_context: task_context) do |owner_key|
              row, = local_operation_record(owner_key: owner_key, scope_ref: scope_ref, operation_id: operation_id,
                                            task_context: task_context, invocation_ref: invocation_ref, invocation_digest: invocation_digest)
              record = Legion::Data::Model::Local::Developer::Effect.read_record(
                owner_key: owner_key, request_id: row[:id], scope_ref: row[:scope_ref], operation_id: operation_id
              )
              record || { success: true, state: :absent, receipt: nil }
            end
          end

          def commit_effect(scope_ref:, operation_id:, input_digest:, expected_state:, state:, payload:, task_context:, **comparison)
            local_custody(task_context: task_context) do |owner_key|
              row, operation = local_operation_record(owner_key: owner_key, scope_ref: scope_ref, operation_id: operation_id)
              assignment = resolve_assignment(
                scope_ref: scope_ref, operation_id: operation_id, input_ref: operation[:input_ref], input_digest: input_digest,
                action: operation[:action], task_context: task_context
              )
              reject!(reason: assignment[:reason]) unless assignment[:success]
              reject!(reason: :effect_conflict) unless valid_local_effect_payload?(payload: payload, row: row, operation: operation,
                                                                                   input_digest: input_digest, task_context: task_context)

              Legion::Data::Model::Local::Developer::Effect.commit_record(
                owner_key: owner_key, request: row, scope_ref: row[:scope_ref], operation_id: operation_id,
                effect: { reference: operation[:effect_receipt_ref], input_digest: input_digest, expected_state: expected_state, state: state,
                          payload: payload }, expected_generation: comparison[:expected_generation],
                expected_receipt_digest: comparison[:expected_receipt_digest]
              )
            end
          end

          def commit_material(scope_ref:, operation_id:, role:, bytes:, expected_absence:, task_context:, **)
            local_custody(task_context: task_context) do |owner_key|
              row, operation = local_operation_record(owner_key: owner_key, scope_ref: scope_ref, operation_id: operation_id)
              assignment = resolve_assignment(
                scope_ref: scope_ref, operation_id: operation_id, input_ref: operation[:input_ref],
                input_digest: assignment_digest(row: row, owner_key: owner_key, operation: operation), action: operation[:action], task_context: task_context
              )
              reject!(reason: assignment[:reason]) unless assignment[:success]
              slots = operation.fetch(:outputs).values.select { |slot| slot[:role] == role }
              reject!(reason: :invalid_manifest) unless expected_absence == true && slots.size == 1 && bytes.is_a?(String)
              slot = slots.first
              reject!(reason: :invalid_manifest) unless bytes.bytesize <= [slot[:max_bytes], custody_settings[:max_material_bytes]].min
              if role == 'assignment'
                validate_local_successor_assignment(
                  row: row, owner_key: owner_key, operation: operation, operation_id: operation_id, slot: slot, bytes: bytes
                )
              end
              material = Legion::Data::Model::Local::Developer::Material.commit_record(
                owner_key: owner_key, invocation_ref: row[:id], invocation_digest: row[:request_digest], reference: slot[:reference], role: role, bytes: bytes
              )
              { success: true, reference: material[:reference], digest: material[:digest], byte_length: material[:byte_length] }
            end
          end

          def commit_verification_report(scope_ref:, operation_id:, input_ref:, input_digest:, producer_result:, task_context:, **)
            local_custody(task_context: task_context) do |owner_key|
              local_operation_record(owner_key: owner_key, scope_ref: scope_ref, operation_id: operation_id)
              assignment = resolve_assignment(
                scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest,
                action: 'verify', task_context: task_context
              )
              reject!(reason: assignment[:reason]) unless assignment[:success]
              accepted = Legion::Extensions::Developer::Helpers::VerificationHandoff.producer_result(
                result: producer_result, declaration: assignment[:assignment][:verification_expected]
              )
              reject!(reason: accepted[:reason]) unless accepted[:success]
              committed = commit_material(
                scope_ref: scope_ref, operation_id: operation_id, role: 'project_verification', bytes: accepted[:report_bytes],
                expected_absence: true, task_context: task_context
              )
              reject!(reason: committed[:reason]) unless committed[:success]

              committed.merge(report_digest: accepted[:report_digest], verification_expected: accepted[:verification_expected])
            end
          end

          def commit_verification_successor(scope_ref:, operation_id:, input_ref:, input_digest:, verification:, task_context:, **)
            local_custody(task_context: task_context) do |owner_key|
              row, = local_operation_record(owner_key: owner_key, scope_ref: scope_ref, operation_id: operation_id)
              assignment = resolve_assignment(
                scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest,
                action: 'verify', task_context: task_context
              )
              reject!(reason: assignment[:reason]) unless assignment[:success]
              prior = effect(scope_ref: scope_ref, operation_id: operation_id, task_context: task_context)
              reject!(reason: prior[:reason]) unless prior[:success]
              reject!(reason: :effect_state_unavailable) unless prior[:state] == :completed && prior[:receipt]
              prepared = Legion::Extensions::Developer::Helpers::VerificationHandoff.successor_assignment(
                request: row[:request], request_digest: row[:request_digest], verification_operation_id: operation_id,
                verification: verification.slice(:ref, :digest, :expected),
                predecessor: { ref: prior[:receipt][:reference], digest: prior[:receipt][:digest] }
              )
              reject!(reason: prepared[:reason]) unless prepared[:success]
              committed = commit_material(
                scope_ref: scope_ref, operation_id: operation_id, role: 'assignment', bytes: prepared[:bytes],
                expected_absence: true, task_context: task_context
              )
              reject!(reason: committed[:reason]) unless committed[:success]

              committed.slice(:reference, :digest).merge(
                success: true, scope_ref: scope_ref, operation_id: assignment[:assignment][:next_stage],
                input_ref: committed[:reference], input_digest: committed[:digest]
              )
            end
          end

          def local_custody(task_context: nil, **)
            reject!(reason: :local_custody_unavailable) unless custody_settings[:local_enabled] == true
            reject!(reason: :local_custody_unavailable) unless local_data_connected?
            load_local_models
            reject!(reason: :local_custody_unavailable) unless Legion::Data::Model::Local::Developer::Request.available?

            context = operation_context(task_context: task_context)
            reject!(reason: :local_fleet_handoff_forbidden) unless local_execution_context?(context: context)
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

          def local_execution_context?(context:, **)
            no_fleet_handoff?(context: context) || bound_local_operation?(context: context)
          end

          def valid_bound_local_binding?(binding:, context:, **)
            required_identifiers = %i[chain_name scope_kind scope_ref request_kind]
            required_digests = %i[graph_revision invocation_digest request_digest]
            binding[:chain_id].is_a?(Integer) && binding[:chain_id].positive? && binding[:chain_id] == context[:chain_id] &&
              binding[:root_function_id].is_a?(Integer) && binding[:root_function_id].positive? &&
              binding[:invocation_ref].is_a?(Integer) && binding[:invocation_ref].positive? &&
              binding[:request_revision].is_a?(Integer) && binding[:request_revision].positive? &&
              required_identifiers.all? { |key| valid_identifier?(value: binding[key]) } &&
              required_digests.all? { |key| digest?(value: binding[key]) }
          end

          def valid_local_lineage?(context:, **)
            lineage = context.values_at(:parent_id, :master_id, :relationship_id)
            lineage.all?(&:nil?) || lineage.all? { |value| value.is_a?(Integer) && value.positive? }
          end

          def owner_key(owner:, **)
            Digest::SHA256.hexdigest(
              bytes(value: { schema: 1, context: LOCAL_OWNER_CONTEXT, principal_id: owner[:principal_id],
                             principal_type: owner[:principal_type].to_s, principal_source: owner[:principal_source] })
            )
          end

          def initial_assignment_receipt(row:, owner_key:, declaration:, **)
            operation = row[:request].fetch(:operations).fetch(declaration[:operation_id].to_sym)
            material = Legion::Data::Model::Local::Developer::Material.read_record(
              owner_key: owner_key, request_id: row[:id], scope_ref: row[:scope_ref], reference: operation[:input_ref], role: 'assignment'
            )
            assignment = Legion::Extensions::Developer::Helpers::ProjectRequest.initial_assignment_from(row: row, material: material)
            {
              material_id: material[:id], reference: material[:reference], digest: material[:digest], byte_length: material[:byte_length],
              operation_id: assignment[:operation_id], input_ref: assignment[:input_ref], input_digest: assignment[:input_digest],
              destination: operation[:destination], destination_resolution: operation[:destination_resolution]
            }
          end

          def declared_material_receipts(row:, owner_key:, **)
            row[:request].fetch(:materials, []).map do |declaration|
              material = Legion::Data::Model::Local::Developer::Material.read_record(
                owner_key: owner_key, request_id: row[:id], scope_ref: row[:scope_ref], reference: declaration[:reference],
                digest: declaration[:sha256], role: declaration[:role]
              )
              reject!(reason: :digest_mismatch) unless material[:byte_length] == declaration[:byte_length]

              material.slice(:id, :reference, :role, :digest, :byte_length)
            end
          end

          def technical_need_receipt(request:, materials:, **)
            declarations = request.fetch(:materials, []).select { |item| item[:role] == 'technical_need' }
            return if declarations.empty?

            {
              declarations: declarations.map do |declaration|
                material = materials.find { |item| item[:reference] == declaration[:reference] }
                operation_ids = request.fetch(:operations).filter_map do |operation_id, operation|
                  next unless operation.is_a?(Hash)

                  references = [operation[:input_ref], *operation.fetch(:materials, []), *operation.fetch(:outputs, {}).values.map { |slot| slot[:reference] }]
                  operation_id.to_s if references.include?(declaration[:reference])
                end
                reject!(reason: :invalid_manifest) unless material && operation_ids.any?

                material.merge(operation_ids: operation_ids)
              end
            }
          end

          def receipt_request(row:, **)
            row.slice(:id, :project_ref, :request_ref, :revision, :request_digest, :scope_ref)
          end

          def result_assignment_receipts(row:, owner_key:, **)
            row[:request].fetch(:operations).flat_map do |_operation_id, operation|
              next [] unless operation.is_a?(Hash)

              operation.fetch(:outputs, {}).values.filter_map do |slot|
                next unless slot[:role] == 'assignment'

                material = Legion::Data::Model::Local::Developer::Material.optional_record(
                  owner_key: owner_key, request_id: row[:id], scope_ref: row[:scope_ref], reference: slot[:reference], role: 'assignment'
                )
                material && result_assignment_receipt(row: row, material: material)
              end
            end
          end

          def result_assignment_receipt(row:, material:, **)
            assignment = json_load(material[:material])
            operation = row[:request].fetch(:operations)[assignment[:operation_id]&.to_sym]
            reject!(reason: :invalid_manifest) unless operation.is_a?(Hash) && operation[:input_ref] == material[:reference]
            Legion::Extensions::Developer::Helpers::ProjectRequest.validate_assignment(
              value: assignment, row: row, operation_id: assignment[:operation_id], operation: operation
            )
            material.slice(:id, :reference, :digest, :byte_length).merge(
              scope_ref: assignment[:scope_ref], operation_id: assignment[:operation_id], input_ref: material[:reference],
              input_digest: material[:digest]
            ).merge(
              assignment.slice(
                :candidate_ref, :candidate_digest, :predecessor_effect_ref, :predecessor_effect_digest,
                :verification_ref, :verification_digest
              )
            )
          end

          def verification_material_receipts(row:, owner_key:, **)
            row[:request].fetch(:operations).flat_map do |operation_id, operation|
              next [] unless operation.is_a?(Hash)

              operation.fetch(:outputs, {}).values.filter_map do |slot|
                next unless slot[:role] == 'project_verification'

                material = Legion::Data::Model::Local::Developer::Material.optional_record(
                  owner_key: owner_key, request_id: row[:id], scope_ref: row[:scope_ref], reference: slot[:reference], role: 'project_verification'
                )
                material&.slice(:id, :reference, :digest, :byte_length)&.merge(operation_id: operation_id.to_s)
              end
            end
          end

          def read_request_row(owner_key:, project_ref: nil, request_ref: nil, scope_ref: nil, task_context: nil,
                               invocation_ref: nil, invocation_digest: nil, **)
            if invocation_ref || invocation_digest
              Legion::Extensions::Developer::Helpers::ProjectRequest.origin_references(
                origin: { invocation_ref: invocation_ref, invocation_digest: invocation_digest }
              )
              row = Legion::Data::Model::Local::Developer::Request.reopen(owner_key: owner_key, invocation_ref: invocation_ref,
                                                                          invocation_digest: invocation_digest)
              expected = { project_ref: project_ref, request_ref: request_ref, scope_ref: scope_ref }.compact
              reject!(reason: :origin_conflict) unless expected.all? { |key, value| row[key] == value }
              row
            else
              Legion::Data::Model::Local::Developer::Request.resolve_record(owner_key: owner_key, project_ref: project_ref, request_ref: request_ref,
                                                                            scope_ref: scope_ref, task_context: task_context)
            end
          end

          def local_operation_record(owner_key:, scope_ref:, operation_id:, task_context: nil, invocation_ref: nil, invocation_digest: nil, **)
            identifier(value: scope_ref)
            identifier(value: operation_id)
            row = read_request_row(owner_key: owner_key, scope_ref: scope_ref, task_context: task_context,
                                   invocation_ref: invocation_ref, invocation_digest: invocation_digest)
            operation = row[:request].fetch(:operations)[operation_id.to_sym]
            reject!(reason: :invalid_manifest) unless operation.is_a?(Hash)

            [row, operation]
          end

          def assignment_digest(row:, owner_key:, operation:, **)
            material = Legion::Data::Model::Local::Developer::Material.read_record(
              owner_key: owner_key, request_id: row[:id], scope_ref: row[:scope_ref], reference: operation[:input_ref], role: 'assignment'
            )
            material[:digest]
          end

          def validate_local_predecessor(row:, owner_key:, assignment:, **)
            reference = assignment[:predecessor_effect_ref]
            digest = assignment[:predecessor_effect_digest]
            reject!(reason: :effect_conflict) unless valid_identifier?(value: reference) && digest?(value: digest)
            record = Legion::Data::Model::Local::Developer::Effect.read_record(
              owner_key: owner_key, request_id: row[:id], scope_ref: row[:scope_ref], reference: reference
            )
            receipt = record&.dig(:receipt)
            valid = record && %i[completed refused].include?(record[:state]) && receipt && receipt[:digest] == digest
            reject!(reason: :effect_conflict) unless valid
          end

          def validate_local_successor_assignment(row:, owner_key:, operation:, operation_id:, slot:, bytes:, **)
            assignment = json_load(bytes)
            next_operation = row[:request].fetch(:operations)[assignment[:operation_id]&.to_sym]
            valid = next_operation.is_a?(Hash) && assignment[:operation_id] != operation_id && next_operation[:input_ref] == slot[:reference]
            reject!(reason: :invalid_manifest) unless valid
            Legion::Extensions::Developer::Helpers::ProjectRequest.validate_assignment(
              value: assignment, row: row, operation_id: assignment[:operation_id], operation: next_operation
            )
            validate_local_predecessor(row: row, owner_key: owner_key, assignment: assignment)
            receipt = Legion::Data::Model::Local::Developer::Effect.read_record(
              owner_key: owner_key, request_id: row[:id], scope_ref: row[:scope_ref], operation_id: operation_id
            )&.dig(:receipt)
            observed = receipt&.dig(:payload, :observed_result)
            expected = successor_material_projection(operation: operation, observed: observed)
            actual = assignment.slice(*expected.keys)
            reject!(reason: :effect_conflict) unless actual == expected
          end

          def successor_material_projection(operation:, observed:, **)
            keys = case operation[:action]
                   when 'construct' then %i[candidate_ref candidate_digest]
                   when 'verify' then %i[verification_ref verification_digest]
                   when 'measure' then %i[measurement_ref measurement_digest]
                   when 'grade' then %i[assessment_ref assessment_digest]
                   when 'freeze_checks' then %i[evaluator_ref evaluator_digest]
                   when 'observe' then %i[observation_ref observation_digest]
                   else reject!(reason: :invalid_manifest)
                   end
            reject!(reason: :effect_conflict) unless observed.is_a?(Hash)
            material = observed.slice(:reference, :digest)
            valid = material.keys.sort == %i[digest reference] && material[:reference].is_a?(String) && digest?(value: material[:digest])
            reject!(reason: :effect_conflict) unless valid

            return { observation_refs: [{ reference: material[:reference], digest: material[:digest] }] } if operation[:action] == 'observe'

            material.transform_keys do |key|
              key == :reference ? keys.first : keys.last
            end
          end

          def valid_local_effect_payload?(payload:, row:, operation:, input_digest:, task_context:, **)
            return false unless payload.is_a?(Hash) && payload.keys.sort == %i[action destination effect input observed_result request schema] &&
                                payload[:schema] == 1 && payload[:action] == operation[:action] && payload[:destination] == operation[:destination] &&
                                payload[:observed_result].is_a?(Hash)

            request = payload[:request]
            expected_request = {
              project_ref: row[:project_ref], request_ref: row[:request_ref], request_revision: row[:revision],
              request_digest: row[:request_digest], scope_ref: row[:scope_ref]
            }
            return false unless request == expected_request

            input = payload[:input]
            return false unless input == { reference: operation[:input_ref], digest: input_digest }

            effect = payload[:effect]
            context = operation_context(task_context: task_context)
            effect.is_a?(Hash) && effect.keys.sort == %i[identity kind task_id] && valid_identifier?(value: effect[:kind]) &&
              (effect[:identity].nil? || valid_identifier?(value: effect[:identity])) && effect[:task_id] == context[:task_id]
          end

          def valid_identifier?(value:, **)
            value.is_a?(String) && value.valid_encoding? && value.bytesize.between?(1, 255) && !value.include?("\0")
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
