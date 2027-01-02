# frozen_string_literal: true

require 'legion/extensions/developer/helpers/project_request'
require 'legion/extensions/developer/helpers/destination_resolver'

module Legion
  module Extensions
    module Developer
      module Runners
        module Requests
          include Legion::Extensions::Helpers::Lex
          extend self

          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :submit,
                       desc: 'Submit one immutable project request through the installed native workflow.',
                       inputs: { project_ref: { type: :string, required: true }, request_ref: { type: :string, required: true },
                                 request: { type: :object, nullable: true }, initial_materials: { type: :array, default: [] },
                                 expected_revision: { type: :integer, nullable: true } },
                       outputs: {
                         success: { type: :boolean }, status: { type: :string }, outcome: { type: :string },
                         project_ref: { type: :string }, request_ref: { type: :string }, request_revision: { type: :integer, nullable: true },
                         request_digest: { type: :string, nullable: true }, scope_ref: { type: :string, nullable: true },
                         construction_policy: { type: :string, nullable: true },
                         task_id: { type: :integer, nullable: true }, next: { type: :hash, nullable: true }, reason: { type: :string, nullable: true }
                       },
                       entry_binding: {
                         required: false, scope_kind: :project, selector: :request_kind,
                         chains: { construct: 'developer.construct.v1', consume: 'developer.consume.v1', consequence: 'developer.consequence.v1' },
                         origin_resolver: Legion::Extensions::Developer::Helpers::ProjectRequest
                       },
                       remote_invocable: true, mcp_exposed: false, idempotent: true

            definition :status,
                       desc: 'Read the existing native status for one immutable project request without dispatching work.',
                       inputs: { project_ref: { type: :string, required: true }, request_ref: { type: :string, required: true } },
                       outputs: {
                         success: { type: :boolean }, project_ref: { type: :string }, request_ref: { type: :string },
                         request_revision: { type: :integer, nullable: true }, request_digest: { type: :string, nullable: true },
                         status: { type: :string }, receipt_ref: { type: :string, nullable: true },
                         receipt_digest: { type: :string, nullable: true }, admission_receipt: { type: :hash, nullable: true },
                         outcome: { type: :string }, reason: { type: :string, nullable: true }
                       },
                       remote_invocable: true, mcp_exposed: false, idempotent: true
          end

          def submit(project_ref:, request_ref:, request: nil, initial_materials: [], expected_revision: nil, **)
            if valid_references?(project_ref: project_ref, request_ref: request_ref)
              context = task_context
              custody_owner = owner(task_context: context)
              admitted = if request
                           record(owner: custody_owner, project_ref: project_ref, request_ref: request_ref, request: request,
                                  initial_materials: initial_materials, expected_revision: expected_revision, task_context: context)
                         else
                           custody_owner.resolve_request(project_ref: project_ref, request_ref: request_ref, task_context: context)
                         end
              if admitted[:success]
                assignment = custody_owner.initial_assignment(project_ref: project_ref, request_ref: request_ref, task_context: context)
                if assignment[:success]
                  admitted_result(admitted: admitted, assignment: assignment, task_context: context, local: local_owner?(owner: custody_owner))
                else
                  hold(project_ref: project_ref, request_ref: request_ref, status: 'task.skipped', reason: assignment[:reason])
                end
              else
                hold(project_ref: project_ref, request_ref: request_ref, status: 'task.skipped', reason: admitted[:reason])
              end
            else
              hold(project_ref: project_ref, request_ref: request_ref, status: 'task.skipped', reason: :invalid_reference)
            end
          end

          def status(project_ref:, request_ref:, **)
            if valid_references?(project_ref: project_ref, request_ref: request_ref)
              context = task_context
              custody_owner = owner(task_context: context)
              status_for_owner(owner: custody_owner, project_ref: project_ref, request_ref: request_ref, task_context: context)
            else
              hold(project_ref: project_ref, request_ref: request_ref, status: 'unavailable', reason: :invalid_reference)
            end
          end

          def status_for_owner(owner:, project_ref:, request_ref:, task_context:, **)
            request = owner.resolve_request(project_ref: project_ref, request_ref: request_ref, task_context: task_context)
            if request[:success]
              status_with_assignment(request: request, owner: owner, project_ref: project_ref, request_ref: request_ref, task_context: task_context)
            else
              hold(project_ref: project_ref, request_ref: request_ref, status: 'unavailable', reason: request[:reason])
            end
          end

          def status_with_assignment(request:, owner:, project_ref:, request_ref:, task_context:, **)
            assignment = owner.initial_assignment(project_ref: project_ref, request_ref: request_ref, task_context: task_context)
            if assignment[:success]
              status_result(request: request, owner: owner, project_ref: project_ref, request_ref: request_ref, task_context: task_context)
            else
              hold(project_ref: project_ref, request_ref: request_ref, status: 'unavailable', reason: assignment[:reason])
            end
          end

          def status_result(request:, owner:, project_ref:, request_ref:, task_context:, **)
            result = request.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref)
                            .merge(success: true, status: 'task.pending', outcome: :admitted)
            receipt = local_admission_receipt(owner: owner, project_ref: project_ref, request_ref: request_ref, task_context: task_context)
            if receipt[:success]
              receipt[:receipt] ? result.merge(admission_receipt: receipt[:receipt]) : result
            else
              hold(project_ref: project_ref, request_ref: request_ref, status: 'unavailable', reason: receipt[:reason])
            end
          end

          def record(owner:, project_ref:, request_ref:, request:, initial_materials:, expected_revision:, task_context:, **)
            resolved = resolve_request_destinations(request: request, task_context: task_context)
            if resolved[:success]
              record_resolved(
                owner: owner, project_ref: project_ref, request_ref: request_ref, request: resolved[:request],
                initial_materials: initial_materials, expected_revision: expected_revision, task_context: task_context
              )
            else
              resolved
            end
          end

          def resolve_request_destinations(request:, task_context:, **)
            if request.is_a?(Hash) && request[:operations].is_a?(Hash)
              Legion::Extensions::Developer::Helpers::DestinationResolver.resolve(request: request, task_context: task_context)
            else
              { success: true, request: request }
            end
          end

          def record_resolved(owner:, project_ref:, request_ref:, request:, initial_materials:, expected_revision:, task_context:, **)
            prepared = owner.declared_initial_assignment(project_ref: project_ref, request_ref: request_ref, request: request,
                                                         task_context: task_context)
            if prepared[:success]
              recorded = owner.record_request(project_ref: project_ref, request_ref: request_ref, revision: request[:request_revision], request: request,
                                              expected_revision: expected_revision, initial_materials: initial_materials, task_context: task_context)
              if recorded[:success]
                initial = owner.commit_initial_assignment(project_ref: project_ref, request_ref: request_ref, task_context: task_context)
                initial[:success] ? recorded : initial
              else
                recorded
              end
            else
              prepared
            end
          end

          def admitted_result(admitted:, assignment:, task_context:, local:, **)
            result = admitted.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref)
                             .merge(success: true, status: 'task.completed', outcome: :admitted, task_id: task_context[:task_id])
            result[:construction_policy] = assignment[:construction_policy] if assignment[:construction_policy]
            next_input = native_next(assignment: assignment, task_context: task_context) if !local || local_bound_operation?(task_context: task_context)
            next_input ? result.merge(next: next_input) : result
          end

          def local_bound_operation?(task_context:, **)
            Legion::Extensions::Developer::Helpers::LocalProjectRequest.bound_local_operation?(task_context: task_context)
          end

          def native_next(assignment:, task_context:, **)
            return unless task_context[:task_id].is_a?(Integer) && task_context[:function_id].is_a?(Integer)

            manager = next_manager
            return unless manager

            proof = manager.next_assignment(task_id: task_context[:task_id], function_id: assignment.dig(:destination, :function_id))
            binding = task_context[:entry_binding]
            return unless valid_native_next?(proof: proof, binding: binding, assignment: assignment, task_context: task_context)

            assignment.slice(:scope_ref, :operation_id, :input_ref, :input_digest)
          rescue LoadError => e
            handle_exception(e, level: :warn, operation: :developer_request_next)
            nil
          end

          def valid_native_next?(proof:, binding:, assignment:, task_context:, **)
            if proof.is_a?(Hash) && binding.is_a?(Hash)
              relationship = proof[:relationship]
              proof[:success] == true && proof[:task_id] == task_context[:task_id] && proof[:tenant_id] == task_context[:tenant_id] &&
                proof[:chain_id] == task_context[:chain_id] &&
                proof[:entry_binding] == binding && proof[:graph_revision] == binding[:graph_revision] && relationship.is_a?(Hash) &&
                relationship[:trigger_id] == task_context[:function_id] && relationship[:action_id] == assignment.dig(:destination, :function_id) &&
                relationship[:engine] == 'jsonpath' && relationship[:transformation] == '$.results.next'
            else
              false
            end
          end

          def next_manager(**)
            specification = Gem.loaded_specs['lex-tasker'] || Gem::Specification.find_all_by_name('lex-tasker', '>= 0.4.19').max_by(&:version)
            return unless specification && specification.version >= Gem::Version.new('0.4.19')

            require 'legion/extensions/tasker/runners/task_manager'
            manager = Legion::Extensions::Tasker::Runners::TaskManager
            manager if manager.respond_to?(:next_assignment)
          end

          def task_context(**)
            Legion::Context.current_task_context || {}
          end

          def owner(task_context:, **)
            if Legion::Extensions::Developer::Helpers::LocalProjectRequest.local_candidate?(task_context: task_context)
              Legion::Extensions::Developer::Helpers::LocalProjectRequest
            else
              Legion::Extensions::Developer::Helpers::ProjectRequest
            end
          end

          def local_owner?(owner:, **)
            owner.equal?(Legion::Extensions::Developer::Helpers::LocalProjectRequest)
          end

          def local_admission_receipt(owner:, project_ref:, request_ref:, task_context:, **)
            return { success: true } unless local_owner?(owner: owner)

            owner.admission_receipt(project_ref: project_ref, request_ref: request_ref, task_context: task_context)
          end

          def hold(project_ref:, request_ref:, status:, reason: nil, **)
            reason ||= valid_references?(project_ref: project_ref, request_ref: request_ref) ? :workflow_unavailable : :invalid_reference
            { success: false, project_ref: project_ref, request_ref: request_ref, status: status, outcome: :unavailable, reason: reason }
          end

          def valid_references?(project_ref:, request_ref:, **)
            [project_ref, request_ref].all? do |value|
              value.is_a?(String) && value.valid_encoding? && value.bytesize.between?(1, 255) && !value.include?("\0")
            end
          end
        end
      end
    end
  end
end
