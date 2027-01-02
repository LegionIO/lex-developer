# frozen_string_literal: true

require 'legion/extensions/developer/helpers/project_schema'
require 'legion/extensions/developer/helpers/verification_handoff'
require 'legion/tenant_context'

module Legion
  module Extensions
    module Developer
      module Helpers
        module ProjectRequest
          include Legion::Extensions::Helpers::Lex
          include Legion::Extensions::Developer::Helpers::ProjectSchema
          extend self

          ORIGIN_SCHEMA = 1
          REQUEST_KIND_CHAINS = {
            construct:   'developer.construct.v1',
            consume:     'developer.consume.v1',
            consequence: 'developer.consequence.v1'
          }.freeze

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
              materials = validated_initial_materials(declarations: declarations, materials: initial_materials)
              Legion::Extensions::Developer::Helpers::VerificationHandoff.validate_request(request: request, materials: materials)
              row = Legion::Extensions::Developer::Data::Model::DeveloperRequest.record(
                project_ref: project_ref, request_ref: request_ref, revision: revision, request: request,
                expected_revision: expected_revision, task_context: task_context
              ).snapshot
              materials.each do |material|
                Legion::Extensions::Developer::Data::Model::DeveloperMaterial.commit_record(
                  invocation_ref: row[:id], invocation_digest: row[:request_digest],
                  reference: material[:reference], role: material[:role],
                  bytes: material[:bytes],
                  task_context: task_context
                )
              end
              log.info "Developer custody request recorded revision=#{revision} materials=#{materials.size}"
              request_projection(row: row).merge(invocation_ref: row[:id], invocation_digest: row[:request_digest]).except(:request)
            end
          end

          def resolve_request(project_ref:, request_ref:, task_context: nil, invocation_ref: nil, invocation_digest: nil, **)
            custody(task_context: task_context) do
              identifier(value: project_ref)
              identifier(value: request_ref)
              row = read_request_row(project_ref: project_ref, request_ref: request_ref,
                                     task_context: task_context, invocation_ref: invocation_ref, invocation_digest: invocation_digest)
              request_projection(row: row)
            end
          end

          # The owner freezes this exact association after it has recorded the
          # immutable request and obtained the active graph commitment. It is
          # intentionally not an API task argument or a later graph lookup.
          def freeze_origin(invocation_ref:, invocation_digest:, function_id:, args:, idempotency_key:, entry_binding:, task_context: nil, **)
            custody(task_context: task_context) do
              row = Legion::Extensions::Developer::Data::Model::DeveloperRequest.reopen(
                invocation_ref: invocation_ref, invocation_digest: invocation_digest, task_context: task_context
              )
              association = origin_association_document(
                row: row, function_id: function_id, args: args, idempotency_key: idempotency_key, entry_binding: entry_binding
              )
              stored = Legion::Extensions::Developer::Data::Model::DeveloperRequest.freeze_invocation_association(
                invocation_ref: invocation_ref, invocation_digest: invocation_digest, association: association, task_context: task_context
              )
              origin_receipt(row: stored, association: association)
            end
          end

          # Host invokes this before it derives any chain or graph commitment.
          # The owner returns immutable request facts and its stable key only;
          # Host alone maps request_kind to the active declared workflow.
          def saved_origin(project_ref:, request_ref:, task_context: nil, invocation_ref: nil, invocation_digest: nil, **)
            custody(task_context: task_context) do
              row = read_request_row(project_ref: project_ref, request_ref: request_ref,
                                     task_context: task_context, invocation_ref: invocation_ref, invocation_digest: invocation_digest)
              association = Legion::Extensions::Developer::Data::Model::DeveloperRequest.invocation_association(row: row)
              if association
                association = validated_origin_association(
                  row: row, association: association, function_id: association[:function_id],
                  args: { project_ref: project_ref, request_ref: request_ref }
                )
              end
              { success: true, invocation_ref: row[:id], invocation_digest: row[:request_digest], association: association }
            end
          end

          def prepare_origin(function_id:, args:, origin:, task_context: nil, **)
            if local_origin_context?(task_context: task_context)
              return local_origin_preparation(function_id: function_id, args: args, origin: origin,
                                              task_context: task_context)
            end

            context = task_context || { tenant_id: Legion::TenantContext.current }
            custody(task_context: context) do
              invocation_ref, invocation_digest = origin_references(origin: origin)
              row = Legion::Extensions::Developer::Data::Model::DeveloperRequest.reopen(
                invocation_ref: invocation_ref, invocation_digest: invocation_digest, task_context: context
              )
              origin_preparation(row: row, function_id: function_id, args: args)
            end
          end

          # Host calls this fixed owner resolver only from its owner admission
          # boundary. It reopens the original immutable row and returns the
          # saved commitments; it never selects a current revision or graph.
          def resolve_origin(function_id:, args:, origin:, task_context: nil, **)
            if local_origin_context?(task_context: task_context)
              return local_origin_resolution(function_id: function_id, args: args, origin: origin,
                                             task_context: task_context)
            end

            context = task_context || { tenant_id: Legion::TenantContext.current }
            custody(task_context: context) do
              invocation_ref, invocation_digest = origin_references(origin: origin)
              row = Legion::Extensions::Developer::Data::Model::DeveloperRequest.reopen(
                invocation_ref: invocation_ref, invocation_digest: invocation_digest, task_context: context
              )
              association = Legion::Extensions::Developer::Data::Model::DeveloperRequest.invocation_association(row: row)
              reject!(reason: :origin_unavailable) unless association
              association = validated_origin_association(row: row, association: association, function_id: function_id, args: args)

              origin_resolution(row: row, association: association)
            end
          end

          # A Requests root has no predecessor effect. Its first stage is
          # committed only after the immutable request digest exists, using an
          # explicit request declaration rather than a caller target.
          def declared_initial_assignment(project_ref:, request_ref:, request:, task_context: nil, **)
            custody(task_context: task_context) do
              identifier(value: project_ref)
              identifier(value: request_ref)
              revision = request.is_a?(Hash) ? request[:request_revision] : nil
              request_revision(value: revision, expected: nil)
              self.request(value: request, project_ref: project_ref, request_ref: request_ref, revision: revision,
                           max_entries: settings[:custody][:max_manifest_entries])
              reject! if request.key?(:tenant_id) && request[:tenant_id] != tenant(task_context: task_context)
              initial_assignment_declaration(request: request)
              { success: true }
            end
          end

          def commit_initial_assignment(project_ref:, request_ref:, task_context: nil, invocation_ref: nil, invocation_digest: nil, **)
            custody(task_context: task_context) do
              identifier(value: project_ref)
              identifier(value: request_ref)
              row = read_request_row(project_ref: project_ref, request_ref: request_ref,
                                     task_context: task_context, invocation_ref: invocation_ref, invocation_digest: invocation_digest)
              declaration, operation = initial_assignment_declaration(request: row[:request])
              assignment = initial_assignment_document(row: row, operation_id: declaration[:operation_id], operation: operation)
              bytes = self.bytes(value: assignment)
              reject!(reason: :initial_assignment_unavailable) unless bytes.bytesize <= [declaration[:max_bytes], settings[:custody][:max_material_bytes]].min
              committed = Legion::Extensions::Developer::Data::Model::DeveloperMaterial.commit_record(
                invocation_ref: row[:id], invocation_digest: row[:request_digest], reference: operation[:input_ref], role: 'assignment',
                bytes: bytes, task_context: task_context
              )
              reject!(reason: :digest_mismatch) unless committed[:reference] == operation[:input_ref] && committed[:digest] == digest(bytes: bytes)
              initial_assignment_from(row: row, material: committed)
            end
          end

          def initial_assignment(project_ref:, request_ref:, task_context: nil, invocation_ref: nil, invocation_digest: nil, **)
            custody(task_context: task_context) do
              identifier(value: project_ref)
              identifier(value: request_ref)
              row = read_request_row(project_ref: project_ref, request_ref: request_ref,
                                     task_context: task_context, invocation_ref: invocation_ref, invocation_digest: invocation_digest)
              declaration, operation = initial_assignment_declaration(request: row[:request])
              material = material_record(row: row, reference: operation[:input_ref], digest: nil, role: 'assignment', task_context: task_context)
              reject!(reason: :initial_assignment_unavailable) unless material[:byte_length] <= declaration[:max_bytes]
              initial_assignment_from(row: row, material: material)
            end
          end

          def resolve_assignment(scope_ref:, operation_id:, input_ref:, input_digest:, action:, task_context:, **)
            custody(task_context: task_context) do
              row, operation = operation_record(scope_ref: scope_ref, operation_id: operation_id, task_context: task_context)
              context = operation_context(task_context: task_context)
              unless operation[:action] == action && operation[:input_ref] == input_ref && context[:function_id] == operation.dig(:destination, :function_id)
                reject!(reason: :invalid_manifest)
              end
              material = material_record(row: row, reference: input_ref, digest: input_digest, role: 'assignment', task_context: task_context)
              assignment = json_load(material[:material])
              validate_assignment(value: assignment, row: row, operation_id: operation_id, operation: operation)
              if assignment[:predecessor_effect_ref]
                predecessor = Legion::Extensions::Developer::Data::Model::DeveloperEffect.read_record(
                  request_id: row[:id], scope_ref: scope_ref, reference: assignment[:predecessor_effect_ref], task_context: task_context
                )
                receipt = predecessor&.dig(:receipt)
                unless predecessor && %i[completed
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

          def read_material(scope_ref:, operation_id:, reference:, digest:, role:, task_context:, **options)
            invocation_ref = options[:invocation_ref]
            invocation_digest = options[:invocation_digest]
            custody(task_context: task_context) do
              reject!(reason: :archive_material_digest_required) if (invocation_ref || invocation_digest) && digest.nil?
              row, operation = operation_record(scope_ref: scope_ref, operation_id: operation_id, task_context: task_context,
                                                invocation_ref: invocation_ref, invocation_digest: invocation_digest)
              references = [operation[:input_ref], *operation.fetch(:materials, []), *operation[:outputs].values.map { |output| output[:reference] }]
              reject!(reason: :invalid_manifest) unless references.include?(reference)
              reject!(reason: :digest_mismatch) unless digest.nil? || digest?(value: digest)
              if digest.nil?
                slot = material_recovery_slot(row: row, operation: operation, operation_id: operation_id,
                                              reference: reference, role: role, task_context: task_context)
              end
              material = material_record(row: row, reference: reference, digest: digest, role: role, task_context: task_context)
              source = initial_material_source(row: row, reference: reference, role: role,
                                               material_digest: material[:digest], byte_length: material[:byte_length])
              return { success: true, material: material[:material], reference: reference, digest: digest }.merge(source) unless digest.nil?

              reject!(reason: :invalid_manifest) unless material[:byte_length] <= slot[:max_bytes]
              { success: true, material: material[:material], reference: material[:reference], digest: material[:digest],
                byte_length: material[:byte_length] }.merge(source)
            end
          end

          def effect(scope_ref:, operation_id:, task_context:, invocation_ref: nil, invocation_digest: nil, **)
            custody(task_context: task_context) do
              row, = operation_record(scope_ref: scope_ref, operation_id: operation_id, task_context: task_context,
                                      invocation_ref: invocation_ref, invocation_digest: invocation_digest)
              record = Legion::Extensions::Developer::Data::Model::DeveloperEffect.read_record(request_id: row[:id], scope_ref: scope_ref,
                                                                                               operation_id: operation_id, task_context: task_context)
              effect_projection(record: record)
            end
          end

          def commit_effect(scope_ref:, operation_id:, input_digest:, expected_state:, state:, payload:, task_context:,
                            **comparison)
            custody(task_context: task_context) do
              reject! unless bytes(value: payload).bytesize <= settings[:custody][:max_material_bytes]
              row, operation = operation_record(scope_ref: scope_ref, operation_id: operation_id, task_context: task_context)
              verify_current_assignment(row: row, operation: operation, operation_id: operation_id, input_digest: input_digest, task_context: task_context)
              record = Legion::Extensions::Developer::Data::Model::DeveloperEffect.commit_record(scope_ref: scope_ref, operation_id: operation_id,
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
              validate_successor(row: row, slot: slot, bytes: bytes, operation_id: operation_id, task_context: task_context) if role == 'assignment'
              material = Legion::Extensions::Developer::Data::Model::DeveloperMaterial.commit_record(
                invocation_ref: row[:id], invocation_digest: row[:request_digest],
                reference: slot[:reference], role: role, bytes: bytes,
                task_context: task_context
              )
              { success: true, reference: material[:reference], digest: material[:digest], byte_length: material[:byte_length] }
            end
          end

          def commit_verification_report(scope_ref:, operation_id:, input_ref:, input_digest:, producer_result:, task_context:, **)
            custody(task_context: task_context) do
              operation_record(scope_ref: scope_ref, operation_id: operation_id, task_context: task_context)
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
            custody(task_context: task_context) do
              row, = operation_record(scope_ref: scope_ref, operation_id: operation_id, task_context: task_context)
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

          def validated_initial_materials(declarations:, materials:, **)
            declarations.map do |declaration|
              reject! unless declaration.is_a?(Hash)
              item = materials.find { |material| material.is_a?(Hash) && material[:reference] == declaration[:reference] }
              identifier(value: declaration[:reference])
              identifier(value: declaration[:role])
              unless item && item[:role] == declaration[:role] && item[:bytes].is_a?(String) && item[:bytes].bytesize == declaration[:byte_length] &&
                     digest(bytes: item[:bytes]) == declaration[:sha256] && item[:bytes].bytesize <= settings[:custody][:max_material_bytes]
                reject!(reason: :digest_mismatch)
              end
              item.slice(:reference, :role, :bytes)
            end
          end

          def initial_assignment_from(row:, material:, **)
            assignment = json_load(material[:material])
            operation_id = assignment.is_a?(Hash) ? assignment[:operation_id] : nil
            operation = row[:request].fetch(:operations)[operation_id&.to_sym]
            reject!(reason: :initial_assignment_unavailable) unless operation.is_a?(Hash) && operation[:input_ref] == material[:reference]

            validate_assignment(value: assignment, row: row, operation_id: operation_id, operation: operation)
            reject!(reason: :initial_assignment_unavailable) if assignment.key?(:predecessor_effect_ref) || assignment.key?(:predecessor_effect_digest)
            reject!(reason: :digest_mismatch) unless bytes(value: assignment).b == material[:material].b
            result = {
              success: true, scope_ref: row[:scope_ref], operation_id: operation_id, input_ref: material[:reference],
              input_digest: material[:digest], action: operation[:action], destination: operation[:destination]
            }
            result[:construction_policy] = assignment[:construction_policy] if assignment.key?(:construction_policy)
            result
          end

          def initial_assignment_declaration(request:, **)
            declaration = request[:initial_assignment]
            reject!(reason: :initial_assignment_unavailable) unless declaration.is_a?(Hash)
            Legion::Extensions::Developer::Helpers::ProjectSchema.initial_assignment(value: declaration, operations: request[:operations])
            operation = request.fetch(:operations)[declaration[:operation_id].to_sym]
            [declaration, operation]
          end

          def initial_assignment_document(row:, operation_id:, operation:, **)
            operation.except(:input_ref, :materials).merge(
              schema: 1, project_ref: row[:project_ref], request_ref: row[:request_ref], request_revision: row[:revision],
              request_digest: row[:request_digest], scope_ref: row[:scope_ref], operation_id: operation_id, action: operation[:action],
              destination: operation[:destination], output_scope: row[:scope_ref], outputs: operation[:outputs],
              effect_receipt_ref: operation[:effect_receipt_ref]
            ).tap do |assignment|
              assignment[:construction_policy] = row[:request][:construction_policy] if row[:request][:request_kind] == 'construct'
            end
          end

          def validate_successor(row:, slot:, bytes:, operation_id:, task_context:, **)
            assignment = json_load(bytes)
            schema(value: assignment)
            next_operation = row[:request].fetch(:operations)[assignment[:operation_id]&.to_sym]
            reject! unless next_operation && next_operation[:input_ref] == slot[:reference] && assignment[:operation_id] != operation_id
            validate_assignment(value: assignment, row: row, operation_id: assignment[:operation_id], operation: next_operation)
            predecessor = Legion::Extensions::Developer::Data::Model::DeveloperEffect.read_record(
              request_id: row[:id], scope_ref: row[:scope_ref], operation_id: operation_id, task_context: task_context
            )
            receipt = predecessor&.dig(:receipt)
            unless predecessor && %i[completed
                                     refused].include?(predecessor[:state]) && receipt && assignment[:predecessor_effect_ref] == receipt[:reference] &&
                   assignment[:predecessor_effect_digest] == receipt[:digest]
              reject!(reason: :effect_conflict)
            end
            reject!(reason: :digest_mismatch) unless self.bytes(value: assignment).b == bytes.b
          end

          def custody(task_context:, **)
            reject!(reason: :custody_unavailable) unless settings&.dig(:custody, :enabled) == true
            tenant(task_context: task_context)
            reject!(reason: :custody_unavailable) unless Legion::Extensions::Developer::Data::Model::DeveloperRequest.available?
            log.debug 'Developer custody operation using the active named data owner'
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

          def read_request_row(project_ref: nil, request_ref: nil, scope_ref: nil, task_context: nil,
                               invocation_ref: nil, invocation_digest: nil, **)
            if invocation_ref || invocation_digest
              Legion::Extensions::Developer::Helpers::ProjectRequest.origin_references(
                origin: { invocation_ref: invocation_ref, invocation_digest: invocation_digest }
              )
              row = Legion::Extensions::Developer::Data::Model::DeveloperRequest.reopen(invocation_ref: invocation_ref, invocation_digest: invocation_digest,
                                                                                        task_context: task_context).snapshot
              expected = { project_ref: project_ref, request_ref: request_ref, scope_ref: scope_ref }.compact
              reject!(reason: :origin_conflict) unless expected.all? { |key, value| row[key] == value }
              row
            else
              Legion::Extensions::Developer::Data::Model::DeveloperRequest.resolve_record(project_ref: project_ref, request_ref: request_ref,
                                                                                          scope_ref: scope_ref, task_context: task_context)
            end
          end

          def operation_record(scope_ref:, operation_id:, task_context:, invocation_ref: nil, invocation_digest: nil, **)
            identifier(value: scope_ref)
            identifier(value: operation_id)
            row = read_request_row(scope_ref: scope_ref, task_context: task_context,
                                   invocation_ref: invocation_ref, invocation_digest: invocation_digest)
            operation = row[:request].fetch(:operations)[operation_id.to_sym]
            reject! unless operation
            [row, operation]
          end

          def material_record(row:, reference:, digest:, role:, task_context:, **)
            Legion::Extensions::Developer::Data::Model::DeveloperMaterial.read_record(request_id: row[:id], scope_ref: row[:scope_ref], reference: reference,
                                                                                      digest: digest, role: role, task_context: task_context)
          end

          def material_recovery_slot(row:, operation:, operation_id:, reference:, role:, task_context:, **)
            slots = operation.fetch(:outputs).values.select { |slot| slot[:role] == role }
            sources = [operation[:input_ref], *operation.fetch(:materials, []), *row[:request].fetch(:materials, []).map { |item| item[:reference] }]
            unless slots.size == 1 && slots.first[:reference] == reference && slots.first[:expected_absence] == true && !sources.include?(reference)
              reject!(reason: :invalid_manifest)
            end
            verify_material_intent(row: row, operation: operation, operation_id: operation_id, reference: reference, task_context: task_context)
            slots.first
          end

          def verify_material_intent(row:, operation:, operation_id:, reference:, task_context:, **)
            admission = Legion::Extensions::Developer::Data::Model::DeveloperEffect.material_admission(
              request_id: row[:id], scope_ref: row[:scope_ref], operation_id: operation_id, task_context: task_context
            )
            unless admission && %w[admitted uncertain].include?(admission[:state]) && admission[:reference] == operation[:effect_receipt_ref] &&
                   (admission[:identity].nil? || admission[:identity] == reference)
              reject!(reason: :effect_conflict)
            end
            context = operation_context(task_context: task_context)
            expected = {
              action: operation[:action], destination: operation[:destination],
              request: { tenant_id: row[:tenant_id], project_ref: row[:project_ref], request_ref: row[:request_ref],
                         request_revision: row[:revision], request_digest: row[:request_digest] },
              input: { reference: operation[:input_ref], digest: admission[:input_digest] },
              effect: { kind: 'material', task_id: context[:task_id], root_task_id: context[:master_id] || context[:task_id] }
            }
            reject!(reason: :effect_conflict) unless admission[:intent] == expected
            verify_current_assignment(row: row, operation: operation, operation_id: operation_id,
                                      input_digest: admission[:input_digest], task_context: task_context)
          end

          def verify_current_assignment(row:, operation:, operation_id:, task_context:, input_digest: nil, **)
            record = Legion::Extensions::Developer::Data::Model::DeveloperMaterial.read_record(request_id: row[:id], scope_ref: row[:scope_ref],
                                                                                               reference: operation[:input_ref], task_context: task_context)
            result = resolve_assignment(scope_ref: row[:scope_ref], operation_id: operation_id, input_ref: operation[:input_ref],
                                        input_digest: input_digest || record[:digest], action: operation[:action], task_context: task_context)
            reject!(reason: result[:reason]) unless result[:success]
          end

          def validate_assignment(value:, row:, operation_id:, operation:, **)
            schema(value: value)
            identity = operation.except(:input_ref, :materials).merge(
              project_ref: row[:project_ref], request_ref: row[:request_ref], request_revision: row[:revision], request_digest: row[:request_digest],
              scope_ref: row[:scope_ref], operation_id: operation_id, action: operation[:action], destination: operation[:destination],
              output_scope: row[:scope_ref], outputs: operation[:outputs], effect_receipt_ref: operation[:effect_receipt_ref]
            )
            request = row[:request]
            identity[:construction_policy] = request[:construction_policy] if request[:request_kind] == 'construct'
            reject! unless identity.all? { |key, item| value[key] == item }
            reject! if value.key?(:input_digest) || value.key?(:input_ref)
          end

          def request_projection(row:, **)
            { success: true, project_ref: row[:project_ref], request_ref: row[:request_ref], request_revision: row[:revision],
              request_digest: row[:request_digest], scope_ref: row[:scope_ref], request: row[:request] }
          end

          def origin_association_document(row:, function_id:, args:, idempotency_key:, entry_binding:, **)
            request = origin_request(row: row)
            request_kind = request[:request_kind]&.to_sym
            chain_name = REQUEST_KIND_CHAINS[request_kind]
            reject!(reason: :invalid_manifest) unless chain_name
            reject!(reason: :invalid_manifest) unless function_id.is_a?(Integer) && function_id.positive?
            reject!(reason: :invalid_manifest) unless origin_args?(args: args, row: row)
            identifier(value: idempotency_key)
            reject!(reason: :invalid_manifest) unless valid_origin_binding?(binding: entry_binding, row: row, function_id: function_id,
                                                                            request_kind: request_kind, chain_name: chain_name)

            { schema: ORIGIN_SCHEMA, function_id: function_id, args: args, idempotency_key: idempotency_key, entry_binding: entry_binding }
          end

          def validated_origin_association(row:, association:, function_id:, args:, **)
            reject!(reason: :origin_conflict) unless association.is_a?(Hash) && association[:schema] == ORIGIN_SCHEMA
            document = origin_association_document(
              row: row, function_id: association[:function_id], args: association[:args], idempotency_key: association[:idempotency_key],
              entry_binding: association[:entry_binding]
            )
            reject!(reason: :origin_conflict) unless bytes(value: document).b == bytes(value: association).b
            reject!(reason: :origin_conflict) unless document[:function_id] == function_id && document[:args] == args

            document
          end

          def origin_references(origin:, **)
            reject!(reason: :origin_unavailable) unless origin.is_a?(Hash) && origin.keys.all?(Symbol) &&
                                                        origin.keys.sort == %i[invocation_digest invocation_ref]
            invocation_ref, invocation_digest = origin.values_at(:invocation_ref, :invocation_digest)
            reject!(reason: :origin_unavailable) unless invocation_ref.is_a?(Integer) && invocation_ref.positive? && digest?(value: invocation_digest)

            [invocation_ref, invocation_digest]
          end

          def local_origin_context?(task_context:, **)
            return false unless task_context.is_a?(Hash) && defined?(Legion::Extensions::Developer::Helpers::LocalProjectRequest)

            Legion::Extensions::Developer::Helpers::LocalProjectRequest.local_candidate?(task_context: task_context)
          end

          def local_origin_resolution(function_id:, args:, origin:, task_context:, **)
            Legion::Extensions::Developer::Helpers::LocalProjectRequest.resolve_origin(
              function_id: function_id, args: args, origin: origin, task_context: task_context
            )
          end

          def local_origin_preparation(function_id:, args:, origin:, task_context:, **)
            Legion::Extensions::Developer::Helpers::LocalProjectRequest.prepare_origin(
              function_id: function_id, args: args, origin: origin, task_context: task_context
            )
          end

          def origin_args?(args:, row:, **)
            args.is_a?(Hash) && args.keys.sort == %i[project_ref request_ref] &&
              args[:project_ref] == origin_value(row: row, key: :project_ref) && args[:request_ref] == origin_value(row: row, key: :request_ref)
          end

          def origin_preparation(row:, function_id:, args:, **)
            request = origin_request(row: row)
            request_kind = request[:request_kind]&.to_sym
            reject!(reason: :origin_unavailable) unless REQUEST_KIND_CHAINS.key?(request_kind)
            reject!(reason: :origin_unavailable) unless function_id.is_a?(Integer) && function_id.positive? && origin_args?(args: args, row: row)

            invocation_ref = origin_id(row: row)
            invocation_digest = origin_value(row: row, key: :request_digest)
            origin_identity = {
              invocation_ref: invocation_ref, invocation_digest: invocation_digest, function_id: function_id, args: args,
              scope_ref: origin_value(row: row, key: :scope_ref), tenant_id: origin_value(row: row, key: :tenant_id),
              request_revision: origin_value(row: row, key: :revision), request_kind: request_kind
            }
            {
              success: true, root_function_id: function_id, invocation_ref: invocation_ref, invocation_digest: invocation_digest,
              scope_ref: origin_value(row: row, key: :scope_ref), tenant_id: origin_value(row: row, key: :tenant_id),
              request_revision: origin_value(row: row, key: :revision), request_digest: invocation_digest, request_kind: request_kind.to_s,
              idempotency_key: stable_origin_key(origin: origin_identity)
            }
          end

          def stable_origin_key(origin:, **)
            document = {
              schema: ORIGIN_SCHEMA, claim: 'developer_project_origin', **origin.merge(request_kind: origin[:request_kind].to_s)
            }
            digest(bytes: bytes(value: document))
          end

          def valid_origin_binding?(binding:, row:, function_id:, request_kind:, chain_name:, **)
            valid_origin_binding_shape?(binding: binding) &&
              valid_origin_binding_identity?(binding: binding, row: row, function_id: function_id, request_kind: request_kind, chain_name: chain_name) &&
              valid_origin_binding_digests?(binding: binding, row: row)
          end

          def valid_origin_binding_shape?(binding:, **)
            binding.is_a?(Hash) && binding.keys.all?(Symbol) &&
              binding.values.all? { |value| value.nil? || value.is_a?(String) || value.is_a?(Integer) || value == true || value == false }
          end

          def valid_origin_binding_identity?(binding:, row:, function_id:, request_kind:, chain_name:, **)
            binding[:chain_id].is_a?(Integer) && binding[:chain_id].positive? && binding[:chain_name] == chain_name &&
              binding[:root_function_id] == function_id && binding[:scope_kind] == 'project' &&
              binding[:scope_ref] == origin_value(row: row, key: :scope_ref) &&
              binding[:tenant_id] == origin_value(row: row, key: :tenant_id) &&
              binding[:request_revision] == origin_value(row: row, key: :revision) && binding[:request_kind] == request_kind.to_s &&
              binding[:invocation_ref] == origin_id(row: row)
          end

          def valid_origin_binding_digests?(binding:, row:, **)
            request_digest = origin_value(row: row, key: :request_digest)
            binding[:request_digest] == request_digest && binding[:invocation_digest] == request_digest &&
              digest?(value: binding[:graph_revision])
          end

          def origin_request(row:, **)
            row.is_a?(Hash) ? row.fetch(:request) : row.request
          end

          def origin_value(row:, key:, **)
            row[key]
          end

          def origin_id(row:, **)
            row.is_a?(Hash) ? row.fetch(:id) : row.id
          end

          def origin_receipt(row:, association:, **)
            {
              success: true, invocation_ref: origin_id(row: row), invocation_digest: origin_value(row: row, key: :request_digest),
              function_id: association[:function_id],
              args: association[:args], idempotency_key: association[:idempotency_key], entry_binding: association[:entry_binding]
            }
          end

          def origin_resolution(row:, association:, **)
            binding = association.fetch(:entry_binding)
            {
              success: true, invocation_ref: origin_id(row: row), invocation_digest: origin_value(row: row, key: :request_digest),
              root_function_id: association[:function_id],
              chain_id: binding[:chain_id], graph_revision: binding[:graph_revision], scope_ref: binding[:scope_ref], tenant_id: binding[:tenant_id],
              idempotency_key: association[:idempotency_key], request_revision: binding[:request_revision],
              request_digest: binding[:request_digest], request_kind: binding[:request_kind]
            }
          end

          def effect_projection(record:, **)
            return { success: true, state: :absent, receipt: nil } unless record

            record
          end
        end
      end
    end
  end
end
