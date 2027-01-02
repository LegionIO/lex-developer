# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/developer/build/helpers/assignment'
require 'legion/extensions/developer/helpers/recorded_material'
require 'legion/extensions/developer/build/helpers/independent_inputs'
require 'legion/extensions/developer/build/helpers/implementation_material'
require 'legion/extensions/developer/build/helpers/artifact_edits'

module Legion
  module Extensions
    module Developer
      module Build
        module Helpers
          class Construction
            include Legion::Extensions::Helpers::Lex

            def initialize(scope_ref:, operation_id:, input_ref:, input_digest:, proposal: nil, **)
              @arguments = { scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest }
              @proposal = proposal
            end

            def construct(**)
              return unavailable(reason: :workflow_unavailable) unless Legion::Extensions::Developer::Build.enabled?

              @task_context = Thread.current[:legion_context] || {}
              @owner = Legion::Extensions::Developer::Build::Helpers::Assignment.custody_owner(task_context: @task_context)
              resolve_operation
              @prior = @owner.effect(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], task_context: @task_context)
              @owner.reject!(reason: @prior[:reason]) unless @prior[:success]
              acknowledgement = @prior[:state] == :absent ? publish_candidate : recover_acknowledgement
              validate_acknowledgement(acknowledgement: acknowledgement)
              submit_candidate_effect(acknowledgement: acknowledgement) unless @prior[:state] == :completed
              candidate = read_candidate(acknowledgement: acknowledgement)
              complete_candidate_effect(acknowledgement: acknowledgement) unless @prior[:state] == :completed
              selection = commit_terminal_selection(acknowledgement: acknowledgement)
              @owner.reject!(reason: selection[:reason]) if selection&.key?(:reason)
              result = completed(candidate: candidate, acknowledgement: acknowledgement, selection: selection)
              successor = commit_next(acknowledgement: acknowledgement, selection: selection)
              if successor&.key?(:reason)
                result.merge!(success: false, status: 'task.skipped', outcome: :unassessed, reason: successor[:reason])
              elsif successor
                result[:next] = successor
              end
              result
            rescue Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid => e
              handle_exception(e, level: :warn, operation: :developer_construction)
              unavailable(reason: e.reason)
            rescue Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :developer_construction)
              unavailable(reason: :invalid_proposal)
            end

            def resolve_operation(**)
              resolved = Legion::Extensions::Developer::Build::Helpers::Assignment.resolve(
                scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], input_ref: @arguments[:input_ref],
                input_digest: @arguments[:input_digest], action: 'construct', task_context: @task_context
              )
              @owner.reject!(reason: resolved[:reason]) unless resolved[:success]
              @owner = resolved.fetch(:owner)
              @assignment = resolved.fetch(:assignment)
              @adapter = resolved.fetch(:adapter)
              @ordinary_context = resolved.fetch(:ordinary_context)
              if @assignment.key?(:terminal_selection) && (!valid_terminal_selection?(selection: @assignment[:terminal_selection]) ||
                                                          !valid_terminal_slot?(slot: @assignment.dig(:outputs, :terminal_selection)))
                @owner.reject!(reason: :terminal_selection_contract_unavailable)
              end
              @slot = @assignment.dig(:outputs, :candidate)
              @owner.reject!(reason: :candidate_contract_unavailable) unless @slot.is_a?(Hash) && @slot[:role] == 'candidate'
              @request_result = @owner.resolve_request(project_ref: @assignment[:project_ref], request_ref: @assignment[:request_ref],
                                                       task_context: @task_context)
              @owner.reject!(reason: @request_result[:reason]) unless @request_result[:success]
              @request = @request_result[:request]
              validate_evaluator
              resolve_source
            end

            def resolve_source(**)
              @source_manifest = @request[:source_manifest]
              @owner.reject!(reason: :source_contract_unavailable) unless @source_manifest.is_a?(Hash) && @source_manifest[:entries].is_a?(Array)
              if @independent_inputs
                references = @source_manifest[:entries].map { |item| item[:material_ref] } +
                             Array(@ordinary_context.dig(:consumption, :items)).map { |item| item[:reference] }
                @independent_inputs.reject_contamination!(protected_refs: @evaluator[:protected_refs], references: references)
                if @evaluator[:artifact][:evidence_kind] == 'exec' && @assignment.dig(:outputs, :implementation, :role) != 'implementation'
                  @owner.reject!(reason: :implementation_contract_unavailable)
                end
              end
              @sources = declared_sources
              @adapter_assignment = @assignment.merge(
                source_manifest: @source_manifest, permitted_edits: @request.fetch(:permitted_edits, [])
              )
              @adapter_assignment[:required_checks] = @request[:required_checks] if @request.key?(:required_checks)
              @inspection = @adapter.inspect_project(
                assignment: @adapter_assignment, sources: @sources
              )
              @owner.reject!(reason: @inspection[:reason] || :unsupported_project) unless @inspection[:success]
              prepare_implementation
            end

            def validate_evaluator(**)
              return unless @assignment[:construction_policy] == 'independently_assessed'

              @independent_inputs = Legion::Extensions::Developer::Build::Helpers::IndependentInputs.new(
                request: @request_result, assignment: @assignment, owner: @owner, task_context: @task_context
              )
              @evaluator = @independent_inputs.verify
              return if @assignment[:parent_ref] == @evaluator[:artifact][:definition][:parent_ref]

              @owner.reject!(reason: :parent_binding_mismatch)
            end

            def declared_sources(**)
              @source_manifest[:entries].to_h do |entry|
                material = @owner.read_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id],
                                                reference: entry[:material_ref], digest: entry[:sha256], role: entry[:role], task_context: @task_context)
                @owner.reject!(reason: material[:reason]) unless material[:success]
                @owner.reject!(reason: :digest_mismatch) unless material[:material].bytesize == entry[:byte_length] &&
                                                                Digest::SHA256.hexdigest(material[:material]) == entry[:sha256]
                [entry[:path], material[:material]]
              end
            end

            def publish_candidate(**)
              admission = @owner.commit_effect(
                scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], input_digest: @arguments[:input_digest],
                expected_state: :absent, state: :admitted, payload: evidence(acknowledgement: nil), task_context: @task_context
              )
              admission.tap do
                @owner.reject!(reason: admission[:reason]) unless admission[:success]
                @prior = admission
              end
              constructed = construct_candidate
              @candidate_bytes = Legion::Extensions::Developer::Helpers::ProjectSchema.bytes(value: constructed)
              @owner.commit_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], role: 'candidate',
                                     bytes: @candidate_bytes, expected_absence: @slot[:expected_absence], task_context: @task_context)
            end

            def construct_candidate(**)
              proposal = @proposal || authored_proposal
              applied = @adapter.apply(
                assignment: @adapter_assignment, sources: @sources, proposal: proposal
              )
              @owner.reject!(reason: applied[:reason] || :construction_unavailable) unless applied[:success]
              Legion::Extensions::Developer::Build::Helpers::ArtifactEdits.validate(
                original: @sources, result: applied, permitted: @request.fetch(:permitted_edits, [])
              )
              commit_consumed_context
              commit_implementation(sources: applied[:sources])
              candidate = {
                schema: 1, claim: 'project_candidate', project_ref: @assignment[:project_ref], request_ref: @assignment[:request_ref],
                request_revision: @assignment[:request_revision], request_digest: @assignment[:request_digest], scope_ref: @arguments[:scope_ref],
                operation_id: @arguments[:operation_id], source_set_digest: @source_manifest[:source_set_digest],
                sources: applied[:sources], manifest: applied[:manifest], diff: applied[:diff], affected_paths: applied[:affected_paths]
              }
              candidate.merge!(consumed_context_projection) if @consumed_context_receipt
              candidate.merge!(implementation_projection) if @implementation
              candidate
            end

            def authored_proposal(**)
              context = @adapter.context(assignment: @adapter_assignment, sources: @sources, ordinary_context: @ordinary_context)
              @owner.reject!(reason: context[:reason] || :unsupported_project) unless context[:success]
              response = Legion::Extensions::Developer::Build::Helpers::Authoring.generate(
                work_item: { title: @request[:title], plan: @request[:plan] }, context: context[:context], consumption: context[:consumption],
                policy: { legal_edits: @request.fetch(:permitted_edits, []), strategy: @request.fetch(:strategy, {}),
                          thinking: { budget_tokens: Legion::Extensions::Developer::Helpers::PromptBuilder.base_thinking_budget } }
              )
              @owner.reject!(reason: response[:reason] || :authoring_unavailable) unless response[:success]
              @consumed_context = response[:consumed_context]
              parsed = Legion::Extensions::Developer::Helpers::ChangeParser.parse_proposal(content: response[:content], format: 'whole_file')
              @owner.reject!(reason: parsed[:reason]) unless parsed[:success]
              parsed[:proposal]
            end

            def prepare_implementation(**)
              slot = @assignment.dig(:outputs, :implementation)
              return unless slot

              @owner.reject!(reason: :implementation_contract_unavailable) unless slot[:role] == 'implementation'
              @execution_helper = if @adapter.equal?(Legion::Extensions::Developer::Build::Helpers::PythonAdapter)
                                    Legion::Extensions::Exec::Helpers::PublicPythonCall.new
                                  else
                                    Legion::Extensions::Exec::Helpers::PublicCall.new
                                  end
              @implementation_runtime = @execution_helper.configured_runtime
              @owner.reject!(reason: :runtime_unavailable) unless @implementation_runtime
              template = @assignment[:exec_manifest]
              source = Legion::Extensions::Exec::Helpers::SourceManifest.new(document: template)
              valid = template.is_a?(Hash) && template[:entries].is_a?(Array) && template[:dependencies].is_a?(Array) &&
                      source.valid_callable?(adapter: @execution_helper.adapter) && template[:calling_convention] == 'keyword' &&
                      @execution_helper.valid_limits?(limits: @execution_helper.settings[:isolation])
              @owner.reject!(reason: :implementation_contract_unavailable) unless valid
            end

            def commit_implementation(sources:, **)
              slot = @assignment.dig(:outputs, :implementation)
              return unless slot

              implementation = Legion::Extensions::Developer::Build::Helpers::ImplementationMaterial.build(
                request: @request, request_digest: @assignment[:request_digest], assignment: @assignment, sources: sources, runtime: @implementation_runtime,
                limits: @execution_helper.settings[:isolation], adapter: @execution_helper.adapter
              )
              encoded = Legion::Extensions::Developer::Helpers::ProjectSchema.bytes(value: implementation)
              committed = @owner.commit_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], role: 'implementation',
                                                 bytes: encoded, expected_absence: slot[:expected_absence], task_context: @task_context)
              @owner.reject!(reason: committed[:reason]) unless committed[:success]
              unless committed[:reference] == slot[:reference] && committed[:digest] == Digest::SHA256.hexdigest(encoded)
                @owner.reject!(reason: :digest_mismatch)
              end
              @implementation = committed.slice(:reference, :digest).merge(source_set_digest: implementation[:source_set_digest])
            end

            def implementation_projection(**)
              { implementation_ref: @implementation[:reference], implementation_digest: @implementation[:digest],
                implementation_source_set_digest: @implementation[:source_set_digest] }
            end

            def commit_consumed_context(**)
              return unless @consumed_context.is_a?(Hash) && Array(@consumed_context[:items]).any?

              slot = @assignment.dig(:outputs, :consumed_context)
              return if slot.nil? && @consumed_context[:state] != :consumed

              @owner.reject!(reason: :consumed_context_contract_unavailable) unless slot.is_a?(Hash) && slot[:role] == 'consumed_context' &&
                                                                                    slot[:expected_absence] == true
              document = {
                schema: 1, claim: 'consumed_context', project_ref: @assignment[:project_ref], request_ref: @assignment[:request_ref],
                request_revision: @assignment[:request_revision], request_digest: @assignment[:request_digest], scope_ref: @arguments[:scope_ref],
                operation_id: @arguments[:operation_id], consumption: @consumed_context
              }
              bytes = json_dump(document)
              committed = @owner.commit_material(
                scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], role: 'consumed_context', bytes: bytes,
                expected_absence: slot[:expected_absence], task_context: @task_context
              )
              @owner.reject!(reason: committed[:reason] || :consumed_context_unavailable) unless committed[:success]
              @owner.reject!(reason: :digest_mismatch) unless committed[:reference] == slot[:reference] &&
                                                              committed[:digest] == Digest::SHA256.hexdigest(bytes)

              @consumed_context_receipt = committed.slice(:reference, :digest, :byte_length)
            end

            def recover_acknowledgement(**)
              @owner.reject!(reason: :effect_state_unavailable) unless %i[admitted submitted uncertain completed].include?(@prior[:state])
              receipt = @prior[:receipt]
              return receipt[:payload][:observed_result] if receipt

              material = @owner.read_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], reference: @slot[:reference],
                                              digest: nil, role: 'candidate', task_context: @task_context)
              @owner.reject!(reason: material[:reason] || :candidate_publication_uncertain) unless material[:success]
              material.slice(:success, :reference, :digest, :byte_length)
            end

            def validate_acknowledgement(acknowledgement:, **)
              @owner.reject!(reason: acknowledgement[:reason] || :candidate_publication_uncertain) unless acknowledgement[:success] == true
              valid = acknowledgement[:reference] == @slot[:reference] && acknowledgement[:digest].is_a?(String) &&
                      acknowledgement[:digest].match?(/\A[0-9a-f]{64}\z/) && acknowledgement[:byte_length].is_a?(Integer)
              @owner.reject!(reason: :effect_conflict) unless valid
            end

            def submit_candidate_effect(acknowledgement:, **)
              return if @prior[:state] == :submitted

              change_effect(state: :submitted, acknowledgement: acknowledgement)
            end

            def complete_candidate_effect(acknowledgement:, **)
              change_effect(state: :completed, acknowledgement: acknowledgement)
              receipt = @prior[:receipt]
              @owner.reject!(reason: :effect_conflict) unless receipt&.dig(:payload, :observed_result) == acknowledgement
            end

            def change_effect(state:, acknowledgement:, **)
              changed = @owner.commit_effect(
                scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], input_digest: @arguments[:input_digest],
                expected_state: @prior[:state], state: state, payload: evidence(acknowledgement: acknowledgement),
                expected_generation: @prior[:generation], expected_receipt_digest: @prior[:transition_digest], task_context: @task_context
              )
              @owner.reject!(reason: changed[:reason]) unless changed[:success]
              @prior = changed
            end

            def evidence(acknowledgement:, **)
              request = {
                project_ref: @assignment[:project_ref], request_ref: @assignment[:request_ref], request_revision: @assignment[:request_revision],
                request_digest: @assignment[:request_digest]
              }
              effect = { kind: 'material', identity: acknowledgement&.dig(:reference), task_id: @task_context[:task_id] }
              if local_owner?
                request[:scope_ref] = @arguments[:scope_ref]
              else
                request[:tenant_id] = @task_context[:tenant_id]
                effect[:root_task_id] = @task_context[:master_id] || @task_context[:task_id]
              end
              {
                schema: 1, action: @assignment[:action], destination: @assignment[:destination],
                request: request,
                input: { reference: @arguments[:input_ref], digest: @arguments[:input_digest] },
                effect: effect,
                observed_result: acknowledgement ? acknowledgement.slice(:success, :reference, :digest, :byte_length) : {}
              }
            end

            def read_candidate(acknowledgement:, **)
              material = @owner.read_material(
                scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], reference: acknowledgement[:reference],
                digest: acknowledgement[:digest], role: 'candidate', task_context: @task_context
              )
              @owner.reject!(reason: material[:reason]) unless material[:success]
              bytes = material[:material]
              @owner.reject!(reason: :digest_mismatch) unless bytes.bytesize == acknowledgement[:byte_length] &&
                                                              Digest::SHA256.hexdigest(bytes) == acknowledgement[:digest]
              @owner.reject!(reason: :digest_mismatch) if @candidate_bytes && bytes.b != @candidate_bytes.b
              candidate = Legion::Extensions::Developer::Helpers::ProjectSchema.json_load(bytes)
              @owner.reject!(reason: :effect_conflict) unless candidate.is_a?(Hash) && candidate[:claim] == 'project_candidate' &&
                                                              candidate[:operation_id] == @arguments[:operation_id]
              restore_context(candidate: candidate)
              restore_implementation(candidate: candidate)
              candidate
            end

            def restore_context(candidate:, **)
              reference, digest = candidate.values_at(:consumed_context_ref, :consumed_context_digest)
              return if reference.nil? && digest.nil?

              @owner.reject!(reason: :consumed_context_contract_unavailable) unless reference.is_a?(String) && @owner.digest?(value: digest)
              material = @owner.read_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], reference: reference,
                                              digest: digest, role: 'consumed_context', task_context: @task_context)
              @owner.reject!(reason: material[:reason]) unless material[:success]
              @owner.reject!(reason: :digest_mismatch) unless Digest::SHA256.hexdigest(material[:material]) == digest
              @consumed_context_receipt = { reference: reference, digest: digest, byte_length: material[:material].bytesize }
            end

            def restore_implementation(candidate:, **)
              return unless @assignment.dig(:outputs, :implementation)

              reference, digest = candidate.values_at(:implementation_ref, :implementation_digest)
              @owner.reject!(reason: :implementation_contract_unavailable) unless reference.is_a?(String) && @owner.digest?(value: digest)
              material = @owner.read_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id],
                                              reference: reference, digest: digest, role: 'implementation', task_context: @task_context)
              @owner.reject!(reason: material[:reason]) unless material[:success]
              @owner.reject!(reason: :digest_mismatch) unless Digest::SHA256.hexdigest(material[:material]) == digest
              document = Legion::Extensions::Developer::Helpers::ProjectSchema.json_load(material[:material])
              @owner.reject!(reason: :implementation_contract_unavailable) unless document.is_a?(Hash) &&
                                                                                  document[:source_set_digest] == candidate[:implementation_source_set_digest]
              @implementation = { reference: reference, digest: digest, source_set_digest: document[:source_set_digest] }
            end

            def commit_terminal_selection(acknowledgement:, **)
              slot = @assignment.dig(:outputs, :terminal_selection)
              selection = @assignment[:terminal_selection]
              return if slot.nil? && selection.nil?
              unless valid_terminal_slot?(slot: slot) && valid_terminal_selection?(selection: selection)
                return { reason: :terminal_selection_contract_unavailable }
              end

              document = terminal_selection_document(selection: selection, acknowledgement: acknowledgement)
              bytes = Legion::Extensions::Developer::Helpers::ProjectSchema.bytes(value: document)
              committed = @owner.commit_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], role: 'terminal_selection',
                                                 bytes: bytes, expected_absence: slot[:expected_absence], task_context: @task_context)
              return { reason: committed[:reason] || :terminal_selection_unavailable } unless committed[:success]
              return { reason: :digest_mismatch } unless committed[:reference] == slot[:reference] && committed[:digest] == Digest::SHA256.hexdigest(bytes)

              { selection: selection, reference: committed[:reference], digest: committed[:digest] }
            end

            def valid_terminal_slot?(slot:, **)
              slot.is_a?(Hash) && slot[:role] == 'terminal_selection' && slot[:expected_absence] == true
            end

            def valid_terminal_selection?(selection:, **)
              return false unless selection.is_a?(Hash) && %w[factory_receipt results].include?(selection[:target]) &&
                                  selection[:next_stage].is_a?(String) && selection[:next_stage] == @assignment[:next_stage]

              optional_reference_pairs?(selection: selection, keys: %i[assessment_ref assessment_digest]) &&
                optional_reference_pairs?(selection: selection, keys: %i[project_report_ref project_report_digest])
            end

            def optional_reference_pairs?(selection:, keys:, **)
              values = keys.map { |key| selection[key] }
              values.all?(&:nil?) || (values.all? { |value| value.is_a?(String) && !value.empty? } &&
                values.last.match?(/\A[0-9a-f]{64}\z/))
            end

            def terminal_selection_document(selection:, acknowledgement:, **)
              document = {
                schema: 1, claim: 'terminal_selection', project_ref: @assignment[:project_ref], request_ref: @assignment[:request_ref],
                request_revision: @assignment[:request_revision], request_digest: @assignment[:request_digest], scope_ref: @arguments[:scope_ref],
                construction_policy: @assignment[:construction_policy], candidate_ref: acknowledgement[:reference], candidate_digest: acknowledgement[:digest],
                target: selection[:target], next_stage: selection[:next_stage]
              }
              document.merge!(selection.slice(:assessment_ref, :assessment_digest, :project_report_ref, :project_report_digest).compact)
              document
            end

            def completed(candidate:, acknowledgement:, selection:, **)
              result = @arguments.merge(success: true, status: 'task.completed', outcome: :constructed,
                                        candidate_ref: acknowledgement[:reference], candidate_digest: acknowledgement[:digest], effect: @prior[:receipt],
                                        affected_paths: candidate[:affected_paths]).merge(terminal_selection_projection(selection: selection))
              result[:construction_policy] = @assignment[:construction_policy] if @assignment[:construction_policy]
              result.merge!(consumed_context_projection) if @consumed_context_receipt
              result.merge!(implementation_projection) if @implementation
              result
            end

            def consumed_context_projection(**)
              {
                consumed_context_ref: @consumed_context_receipt[:reference], consumed_context_digest: @consumed_context_receipt[:digest]
              }
            end

            def terminal_selection_projection(selection:, **)
              return {} unless selection && !selection[:reason]

              {
                terminal_selection: selection[:selection][:target], terminal_selection_ref: selection[:reference],
                terminal_selection_digest: selection[:digest]
              }
            end

            def commit_next(acknowledgement:, selection:, **)
              return commit_local_result_input(acknowledgement: acknowledgement, selection: selection) if local_owner? && !bound_local_operation?
              return selection if selection&.key?(:reason)

              stage = selection ? selection.dig(:selection, :next_stage) : @assignment[:next_stage]
              slot = @assignment.dig(:outputs, :next_input)
              return if stage.nil? && slot.nil?

              next_operation = declared_next_operation(stage: stage, slot: slot)
              return next_operation if next_operation[:reason]

              projection = native_next_assignment(next_operation: next_operation)
              return projection if projection[:reason]

              commit_next_input(stage: stage, slot: slot, next_operation: next_operation, acknowledgement: acknowledgement, selection: selection)
            end

            def commit_local_result_input(acknowledgement:, selection:, **)
              return selection if selection&.key?(:reason)

              stage = selection ? selection.dig(:selection, :next_stage) : @assignment[:next_stage]
              slot = @assignment.dig(:outputs, :next_input)
              return if stage.nil? && slot.nil?

              next_operation = declared_next_operation(stage: stage, slot: slot)
              return next_operation if next_operation[:reason]

              @local_result_input = commit_next_input(
                stage: stage, slot: slot, next_operation: next_operation, acknowledgement: acknowledgement, selection: selection
              )
              nil
            end

            def declared_next_operation(stage:, slot:, **)
              return { reason: :invalid_manifest } unless stage.is_a?(String) && stage != @arguments[:operation_id] &&
                                                          slot.is_a?(Hash) && slot[:role] == 'assignment'

              operation = @request.fetch(:operations)[stage.to_sym]
              return { reason: :invalid_manifest } unless operation.is_a?(Hash) && operation[:input_ref] == slot[:reference]

              operation
            end

            def native_next_assignment(next_operation:, **)
              manager = next_manager
              return { reason: :next_binding_unavailable } unless manager

              projection = manager.next_assignment(task_id: @task_context[:task_id], function_id: next_operation.dig(:destination, :function_id))
              return { reason: projection[:reason] || :next_binding_unavailable } unless projection[:success] == true
              return { reason: :chain_binding_mismatch } unless projection[:task_id] == @task_context[:task_id] &&
                                                                projection.dig(:relationship, :action_id) == next_operation.dig(:destination, :function_id)

              projection
            end

            def commit_next_input(stage:, slot:, next_operation:, acknowledgement:, selection:, **)
              receipt = @prior[:receipt]
              assignment = next_operation.except(:input_ref, :materials).merge(
                schema: 1, project_ref: @assignment[:project_ref], request_ref: @assignment[:request_ref], request_revision: @assignment[:request_revision],
                request_digest: @assignment[:request_digest], scope_ref: @arguments[:scope_ref], operation_id: stage, output_scope: @arguments[:scope_ref],
                predecessor_effect_ref: receipt[:reference], predecessor_effect_digest: receipt[:digest],
                candidate_ref: acknowledgement[:reference], candidate_digest: acknowledgement[:digest]
              )
              assignment.merge!(@assignment.slice(:evaluator_ref, :evaluator_digest).compact)
              assignment.merge!(implementation_projection) if @implementation
              if selection
                assignment.merge!(terminal_selection_projection(selection: selection))
                assignment.merge!(selection[:selection].slice(:assessment_ref, :assessment_digest, :project_report_ref, :project_report_digest).compact)
              end
              assignment.merge!(consumed_context_projection) if @consumed_context_receipt
              assignment[:construction_policy] = @request[:construction_policy] if @request[:request_kind] == 'construct'
              bytes = Legion::Extensions::Developer::Helpers::ProjectSchema.bytes(value: assignment)
              committed = @owner.commit_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], role: 'assignment',
                                                 bytes: bytes, expected_absence: slot[:expected_absence], task_context: @task_context)
              return { reason: committed[:reason] || :next_input_unavailable } unless committed[:success]
              return { reason: :digest_mismatch } unless committed[:reference] == slot[:reference] && committed[:digest] == Digest::SHA256.hexdigest(bytes)

              { scope_ref: @arguments[:scope_ref], operation_id: stage, input_ref: committed[:reference], input_digest: committed[:digest] }
            end

            def next_manager(**)
              specification = Gem.loaded_specs['lex-tasker'] || Gem::Specification.find_all_by_name('lex-tasker', '>= 0.4.19').max_by(&:version)
              return unless specification && specification.version >= Gem::Version.new('0.4.19')

              require 'legion/extensions/tasker/runners/task_manager'
              manager = Legion::Extensions::Tasker::Runners::TaskManager
              manager if manager.respond_to?(:next_assignment)
            rescue LoadError => e
              handle_exception(e, level: :warn, operation: :developer_next_assignment)
              nil
            end

            def unavailable(reason:, **)
              @arguments.merge(success: false, status: 'task.skipped', outcome: :unavailable, reason: reason)
            end

            def local_owner?(**)
              @owner.equal?(Legion::Extensions::Developer::Helpers::LocalProjectRequest)
            end

            def bound_local_operation?(**)
              Legion::Extensions::Developer::Helpers::LocalProjectRequest.bound_local_operation?(task_context: @task_context)
            end
          end
        end
      end
    end
  end
end
