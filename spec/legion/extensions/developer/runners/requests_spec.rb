# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Developer::Runners::Requests do
  let(:owner) { double('project request owner') }
  let(:context) { { tenant_id: 'tenant-a', task_id: 81, function_id: 19 } }
  let(:request) { { request_revision: 1 } }
  let(:admitted) do
    { success: true, project_ref: 'project-1', request_ref: 'request-1', request_revision: 1,
      request_digest: 'a' * 64, scope_ref: 'scope-1' }
  end
  let(:assignment) do
    { success: true, scope_ref: 'scope-1', operation_id: 'construct-1', input_ref: 'construct-input-1',
      input_digest: 'b' * 64, action: 'construct', destination: { function_id: 27 } }
  end

  before do
    allow(described_class).to receive(:owner).and_return(owner)
    allow(described_class).to receive(:task_context).and_return(context)
    allow(described_class).to receive(:native_next).and_return(nil)
  end

  describe '.submit' do
    it 'declares optional project-chain admission while preserving unbound submission' do
      binding = described_class.definition_for(:submit).fetch(:entry_binding)

      expect(binding).to include(
        required: false, scope_kind: :project, selector: :request_kind,
        chains: { construct: 'developer.construct.v1', consume: 'developer.consume.v1', consequence: 'developer.consequence.v1' },
        origin_resolver: Legion::Extensions::Developer::Helpers::ProjectRequest
      )
      expect(described_class.definition_for(:submit).dig(:outputs, :construction_policy)).to eq(type: :string, nullable: true, persist: true)
      expect(described_class.definition_for(:submit).dig(:outputs, :root_task_id)).to eq(type: :integer, nullable: true, persist: true)
      expect(described_class.definition_for(:submit).dig(:outputs, :admission_mode)).to eq(type: :string, nullable: true, persist: true)
      expect(described_class.definition_for(:submit).dig(:outputs, :admission_reason)).to eq(type: :string, nullable: true, persist: true)
    end

    it 'declares persistence for every field needed to verify the completed bound root' do
      next_input = assignment.slice(:scope_ref, :operation_id, :input_ref, :input_digest)
      allow(described_class).to receive(:native_next).and_return(next_input)
      result = described_class.admitted_result(
        admitted: admitted, assignment: assignment.merge(construction_policy: 'artifact_only'), task_context: context, local: false
      )
      outputs = described_class.definition_for(:submit).fetch(:outputs)

      expect(result).to include(success: true, status: 'task.completed', task_id: 81,
                                construction_policy: 'artifact_only', next: next_input)
      expect(outputs.keys).to include(*result.keys)
      expect(outputs.values_at(*result.keys)).to all(include(persist: true))
    end

    it 'records declared custody and reports standalone admission without an effect or child' do
      expect(owner).to receive(:declared_initial_assignment).with(project_ref: 'project-1', request_ref: 'request-1', request: request,
                                                                  task_context: context).and_return(success: true)
      expect(owner).to receive(:record_request).with(project_ref: 'project-1', request_ref: 'request-1', revision: 1, request: request,
                                                     expected_revision: nil, initial_materials: [], task_context: context).and_return(admitted)
      expect(owner).to receive(:commit_initial_assignment).with(project_ref: 'project-1', request_ref: 'request-1', task_context: context)
                                                          .and_return(assignment)
      expect(owner).to receive(:initial_assignment).with(project_ref: 'project-1', request_ref: 'request-1', task_context: context)
                                                   .and_return(assignment)

      result = described_class.submit(project_ref: 'project-1', request_ref: 'request-1', request: request)

      expect(result).to eq(admitted.merge(status: 'task.completed', outcome: :admitted, task_id: 81))
      expect(result).not_to have_key(:next)
      expect(result).not_to have_key(:receipt_ref)
      expect(result).not_to have_key(:effect)
    end

    it 'reopens a matching existing request without recording another one' do
      expect(owner).to receive(:resolve_request).with(project_ref: 'project-1', request_ref: 'request-1', task_context: context).and_return(admitted)
      expect(owner).not_to receive(:record_request)
      expect(owner).to receive(:initial_assignment).with(project_ref: 'project-1', request_ref: 'request-1', task_context: context)
                                                   .and_return(assignment)

      result = described_class.submit(project_ref: 'project-1', request_ref: 'request-1')

      expect(result).to eq(admitted.merge(status: 'task.completed', outcome: :admitted, task_id: 81))
    end

    it 'holds before recording when the declared first assignment is invalid' do
      expect(owner).to receive(:declared_initial_assignment).and_return(success: false, reason: :initial_assignment_unavailable)
      expect(owner).not_to receive(:record_request)

      result = described_class.submit(project_ref: 'project-1', request_ref: 'request-1', request: request)

      expect(result).to eq(success: false, project_ref: 'project-1', request_ref: 'request-1', status: 'task.skipped',
                           outcome: :unavailable, reason: :initial_assignment_unavailable)
    end

    it 'persists a server-resolved natural destination instead of caller numeric identity' do
      natural = { request_revision: 1, operations: { 'construct-local': { destination: { runner_class: 'Example::Construction', function: 'construct' } } } }
      resolved = {
        request_revision: 1,
        operations:       {
          'construct-local': {
            destination:            { function_id: 27 },
            destination_resolution: { schema: 1, runner_class: 'Example::Construction', function: 'construct', function_id: 27,
                                      runner_id: 26, namespace: 'Example::Construction', resolution_digest: 'c' * 64 }
          }
        }
      }
      expect(Legion::Extensions::Developer::Helpers::DestinationResolver).to receive(:resolve)
        .with(request: natural, task_context: context).and_return(success: true, request: resolved)
      expect(owner).to receive(:declared_initial_assignment).with(project_ref: 'project-1', request_ref: 'request-1', request: resolved,
                                                                  task_context: context).and_return(success: true)
      expect(owner).to receive(:record_request).with(project_ref: 'project-1', request_ref: 'request-1', revision: 1, request: resolved,
                                                     expected_revision: nil, initial_materials: [], task_context: context).and_return(admitted)
      expect(owner).to receive(:commit_initial_assignment).and_return(assignment)
      expect(owner).to receive(:initial_assignment).and_return(assignment)

      result = described_class.submit(project_ref: 'project-1', request_ref: 'request-1', request: natural)

      expect(result).to eq(admitted.merge(status: 'task.completed', outcome: :admitted, task_id: 81))
    end

    it 'returns the declared four-reference input only after Tasker proves its installed relationship' do
      allow(owner).to receive(:resolve_request).and_return(admitted)
      allow(owner).to receive(:initial_assignment).and_return(assignment)
      allow(described_class).to receive(:native_next).with(assignment: assignment, task_context: context)
                                                     .and_return(assignment.slice(:scope_ref, :operation_id, :input_ref, :input_digest))

      result = described_class.submit(project_ref: 'project-1', request_ref: 'request-1')

      expect(result[:next]).to eq(scope_ref: 'scope-1', operation_id: 'construct-1', input_ref: 'construct-input-1', input_digest: 'b' * 64)
    end

    it 'returns only the immutable construction policy projected by the committed assignment' do
      policy_assignment = assignment.merge(construction_policy: 'artifact_only')
      allow(owner).to receive(:resolve_request).and_return(admitted)
      allow(owner).to receive(:initial_assignment).and_return(policy_assignment)

      result = described_class.submit(project_ref: 'project-1', request_ref: 'request-1')

      expect(result).to include(construction_policy: 'artifact_only')
      expect(result).not_to include(construction_policy: 'independently_assessed')
    end

    it 'persists a LOCAL owner origin then asks Host to submit one bound root without caller routing metadata' do
      local_owner = double('local project request owner')
      local_context = context.except(:tenant_id).merge(
        principal_id: 'process-owner-a', principal_type: :human, principal_source: :process, operation_owner: :process
      )
      recorded = admitted.merge(invocation_ref: 12, invocation_digest: 'd' * 64)
      prepared = {
        success: true, root_function_id: 19, tenant_id: nil, idempotency_key: 'e' * 64,
        entry_binding: {
          chain_id: 5, chain_name: 'developer.construct.v1', root_function_id: 19, scope_kind: 'project', scope_ref: 'scope-1',
          tenant_id: nil, request_revision: 1, request_digest: 'a' * 64, request_kind: 'construct',
          graph_revision: 'c' * 64, invocation_ref: 12, invocation_digest: 'd' * 64
        }
      }
      allow(described_class).to receive(:task_context).and_return(local_context)
      allow(described_class).to receive(:owner).with(task_context: local_context).and_return(local_owner)
      allow(described_class).to receive(:local_owner?).with(owner: local_owner).and_return(true)
      allow(described_class).to receive(:local_bound_operation?).with(task_context: local_context).and_return(false)
      allow(local_owner).to receive(:declared_initial_assignment).and_return(success: true)
      allow(local_owner).to receive(:record_request).and_return(recorded)
      allow(local_owner).to receive(:commit_initial_assignment).and_return(assignment)
      allow(local_owner).to receive(:initial_assignment).and_return(assignment)
      expect(described_class).to receive(:prepare_admitted_local_root).with(
        args: { project_ref: 'project-1', request_ref: 'request-1' }, origin: { invocation_ref: 12, invocation_digest: 'd' * 64 }
      ).and_return(prepared)
      expect(local_owner).to receive(:freeze_origin) do |**fields|
        expect(fields).to include(
          invocation_ref: 12, invocation_digest: 'd' * 64, function_id: 19,
          args: { project_ref: 'project-1', request_ref: 'request-1' }
        )
        expect(fields.dig(:entry_binding, :chain_id)).to eq(5)
        expect(fields.dig(:entry_binding, :tenant_id)).to be_nil
        expect(fields[:idempotency_key]).to match(/\A[0-9a-f]{64}\z/)
        { success: true }
      end
      expect(described_class).to receive(:submit_admitted_local_root).with(
        function_id: 19, args: { project_ref: 'project-1', request_ref: 'request-1' },
        origin: { invocation_ref: 12, invocation_digest: 'd' * 64 }
      ).and_return(success: true, status: 'task.queued', task_id: 91)

      result = described_class.submit(project_ref: 'project-1', request_ref: 'request-1', request: request)

      expect(result).to include(success: true, status: 'task.completed', task_id: 81, root_task_id: 91, admission_mode: 'local_bound_root')
      expect(result).not_to have_key(:next)
    end

    it 'keeps an unbound LOCAL submit standalone when Host preflight is unavailable' do
      local_owner = double('local project request owner')
      local_context = context.except(:tenant_id).merge(
        principal_id: 'process-owner-a', principal_type: :human, principal_source: :process, operation_owner: :process
      )
      recorded = admitted.merge(invocation_ref: 12, invocation_digest: 'd' * 64)
      allow(described_class).to receive(:task_context).and_return(local_context)
      allow(described_class).to receive(:owner).with(task_context: local_context).and_return(local_owner)
      allow(described_class).to receive(:local_owner?).with(owner: local_owner).and_return(true)
      allow(described_class).to receive(:local_bound_operation?).with(task_context: local_context).and_return(false)
      allow(local_owner).to receive(:declared_initial_assignment).and_return(success: true)
      allow(local_owner).to receive(:record_request).and_return(recorded)
      allow(local_owner).to receive(:commit_initial_assignment).and_return(assignment)
      allow(local_owner).to receive(:initial_assignment).and_return(assignment)
      expect(described_class).to receive(:prepare_admitted_local_root).with(
        args: { project_ref: 'project-1', request_ref: 'request-1' }, origin: { invocation_ref: 12, invocation_digest: 'd' * 64 }
      ).and_return(success: false, reason: :chain_unavailable)
      expect(local_owner).not_to receive(:freeze_origin)
      expect(described_class).not_to receive(:submit_admitted_local_root)

      result = described_class.submit(project_ref: 'project-1', request_ref: 'request-1', request: request)

      expect(result).to eq(
        recorded.slice(:project_ref, :request_ref, :request_revision, :request_digest, :scope_ref)
                .merge(
                  status: 'task.completed', outcome: :admitted, success: true, task_id: 81,
                  admission_mode: 'local_standalone', admission_reason: 'chain_unavailable'
                )
      )
    end

    it 'holds an unbound LOCAL submit on a non-availability Host preflight refusal' do
      local_owner = double('local project request owner')
      local_context = context.except(:tenant_id).merge(
        principal_id: 'process-owner-a', principal_type: :human, principal_source: :process, operation_owner: :process
      )
      recorded = admitted.merge(invocation_ref: 12, invocation_digest: 'd' * 64)
      allow(described_class).to receive(:task_context).and_return(local_context)
      allow(described_class).to receive(:owner).with(task_context: local_context).and_return(local_owner)
      allow(described_class).to receive(:local_owner?).with(owner: local_owner).and_return(true)
      allow(described_class).to receive(:local_bound_operation?).with(task_context: local_context).and_return(false)
      allow(local_owner).to receive(:declared_initial_assignment).and_return(success: true)
      allow(local_owner).to receive(:record_request).and_return(recorded)
      allow(local_owner).to receive(:commit_initial_assignment).and_return(assignment)
      allow(local_owner).to receive(:initial_assignment).and_return(assignment)
      allow(described_class).to receive(:prepare_admitted_local_root).and_return(success: false, reason: :origin_unavailable)
      expect(local_owner).not_to receive(:freeze_origin)
      expect(described_class).not_to receive(:submit_admitted_local_root)

      result = described_class.submit(project_ref: 'project-1', request_ref: 'request-1', request: request)

      expect(result).to include(success: false, status: 'task.skipped', reason: :origin_unavailable)
    end

    it 'holds when an otherwise-successful Host preflight omits its required root function receipt' do
      local_owner = double('local project request owner')
      local_context = context.except(:tenant_id).merge(
        principal_id: 'process-owner-a', principal_type: :human, principal_source: :process, operation_owner: :process
      )
      recorded = admitted.merge(invocation_ref: 12, invocation_digest: 'd' * 64)
      incomplete = {
        success: true, tenant_id: nil, idempotency_key: 'e' * 64,
        entry_binding: { chain_id: 5, chain_name: 'developer.construct.v1', scope_kind: 'project' }
      }
      allow(described_class).to receive(:task_context).and_return(local_context)
      allow(described_class).to receive(:owner).with(task_context: local_context).and_return(local_owner)
      allow(described_class).to receive(:local_owner?).with(owner: local_owner).and_return(true)
      allow(described_class).to receive(:local_bound_operation?).with(task_context: local_context).and_return(false)
      allow(local_owner).to receive(:declared_initial_assignment).and_return(success: true)
      allow(local_owner).to receive(:record_request).and_return(recorded)
      allow(local_owner).to receive(:commit_initial_assignment).and_return(assignment)
      allow(local_owner).to receive(:initial_assignment).and_return(assignment)
      allow(described_class).to receive(:prepare_admitted_local_root).and_return(incomplete)
      expect(local_owner).not_to receive(:freeze_origin)
      expect(described_class).not_to receive(:submit_admitted_local_root)

      result = described_class.submit(project_ref: 'project-1', request_ref: 'request-1', request: request)

      expect(result).to include(success: false, status: 'task.skipped', reason: :workflow_unavailable)
    end

    it 'holds after an association failure instead of submitting a root' do
      local_owner = double('local project request owner')
      local_context = context.except(:tenant_id).merge(
        principal_id: 'process-owner-a', principal_type: :human, principal_source: :process, operation_owner: :process
      )
      recorded = admitted.merge(invocation_ref: 12, invocation_digest: 'd' * 64)
      prepared = {
        success: true, root_function_id: 19, tenant_id: nil, idempotency_key: 'e' * 64,
        entry_binding: {
          chain_id: 5, chain_name: 'developer.construct.v1', root_function_id: 19, scope_kind: 'project', scope_ref: 'scope-1',
          tenant_id: nil, request_revision: 1, request_digest: 'a' * 64, request_kind: 'construct',
          graph_revision: 'c' * 64, invocation_ref: 12, invocation_digest: 'd' * 64
        }
      }
      allow(described_class).to receive(:task_context).and_return(local_context)
      allow(described_class).to receive(:owner).with(task_context: local_context).and_return(local_owner)
      allow(described_class).to receive(:local_owner?).with(owner: local_owner).and_return(true)
      allow(described_class).to receive(:local_bound_operation?).with(task_context: local_context).and_return(false)
      allow(local_owner).to receive(:declared_initial_assignment).and_return(success: true)
      allow(local_owner).to receive(:record_request).and_return(recorded)
      allow(local_owner).to receive(:commit_initial_assignment).and_return(assignment)
      allow(local_owner).to receive(:initial_assignment).and_return(assignment)
      allow(described_class).to receive(:prepare_admitted_local_root).and_return(prepared)
      allow(local_owner).to receive(:freeze_origin).and_return(success: false, reason: :request_conflict)
      expect(described_class).not_to receive(:submit_admitted_local_root)

      result = described_class.submit(project_ref: 'project-1', request_ref: 'request-1', request: request)

      expect(result).to include(success: false, status: 'task.skipped', reason: :request_conflict)
    end

    it 'keeps trusted local custody out of Tasker even when its initial assignment is valid' do
      local_owner = double('local project request owner')
      local_context = context.except(:tenant_id).merge(principal_id: 'process-owner-a', principal_type: :human,
                                                       principal_source: :process, operation_owner: :process)
      allow(described_class).to receive(:task_context).and_return(local_context)
      allow(Legion::Extensions::Developer::Helpers::LocalProjectRequest).to receive(:local_candidate?).with(task_context: local_context).and_return(true)
      allow(described_class).to receive(:owner).with(task_context: local_context).and_return(local_owner)
      allow(described_class).to receive(:local_owner?).with(owner: local_owner).and_return(true)
      allow(local_owner).to receive(:resolve_request).and_return(admitted)
      allow(local_owner).to receive(:initial_assignment).and_return(assignment)
      expect(described_class).not_to receive(:native_next)

      result = described_class.submit(project_ref: 'project-1', request_ref: 'request-1')

      expect(result).to eq(admitted.merge(status: 'task.completed', outcome: :admitted, task_id: 81))
    end

    it 'returns a next input for a Host-validated bound LOCAL operation only after Tasker proof' do
      local_owner = double('local project request owner')
      binding = {
        chain_id: 5, chain_name: 'developer.construct.v1', root_function_id: 19, scope_kind: 'project', scope_ref: 'scope-1',
        tenant_id: nil, graph_revision: 'c' * 64, invocation_ref: 12, invocation_digest: 'd' * 64,
        request_revision: 1, request_digest: 'a' * 64, request_kind: 'construct'
      }
      local_context = context.except(:tenant_id).merge(
        principal_id: 'process-owner-a', principal_type: :human, principal_source: :process, operation_owner: :process,
        local_operation: true, chain_id: 5, parent_id: 81, master_id: 81, relationship_id: 7, entry_binding: binding
      )
      next_input = assignment.slice(:scope_ref, :operation_id, :input_ref, :input_digest)
      allow(described_class).to receive(:task_context).and_return(local_context)
      allow(described_class).to receive(:owner).with(task_context: local_context).and_return(local_owner)
      allow(described_class).to receive(:local_owner?).with(owner: local_owner).and_return(true)
      allow(described_class).to receive(:local_bound_operation?).with(task_context: local_context).and_return(true)
      allow(local_owner).to receive(:resolve_request).and_return(admitted)
      allow(local_owner).to receive(:initial_assignment).and_return(assignment)
      expect(described_class).to receive(:native_next).with(assignment: assignment, task_context: local_context).and_return(next_input)

      result = described_class.submit(project_ref: 'project-1', request_ref: 'request-1')

      expect(result[:next]).to eq(next_input)
    end

    it 'routes an untenantized request to the local guard and refuses an absent owner identity' do
      local_owner = double('local project request owner')
      local_context = context.except(:tenant_id)
      allow(described_class).to receive(:task_context).and_return(local_context)
      allow(Legion::Extensions::Developer::Helpers::LocalProjectRequest).to receive(:local_candidate?).with(task_context: local_context).and_return(true)
      allow(described_class).to receive(:owner).with(task_context: local_context).and_return(local_owner)
      allow(local_owner).to receive(:resolve_request).and_return(success: false, reason: :owner_scope_unavailable)
      expect(described_class).not_to receive(:native_next)

      result = described_class.submit(project_ref: 'project-1', request_ref: 'request-1')

      expect(result).to eq(success: false, project_ref: 'project-1', request_ref: 'request-1', status: 'task.skipped',
                           outcome: :unavailable, reason: :owner_scope_unavailable)
    end

    it 'rejects malformed public references without touching custody' do
      expect(owner).not_to receive(:resolve_request)

      result = described_class.submit(project_ref: '', request_ref: 'request-1')

      expect(result).to include(success: false, status: 'task.skipped', outcome: :unavailable, reason: :invalid_reference)
    end
  end

  describe '.status' do
    it 'projects a declared initial assignment as pending without synthesizing a receipt' do
      expect(owner).to receive(:resolve_request).with(project_ref: 'project-1', request_ref: 'request-1', task_context: context).and_return(admitted)
      expect(owner).to receive(:initial_assignment).with(project_ref: 'project-1', request_ref: 'request-1', task_context: context)
                                                   .and_return(assignment)

      result = described_class.status(project_ref: 'project-1', request_ref: 'request-1')

      expect(result).to eq(admitted.merge(status: 'task.pending', outcome: :admitted))
      expect(result).not_to have_key(:receipt_ref)
      expect(result).not_to have_key(:receipt_digest)
    end

    it 'holds unavailable custody without inventing status' do
      allow(owner).to receive(:resolve_request).and_return(success: false, reason: :unavailable_material)

      result = described_class.status(project_ref: 'project-1', request_ref: 'request-1')

      expect(result).to eq(success: false, project_ref: 'project-1', request_ref: 'request-1', status: 'unavailable',
                           outcome: :unavailable, reason: :unavailable_material)
    end

    it 'adds a content-free admission receipt only for local custody' do
      local_owner = double('local project request owner')
      local_context = context.except(:tenant_id).merge(principal_id: 'process-owner-a', principal_type: :human,
                                                       principal_source: :process, operation_owner: :process)
      receipt = {
        schema:             1,
        request:            { id: 12, project_ref: 'project-1', request_ref: 'request-1', revision: 1, request_digest: 'a' * 64, scope_ref: 'scope-1' },
        initial_assignment: { material_id: 14, reference: 'construct-input-1', digest: 'b' * 64, byte_length: 120,
                              operation_id: 'construct-1', input_ref: 'construct-input-1', input_digest: 'b' * 64 },
        materials:          []
      }
      allow(described_class).to receive(:task_context).and_return(local_context)
      allow(Legion::Extensions::Developer::Helpers::LocalProjectRequest).to receive(:local_candidate?).with(task_context: local_context).and_return(true)
      allow(described_class).to receive(:owner).with(task_context: local_context).and_return(local_owner)
      allow(described_class).to receive(:local_owner?).with(owner: local_owner).and_return(true)
      allow(local_owner).to receive(:resolve_request).and_return(admitted)
      allow(local_owner).to receive(:initial_assignment).and_return(assignment)
      expect(local_owner).to receive(:admission_receipt).with(project_ref: 'project-1', request_ref: 'request-1', task_context: local_context)
                                                        .and_return(success: true, receipt: receipt)

      result = described_class.status(project_ref: 'project-1', request_ref: 'request-1')

      expect(result).to eq(admitted.merge(status: 'task.pending', outcome: :admitted, admission_receipt: receipt))
    end

    it 'holds local status when the content-free receipt cannot be verified' do
      local_owner = double('local project request owner')
      local_context = context.except(:tenant_id).merge(principal_id: 'process-owner-a', principal_type: :human,
                                                       principal_source: :process, operation_owner: :process)
      allow(described_class).to receive(:task_context).and_return(local_context)
      allow(Legion::Extensions::Developer::Helpers::LocalProjectRequest).to receive(:local_candidate?).with(task_context: local_context).and_return(true)
      allow(described_class).to receive(:owner).with(task_context: local_context).and_return(local_owner)
      allow(described_class).to receive(:local_owner?).with(owner: local_owner).and_return(true)
      allow(local_owner).to receive(:resolve_request).and_return(admitted)
      allow(local_owner).to receive(:initial_assignment).and_return(assignment)
      allow(local_owner).to receive(:admission_receipt).and_return(success: false, reason: :unavailable_material)

      result = described_class.status(project_ref: 'project-1', request_ref: 'request-1')

      expect(result).to eq(success: false, project_ref: 'project-1', request_ref: 'request-1', status: 'unavailable',
                           outcome: :unavailable, reason: :unavailable_material)
    end
  end

  describe '.native_next' do
    let(:binding) { { graph_revision: 'c' * 64 } }
    let(:bound_context) { context.merge(chain_id: 5, entry_binding: binding) }
    let(:manager) { double('task manager') }
    let(:proof) do
      { success: true, task_id: 81, tenant_id: 'tenant-a', chain_id: 5, entry_binding: binding, graph_revision: 'c' * 64,
        relationship: { trigger_id: 19, action_id: 27, engine: 'jsonpath', transformation: '$.results.next' } }
    end

    before do
      allow(described_class).to receive(:native_next).and_call_original
      allow(described_class).to receive(:next_manager).and_return(manager)
    end

    it 'returns only the declared input after exact native relationship proof' do
      expect(manager).to receive(:next_assignment).with(task_id: 81, function_id: 27).and_return(proof)

      result = described_class.native_next(assignment: assignment, task_context: bound_context)

      expect(result).to eq(scope_ref: 'scope-1', operation_id: 'construct-1', input_ref: 'construct-input-1', input_digest: 'b' * 64)
    end

    it 'holds the handoff when the installed relationship does not map results.next' do
      invalid = proof.merge(relationship: proof[:relationship].merge(transformation: '$.results.other'))
      expect(manager).to receive(:next_assignment).and_return(invalid)

      expect(described_class.native_next(assignment: assignment, task_context: bound_context)).to be_nil
    end
  end
end
