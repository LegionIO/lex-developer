# frozen_string_literal: true

RSpec.describe Legion::Extensions::Developer::Build::Helpers::Observation do
  let(:arguments) { { scope_ref: 'scope-1', operation_id: 'observe-1', input_ref: 'input-1', input_digest: 'a' * 64 } }
  let(:owner) { Legion::Extensions::Developer::Helpers::ProjectRequest }
  let(:source) { "class Example\n  def value\n    1\n  end\nend\n" }
  let(:public_input) { '{"value":1}' }
  let(:assignment) do
    {
      action: 'observe', destination: { function_id: 18 }, project_ref: 'project-1', request_ref: 'request-1', request_revision: 1,
      request_digest: 'b' * 64, public_input_ref: 'public-input-1', public_input_digest: Digest::SHA256.hexdigest(public_input),
      runtime: { adapter: 'ruby' },
      exec_manifest: { entries: [{ path: 'lib/example.rb', material_ref: 'source-1', role: 'source', mode: '100644',
                                   byte_length: source.bytesize, sha256: Digest::SHA256.hexdigest(source) }] },
      outputs: { observation: { reference: 'observation-1', role: 'observation', max_bytes: 10_000, expected_absence: true } }
    }
  end
  let(:observation) { { status: 'completed', execution: { started: true }, output: { value: 2 } } }
  let(:observed) { { success: true, status: 'observed', observation: observation, execution: observation[:execution] } }
  let(:observation_bytes) { Legion::JSON.dump(observed) }
  let(:acknowledgement) do
    { success: true, reference: 'observation-1', digest: Digest::SHA256.hexdigest(observation_bytes), byte_length: observation_bytes.bytesize }
  end
  let(:receipt) { { reference: 'effect-observation-1', digest: 'c' * 64, payload: { observed_result: acknowledgement } } }

  around do |example|
    prior = Thread.current[:legion_context]
    Thread.current[:legion_context] = { tenant_id: 'tenant-1', task_id: 9, master_id: 9 }
    example.run
  ensure
    Thread.current[:legion_context] = prior
  end

  before do
    allow(Legion::Extensions::Developer::Build).to receive(:enabled?).and_return(true)
    allow(owner).to receive(:resolve_assignment).and_return(success: true, assignment: assignment)
    allow(owner).to receive(:effect).and_return(success: true, state: :absent)
    allow(owner).to receive(:commit_effect).and_return(
      { success: true, state: :admitted, generation: 1, transition_digest: 'd' * 64 },
      { success: true, state: :submitted, generation: 2, transition_digest: 'e' * 64 },
      { success: true, state: :completed, generation: 3, transition_digest: 'f' * 64, receipt: receipt }
    )
    allow(owner).to receive(:commit_material).and_return(acknowledgement)
    allow(owner).to receive(:read_material) do |reference:, **|
      case reference
      when 'source-1' then { success: true, material: source }
      when 'public-input-1' then { success: true, material: public_input }
      else acknowledgement.merge(material: observation_bytes)
      end
    end
    public_call = instance_double(Legion::Extensions::Exec::Helpers::PublicCall)
    allow(Legion::Extensions::Exec::Helpers::PublicCall).to receive(:new).and_return(public_call)
    allow(public_call).to receive(:call_manifest).and_return(observed)
  end

  it 'persists an observation only after the public Exec call reports success' do
    result = described_class.new(**arguments).observe

    expect(owner).to have_received(:commit_material).with(hash_including(bytes: observation_bytes))
    expect(Legion::Extensions::Exec::Helpers::PublicCall.new).to have_received(:call_manifest).with(
      hash_including(manifest: hash_including(entries: [hash_excluding(:material_ref)]))
    )
    expect(result).to include(success: true, status: 'task.completed', outcome: :observed,
                              observation_ref: 'observation-1', observation_digest: acknowledgement[:digest], effect: receipt)
  end

  context 'with a declared Python runtime' do
    let(:assignment) { super().merge(runtime: { adapter: 'python', version: '3.12' }) }

    it 'uses the existing pinned Python Exec helper instead of the Ruby helper' do
      python_call = instance_double(Legion::Extensions::Exec::Helpers::PublicPythonCall)
      allow(Legion::Extensions::Exec::Helpers::PublicPythonCall).to receive(:new).and_return(python_call)
      allow(python_call).to receive(:call_manifest).and_return(observed)

      result = described_class.new(**arguments).observe

      expect(result).to include(success: true, outcome: :observed)
      expect(python_call).to have_received(:call_manifest).with(
        manifest: hash_including(entries: be_an(Array)), runtime: { adapter: 'python', version: '3.12' }, public_input: public_input,
        input_digest: Digest::SHA256.hexdigest(public_input)
      )
    end
  end
end
