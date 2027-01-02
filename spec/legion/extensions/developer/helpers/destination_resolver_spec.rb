# frozen_string_literal: true

RSpec.describe Legion::Extensions::Developer::Helpers::DestinationResolver do
  let(:runner_class) { 'Legion::Extensions::Developer::Build::Runners::Construction' }
  let(:operation) { { destination: { runner_class: runner_class, function: 'construct' } } }
  let(:target) { { function_id: 71, runner_id: 70, namespace: runner_class } }

  before { stub_const('Legion::Data::Model::Function', Class.new) }

  it 'resolves an active tenant-scoped natural destination into immutable numeric identity' do
    expect(Legion::Data::Model::Function).to receive(:active_runner_function)
      .with(runner_class: runner_class, function: 'construct', tenant_id: 'tenant-a').and_return(target)

    result = described_class.resolve(
      request: { operations: { 'construct-local': operation } }, task_context: { tenant_id: 'tenant-a' }
    )

    destination = result.dig(:request, :operations, :'construct-local', :destination)
    resolution = result.dig(:request, :operations, :'construct-local', :destination_resolution)
    expect(result).to include(success: true)
    expect(destination).to eq(function_id: 71)
    expect(resolution).to include(runner_class: runner_class, function: 'construct', function_id: 71, runner_id: 70, namespace: runner_class)
    expect(resolution[:resolution_digest]).to eq(
      Legion::Extensions::Developer::Helpers::ProjectSchema.digest(
        bytes: Legion::Extensions::Developer::Helpers::ProjectSchema.bytes(value: resolution.except(:resolution_digest))
      )
    )
  end

  it 'does not query Data for an existing numeric destination' do
    expect(Legion::Data::Model::Function).not_to receive(:active_runner_function)

    result = described_class.resolve(
      request: { operations: { existing: { destination: { function_id: 71 } } } }, task_context: {}
    )

    expect(result).to include(success: true)
  end

  it 'typed-refuses a missing, inactive, or ambiguous natural destination' do
    allow(Legion::Data::Model::Function).to receive(:active_runner_function).and_return(nil)

    result = described_class.resolve(request: { operations: { 'construct-local': operation } }, task_context: {})

    expect(result).to eq(success: false, reason: :destination_unavailable)
  end
end
