# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Developer::Runners::Verification do
  let(:arguments) do
    {
      scope_ref: 'verification-scope', operation_id: 'verify-project', input_ref: 'verify-input', input_digest: 'a' * 64,
      producer_result: { success: true, status: :observed }
    }
  end

  it 'declares the registered four-reference report-recording surface' do
    definition = described_class.definition_for(:record)

    expect(definition).to include(remote_invocable: true, mcp_exposed: false, idempotent: true)
    expect(definition[:inputs].keys).to eq(%i[scope_ref operation_id input_ref input_digest producer_result])
  end

  it 'delegates report custody to the Developer-owned helper' do
    helper = instance_double(Legion::Extensions::Developer::Helpers::Verification, record: { success: true, status: 'task.completed' })
    expect(Legion::Extensions::Developer::Helpers::Verification).to receive(:new).with(**arguments).and_return(helper)

    expect(described_class.record(**arguments)).to eq(success: true, status: 'task.completed')
  end
  context 'without an original approved workspace source' do
    let(:owner) { Legion::Extensions::Developer::Helpers::LocalProjectRequest }
    let(:context) do
      { task_id: 81, function_id: 19, principal_id: 'process-owner-a', principal_type: :human,
        principal_source: :process, operation_owner: :process }
    end
    let(:slot) { { reference: 'verification-1', role: 'project_verification', max_bytes: 65_536, expected_absence: true } }
    let(:assignment) { { action: 'verify', destination: { function_id: 19 }, outputs: { project_verification: slot } } }

    around do |example|
      previous = Thread.current[:legion_context]
      Thread.current[:legion_context] = context
      example.run
    ensure
      Thread.current[:legion_context] = previous
    end

    before do
      allow(Legion::Extensions::Developer).to receive(:build_enabled?).and_return(true)
      allow(owner).to receive(:resolve_assignment).and_return(success: true, assignment: assignment)
      allow(owner).to receive(:effect).and_return(success: true, state: :absent)
      expect(owner).not_to receive(:commit_effect)
      expect(Legion::Extensions::Exec::Helpers::ProjectVerification).not_to receive(:new)
    end

    it 'does not qualify a caller-supplied report or launch any checks' do
      expect(described_class.record(**arguments)).to include(success: false, status: 'task.skipped', reason: :verification_workspace_unavailable)
    end

    it 'retains an old receipt but cannot promote missing producer source on replay' do
      receipt = { reference: 'old-effect', digest: 'c' * 64,
                  payload: { observed_result: { success: true, reference: slot[:reference], digest: 'd' * 64, byte_length: 10 } } }
      allow(owner).to receive(:effect).and_return(success: true, state: :completed, receipt: receipt)

      expect(described_class.record(**arguments)).to include(success: false, reason: :verification_producer_unverified, effect: receipt)
    end
  end
end
