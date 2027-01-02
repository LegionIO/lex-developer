# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/exec/helpers/public_call'
require 'legion/extensions/exec/helpers/public_python_call'
require 'legion/extensions/developer/helpers/successor_input'
require 'legion/extensions/developer/build/helpers/independent_inputs'
require 'legion/extensions/developer/build/helpers/context_projection'

module Legion
  module Extensions
    module Developer
      module Build
        module Helpers
          class Observation
            include Legion::Extensions::Helpers::Lex

            def initialize(scope_ref:, operation_id:, input_ref:, input_digest:, **)
              @arguments = { scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest }
            end

            def observe(**)
              return unavailable(reason: :workflow_unavailable) unless Legion::Extensions::Developer::Build.enabled?

              @task_context = Legion::Context.current_task_context || {}
              @owner = Legion::Extensions::Developer::Build::Helpers::Assignment.custody_owner(task_context: @task_context)
              resolve_operation
              @prior = @owner.effect(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], task_context: @task_context)
              @owner.reject!(reason: @prior[:reason]) unless @prior[:success]
              acknowledgement = @prior[:state] == :absent ? publish_observation : recover_acknowledgement
              validate_acknowledgement(acknowledgement: acknowledgement)
              observation = read_observation(acknowledgement: acknowledgement)
              project_context(envelope: observation)
              submit_observation_effect(acknowledgement: acknowledgement) unless @prior[:state] == :completed
              complete_observation_effect(acknowledgement: acknowledgement) unless @prior[:state] == :completed
              result = completed(observation: observation, acknowledgement: acknowledgement)
              return result.merge(success: false, status: 'task.skipped', reason: @context_error) if @context_error

              observations = Array(@assignment[:observation_refs]) + [{ reference: acknowledgement[:reference], digest: acknowledgement[:digest] }]
              additions = { observation_refs: observations }
              if @context_material && @context_specification
                additions[:context] = Legion::Extensions::Developer::Build::Helpers::ContextProjection.build(
                  specification: @context_specification, assignment: @assignment, acknowledgement: @context_material,
                  observation_acknowledgement: acknowledgement, envelope: observation, task_context: @task_context
                )
              end
              successor = Legion::Extensions::Developer::Helpers::SuccessorInput.new(
                owner: @owner, assignment: @assignment, arguments: @arguments, task_context: @task_context, effect: @prior[:receipt],
                additions: additions
              ).commit
              successor[:next] ? result.merge(next: successor[:next]) : result
            rescue Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid => e
              handle_exception(e, level: :warn, operation: :developer_observation)
              unavailable(reason: e.reason)
            rescue Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :developer_observation)
              unavailable(reason: :invalid_observation_material)
            end

            def resolve_operation(**)
              resolved = @owner.resolve_assignment(
                scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], input_ref: @arguments[:input_ref],
                input_digest: @arguments[:input_digest], action: 'observe', task_context: @task_context
              )
              @owner.reject!(reason: resolved[:reason]) unless resolved[:success]
              @assignment = resolved.fetch(:assignment)
              @slot = @assignment.dig(:outputs, :observation)
              @owner.reject!(reason: :observation_contract_unavailable) unless @slot.is_a?(Hash) && @slot[:role] == 'observation'
              if @assignment[:implementation_ref] || @assignment[:implementation_digest]
                material = @owner.read_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id],
                                                reference: @assignment[:implementation_ref], digest: @assignment[:implementation_digest],
                                                role: 'implementation', task_context: @task_context)
                @owner.reject!(reason: material[:reason]) unless material[:success]
                @owner.reject!(reason: :digest_mismatch) unless Digest::SHA256.hexdigest(material[:material]) == @assignment[:implementation_digest]
                implementation = json_load(material[:material])
                @owner.reject!(reason: :implementation_contract_unavailable) unless implementation.is_a?(Hash) &&
                                                                                    implementation[:scope_ref] == @arguments[:scope_ref]
                @manifest, @runtime = implementation.values_at(:manifest, :runtime)
              else
                @manifest = manifest_with_declared_bytes
                @runtime = @assignment[:runtime]
              end
              validate_independent_input
              @public_input = declared_public_input
              prepare_context_contract
            end

            def prepare_context_contract(**)
              @context_slot = @assignment.dig(:outputs, :context)
              stage = @assignment[:next_stage]
              return unless @context_slot || stage

              if stage
                original = @owner.resolve_request(project_ref: @assignment[:project_ref], request_ref: @assignment[:request_ref], task_context: @task_context)
                @owner.reject!(reason: original[:reason]) unless original[:success]
                consumer = original[:request].fetch(:operations)[stage.to_sym]
                @context_specification = consumer && consumer[:context_projection]
              end
              return unless @context_slot || @context_specification

              valid = @context_slot.is_a?(Hash) && @context_slot[:role] == 'context' && @context_slot[:expected_absence] == true
              @owner.reject!(reason: :context_contract_unavailable) unless valid
              return unless @context_specification

              Legion::Extensions::Developer::Build::Helpers::ContextProjection.validate(specification: @context_specification)
            end

            def project_context(envelope:, **)
              return unless @context_slot

              output = envelope.dig(:observation, :output)
              raw_digest = envelope.dig(:observation, :raw_string_sha256)
              unless output.is_a?(String) && output.encoding == Encoding::UTF_8 && output.valid_encoding? && Digest::SHA256.hexdigest(output) == raw_digest
                @context_error = :context_output_unsupported
                return
              end
              if output.bytesize > @context_slot[:max_bytes] || (@context_specification && output.bytesize > @context_specification[:max_bytes])
                @context_error = :context_limit
                return
              end
              if @prior[:state] == :completed
                restore_context_output(output: output, raw_digest: raw_digest)
              else
                commit_context_output(output: output, raw_digest: raw_digest)
              end
            end

            def restore_context_output(output:, raw_digest:, **)
              original = @prior.dig(:receipt, :payload, :observed_result, :context_output)
              unless original.is_a?(Hash) && original[:reference] == @context_slot[:reference] && original[:digest] == raw_digest
                @context_error = :context_publication_unverified
                return
              end
              material = @owner.read_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id],
                                              reference: original[:reference], digest: original[:digest], role: 'context', task_context: @task_context)
              valid = material[:success] && material[:material].b == output.b && material[:material].bytesize == original[:byte_length]
              @context_error = :context_publication_unverified unless valid
              @context_material = original if valid
            end

            def commit_context_output(output:, raw_digest:, **)
              committed = @owner.commit_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], role: 'context',
                                                 bytes: output, expected_absence: @context_slot[:expected_absence], task_context: @task_context)
              valid = committed[:success] && committed[:reference] == @context_slot[:reference] && committed[:digest] == raw_digest &&
                      committed[:byte_length] == output.bytesize
              @context_error = committed[:reason] || :context_publication_uncertain unless valid
              @context_material = committed.slice(:success, :reference, :digest, :byte_length) if valid
            end

            def validate_independent_input(**)
              return unless @assignment[:construction_policy] == 'independently_assessed'

              original = @owner.resolve_request(project_ref: @assignment[:project_ref], request_ref: @assignment[:request_ref], task_context: @task_context)
              @owner.reject!(reason: original[:reason]) unless original[:success]
              projection = Legion::Extensions::Developer::Build::Helpers::IndependentInputs.new(
                request: original, assignment: @assignment, owner: @owner, task_context: @task_context
              )
              evaluator = projection.verify
              references = [@assignment[:public_input_ref], *Array(@assignment.dig(:exec_manifest, :entries)).map { |entry| entry[:material_ref] }]
              projection.reject_contamination!(protected_refs: evaluator[:protected_refs], references: references)
            end

            def manifest_with_declared_bytes(**)
              manifest = @assignment[:exec_manifest]
              @owner.reject!(reason: :observation_contract_unavailable) unless manifest.is_a?(Hash) && manifest[:entries].is_a?(Array)

              entries = manifest[:entries].map do |entry|
                material = @owner.read_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id],
                                                reference: entry[:material_ref], digest: entry[:sha256], role: entry[:role], task_context: @task_context)
                @owner.reject!(reason: material[:reason]) unless material[:success]
                @owner.reject!(reason: :digest_mismatch) unless material[:material].bytesize == entry[:byte_length] &&
                                                                Digest::SHA256.hexdigest(material[:material]) == entry[:sha256]
                entry.slice(:path, :role, :mode, :byte_length, :sha256).merge(bytes: material[:material])
              end
              manifest.merge(entries: entries)
            end

            def declared_public_input(**)
              reference = @assignment[:public_input_ref]
              digest = @assignment[:public_input_digest]
              @owner.reject!(reason: :observation_contract_unavailable) unless reference.is_a?(String) && digest.is_a?(String)
              material = @owner.read_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], reference: reference,
                                              digest: digest, role: 'public_input', task_context: @task_context)
              @owner.reject!(reason: material[:reason]) unless material[:success]
              @owner.reject!(reason: :digest_mismatch) unless Digest::SHA256.hexdigest(material[:material]) == digest
              { bytes: material[:material], digest: digest }
            end

            def publish_observation(**)
              admission = @owner.commit_effect(
                scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], input_digest: @arguments[:input_digest],
                expected_state: :absent, state: :admitted, payload: evidence(acknowledgement: nil), task_context: @task_context
              )
              @owner.reject!(reason: admission[:reason]) unless admission[:success]
              @prior = admission
              observed = execution_helper.call_manifest(
                manifest: @manifest, runtime: @runtime, public_input: @public_input[:bytes], input_digest: @public_input[:digest]
              )
              @owner.reject!(reason: observed[:reason] || :observation_unavailable) unless observed[:success]
              @observation_bytes = json_dump(observed)
              @owner.commit_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], role: 'observation',
                                     bytes: @observation_bytes, expected_absence: @slot[:expected_absence], task_context: @task_context)
            end

            def execution_helper(**)
              case @runtime&.[](:adapter)
              when 'ruby' then Legion::Extensions::Exec::Helpers::PublicCall.new
              when 'python' then Legion::Extensions::Exec::Helpers::PublicPythonCall.new
              else @owner.reject!(reason: :runtime_unavailable)
              end
            end

            def recover_acknowledgement(**)
              @owner.reject!(reason: :effect_state_unavailable) unless %i[admitted submitted uncertain completed].include?(@prior[:state])
              receipt = @prior[:receipt]
              return receipt[:payload][:observed_result] if receipt

              material = @owner.read_material(scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], reference: @slot[:reference],
                                              digest: nil, role: 'observation', task_context: @task_context)
              @owner.reject!(reason: material[:reason] || :observation_publication_uncertain) unless material[:success]
              material.slice(:success, :reference, :digest, :byte_length)
            end

            def validate_acknowledgement(acknowledgement:, **)
              @owner.reject!(reason: acknowledgement[:reason] || :observation_publication_uncertain) unless acknowledgement[:success] == true
              valid = acknowledgement[:reference] == @slot[:reference] && acknowledgement[:digest].is_a?(String) &&
                      acknowledgement[:digest].match?(/\A[0-9a-f]{64}\z/) && acknowledgement[:byte_length].is_a?(Integer)
              @owner.reject!(reason: :effect_conflict) unless valid
            end

            def submit_observation_effect(acknowledgement:, **)
              return if @prior[:state] == :submitted

              change_effect(state: :submitted, acknowledgement: acknowledgement)
            end

            def complete_observation_effect(acknowledgement:, **)
              change_effect(state: :completed, acknowledgement: acknowledgement)
              expected = acknowledgement.slice(:success, :reference, :digest, :byte_length)
              expected[:context_output] = @context_material if @context_material
              @owner.reject!(reason: :effect_conflict) unless @prior[:receipt]&.dig(:payload, :observed_result) == expected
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
              request = @assignment.slice(:project_ref, :request_ref, :request_revision, :request_digest)
              effect = { kind: 'process', identity: acknowledgement&.dig(:reference), task_id: @task_context[:task_id] }
              if @owner.equal?(Legion::Extensions::Developer::Helpers::LocalProjectRequest)
                request[:scope_ref] = @arguments[:scope_ref]
              else
                request[:tenant_id] = @task_context[:tenant_id]
                effect[:root_task_id] = @task_context[:master_id] || @task_context[:task_id]
              end
              observed = acknowledgement ? acknowledgement.slice(:success, :reference, :digest, :byte_length) : {}
              observed[:context_output] = @context_material if @context_material
              { schema: 1, action: @assignment[:action], destination: @assignment[:destination], request: request,
                input: { reference: @arguments[:input_ref], digest: @arguments[:input_digest] }, effect: effect,
                observed_result: observed }
            end

            def read_observation(acknowledgement:, **)
              material = @owner.read_material(
                scope_ref: @arguments[:scope_ref], operation_id: @arguments[:operation_id], reference: acknowledgement[:reference],
                digest: acknowledgement[:digest], role: 'observation', task_context: @task_context
              )
              @owner.reject!(reason: material[:reason]) unless material[:success]
              @owner.reject!(reason: :digest_mismatch) unless material[:material].bytesize == acknowledgement[:byte_length] &&
                                                              Digest::SHA256.hexdigest(material[:material]) == acknowledgement[:digest]
              @owner.reject!(reason: :digest_mismatch) if @observation_bytes && material[:material].b != @observation_bytes.b
              json_load(material[:material])
            end

            def completed(observation:, acknowledgement:, **)
              @arguments.merge(success: true, status: 'task.completed', outcome: :observed,
                               observation_ref: acknowledgement[:reference], observation_digest: acknowledgement[:digest], effect: @prior[:receipt],
                               execution: observation[:execution])
                        .merge(@assignment.slice(*Legion::Extensions::Developer::Helpers::SuccessorInput::COMMITMENTS).compact)
            end

            def unavailable(reason:, **)
              @arguments.merge(success: false, status: 'task.skipped', outcome: :unavailable, reason: reason)
            end
          end
        end
      end
    end
  end
end
