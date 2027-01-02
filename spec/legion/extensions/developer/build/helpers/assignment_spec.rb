# frozen_string_literal: true

RSpec.describe Legion::Extensions::Developer::Build::Helpers::Assignment do
  let(:owner) { Legion::Extensions::Developer::Helpers::ProjectRequest }
  let(:context_bytes) { "def sibling_api(value):\n    return value\n" }
  let(:context_digest) { Digest::SHA256.hexdigest(context_bytes) }
  let(:adapter) do
    {
      ref: 'adapter-python-1', revision: 1, name: 'python', roots: ['src'], runtime_ref: 'cpython-3.12',
      entry: 'src/example/main.py', callable: 'example.main:value', convention: 'package', dependencies: []
    }
  end
  let(:assignment) do
    {
      adapter_ref: adapter[:ref], adapter_revision: adapter[:revision], adapter: adapter,
      context: {
        schema: 1, required: false, max_bytes: 1024,
        items: [
          {
            label: 'producer:sibling-api', reference: 'context-1', digest: context_digest, byte_length: context_bytes.bytesize, role: 'context',
            lineage: { producer: 'ordinary-producer', task_id: 9, output_ref: 'output-1', output_digest: 'b' * 64 }
          }
        ]
      }
    }
  end
  let(:arguments) { { scope_ref: 'scope-1', operation_id: 'construct-1', input_ref: 'input-1', input_digest: 'a' * 64, action: 'construct' } }

  before do
    allow(owner).to receive(:resolve_assignment).and_return(success: true, assignment: assignment)
    allow(owner).to receive(:read_material).and_return(success: true, material: context_bytes)
  end

  it 'selects the explicit Python adapter and reads context through the declared material API' do
    result = described_class.resolve(**arguments, task_context: { tenant_id: 'tenant-a' })

    expect(result).to include(success: true, adapter: Legion::Extensions::Developer::Build::Helpers::PythonAdapter, adapter_name: 'python')
    expect(result[:ordinary_context][:relevant_files]).to eq(
      [{ path: 'producer:sibling-api', source: context_bytes, sha256: context_digest }]
    )
    expect(result[:ordinary_context].dig(:consumption, :items, 0)).to include(reference: 'context-1', digest: context_digest)
    expect(result[:ordinary_context].dig(:consumption, :items, 0)[:lineage]).to include(producer: 'ordinary-producer', output_ref: 'output-1')
    expect(owner).to have_received(:read_material).with(
      scope_ref: 'scope-1', operation_id: 'construct-1', reference: 'context-1', digest: context_digest,
      role: 'context', task_context: { tenant_id: 'tenant-a' }
    )
  end

  it 'preserves legacy Ruby selection when no adapter declaration exists' do
    result = described_class.select_adapter(assignment: { construction_policy: 'artifact_only' })

    expect(result).to include(success: true, adapter: Legion::Extensions::Developer::Build::Helpers::RubyAdapter, name: 'ruby')
    expect(result[:contract]).to include(legacy: true)
  end

  it 'returns adapter_unavailable for an explicit unknown adapter' do
    result = described_class.select_adapter(
      assignment: { adapter_ref: 'adapter-unknown', adapter_revision: 1, adapter: { ref: 'adapter-unknown', revision: 1, name: 'unknown' } }
    )

    expect(result).to eq(success: false, reason: :adapter_unavailable)
  end

  it 'fails closed when declared context bytes do not match their digest' do
    allow(owner).to receive(:read_material).and_return(success: true, material: 'different')

    expect(described_class.resolve(**arguments, task_context: { tenant_id: 'tenant-a' })).to include(success: false, reason: :digest_mismatch)
  end
end
