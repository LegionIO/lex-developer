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
end
