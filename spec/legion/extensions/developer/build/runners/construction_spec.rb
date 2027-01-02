# frozen_string_literal: true

RSpec.describe Legion::Extensions::Developer::Build::Runners::Construction do
  let(:arguments) do
    { scope_ref: 'scope-1', operation_id: 'construct-1', input_ref: 'input-1', input_digest: 'a' * 64 }
  end

  %i[construct observe].each do |operation|
    it "holds #{operation} without resolving custody while the build workflow is disabled" do
      allow(Legion::Extensions::Developer).to receive(:build_enabled?).and_return(false)
      expect(Legion::Extensions::Developer::Build::Helpers::Assignment).not_to receive(:resolve)

      result = described_class.public_send(operation, **arguments)

      expect(result).to include(success: false, status: 'task.skipped', outcome: :unavailable, reason: :workflow_unavailable)
    end
  end

  it 'declares the policy and terminal-selection facts emitted by construct' do
    outputs = described_class.definition_for(:construct).fetch(:outputs)

    expect(outputs).to include(
      construction_policy: { type: :string, nullable: true, persist: true }, terminal_selection: { type: :string, nullable: true, persist: true },
      terminal_selection_ref: { type: :string, nullable: true, persist: true }, terminal_selection_digest: { type: :string, nullable: true, persist: true }
    )
  end
end
