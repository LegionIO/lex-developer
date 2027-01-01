# frozen_string_literal: true

RSpec.describe Legion::Extensions::Developer::Runners::Results do
  let(:arguments) do
    { scope_ref: 'scope-1', operation_id: 'results-1', input_ref: 'input-1', input_digest: 'a' * 64 }
  end

  it 'holds without resolving custody while the build workflow is disabled' do
    allow(Legion::Extensions::Developer).to receive(:build_enabled?).and_return(false)
    expect(Legion::Extensions::Developer::Build::Helpers::Assignment).not_to receive(:resolve)

    result = described_class.record(**arguments)

    expect(result).to include(success: false, status: 'task.skipped', outcome: :unavailable, reason: :workflow_unavailable)
  end
end
