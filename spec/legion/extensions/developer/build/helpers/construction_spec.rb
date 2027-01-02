# frozen_string_literal: true

RSpec.describe Legion::Extensions::Developer::Build::Helpers::Construction do
  let(:arguments) { { scope_ref: 'scope-1', operation_id: 'construct-1', input_ref: 'input-1', input_digest: 'a' * 64 } }
  let(:owner) { Legion::Extensions::Developer::Helpers::ProjectRequest }
  let(:source) { "class Example\n  def value\n    1\n  end\nend\n" }
  let(:revised) { "class Example\n  def value\n    2\n  end\nend\n" }
  let(:assignment) do
    {
      action: 'construct', destination: { function_id: 17 }, project_ref: 'project-1', request_ref: 'request-1',
      request_revision: 1, request_digest: 'b' * 64, construction_policy: 'artifact_only',
      outputs: { candidate: { reference: 'candidate-1', role: 'candidate', max_bytes: 10_000, expected_absence: true } }
    }
  end
  let(:request) do
    {
      source_manifest: { source_set_digest: 'c' * 64, entries: [{ path: 'lib/example.rb', material_ref: 'source-1', role: 'source',
                                                                    byte_length: source.bytesize, sha256: Digest::SHA256.hexdigest(source) }] },
      permitted_edits: [{ action: 'replace', path: 'lib/example.rb', prior_digest: Digest::SHA256.hexdigest(source) }], strategy: {}
    }
  end
  let(:candidate) do
    {
      schema: 1, claim: 'project_candidate', project_ref: 'project-1', request_ref: 'request-1', request_revision: 1,
      request_digest: 'b' * 64, scope_ref: 'scope-1', operation_id: 'construct-1', source_set_digest: 'c' * 64,
      sources: { 'lib/example.rb' => revised }, manifest: { 'lib/example.rb' => { byte_length: revised.bytesize, sha256: Digest::SHA256.hexdigest(revised) } },
      diff: [{ path: 'lib/example.rb', before: source, after: revised }], affected_paths: ['lib/example.rb']
    }
  end
  let(:candidate_bytes) { Legion::Extensions::Developer::Helpers::ProjectSchema.bytes(value: candidate) }
  let(:acknowledgement) { { success: true, reference: 'candidate-1', digest: Digest::SHA256.hexdigest(candidate_bytes), byte_length: candidate_bytes.bytesize } }
  let(:receipt) do
    {
      reference: 'effect-1', digest: 'd' * 64,
      payload: { observed_result: acknowledgement }
    }
  end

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
    allow(owner).to receive(:resolve_request).and_return(success: true, request: request)
    allow(owner).to receive(:effect).and_return(success: true, state: :absent)
    allow(owner).to receive(:commit_effect).and_return(
      { success: true, state: :admitted, generation: 1, transition_digest: 'e' * 64 },
      { success: true, state: :submitted, generation: 2, transition_digest: 'f' * 64 },
      { success: true, state: :completed, generation: 3, transition_digest: 'g' * 64, receipt: receipt }
    )
    allow(owner).to receive(:commit_material).and_return(acknowledgement)
    allow(owner).to receive(:read_material) do |reference:, **|
      reference == 'source-1' ? { success: true, material: source } : acknowledgement.merge(material: candidate_bytes)
    end
    allow(Legion::Extensions::Developer::Build::Helpers::RubyAdapter).to receive(:inspect_project).and_return(success: true)
    allow(Legion::Extensions::Developer::Build::Helpers::RubyAdapter).to receive(:apply).and_return(
      success: true, sources: { 'lib/example.rb' => revised }, manifest: candidate[:manifest], diff: candidate[:diff], affected_paths: ['lib/example.rb']
    )
  end

  it 'commits the declared candidate and terminal material receipt without a successor' do
    proposal = { format: 'whole_file', edits: candidate[:diff] }

    result = described_class.new(**arguments, proposal: proposal).construct

    expect(result).to include(success: true, status: 'task.completed', outcome: :constructed,
                              candidate_ref: 'candidate-1', candidate_digest: acknowledgement[:digest], effect: receipt,
                              construction_policy: 'artifact_only')
    expect(result).not_to have_key(:next)
  end

  it 'requires a real frozen evaluator before independently assessed work performs any effect' do
    allow(owner).to receive(:resolve_assignment).and_return(success: true, assignment: assignment.merge(construction_policy: 'independently_assessed'))
    expect(owner).not_to receive(:commit_effect)
    expect(Legion::Extensions::Developer::Build::Helpers::Authoring).not_to receive(:generate)

    expect(described_class.new(**arguments).construct).to include(success: false, status: 'task.skipped', reason: :evaluator_unavailable)
  end

  context 'with a selected optional Factory terminal' do
    let(:selection) do
      { target: 'factory_receipt', next_stage: 'factory-receipt-1', assessment_ref: 'assessment-1', assessment_digest: 'f' * 64 }
    end
    let(:selection_document) do
      {
        schema: 1, claim: 'terminal_selection', project_ref: 'project-1', request_ref: 'request-1', request_revision: 1,
        request_digest: 'b' * 64, scope_ref: 'scope-1', construction_policy: 'artifact_only', candidate_ref: 'candidate-1',
        candidate_digest: acknowledgement[:digest], target: 'factory_receipt', next_stage: 'factory-receipt-1',
        assessment_ref: 'assessment-1', assessment_digest: 'f' * 64
      }
    end
    let(:selection_bytes) { Legion::Extensions::Developer::Helpers::ProjectSchema.bytes(value: selection_document) }
    let(:selection_acknowledgement) do
      { success: true, reference: 'selection-1', digest: Digest::SHA256.hexdigest(selection_bytes), byte_length: selection_bytes.bytesize }
    end
    let(:assignment) do
      super().merge(next_stage: 'factory-receipt-1', terminal_selection: selection,
                    outputs: super()[:outputs].merge(terminal_selection: { reference: 'selection-1', role: 'terminal_selection', max_bytes: 10_000,
                                                                             expected_absence: true }))
    end

    before do
      allow(owner).to receive(:commit_material).and_return(acknowledgement, selection_acknowledgement)
    end

    it 'refuses an invalid selector before any model or material effect' do
      allow(owner).to receive(:resolve_assignment).and_return(success: true, assignment: assignment.merge(terminal_selection: { target: 'unknown' }))
      expect(owner).not_to receive(:commit_effect)
      expect(owner).not_to receive(:commit_material)
      expect(Legion::Extensions::Developer::Build::Helpers::Authoring).not_to receive(:generate)

      expect(described_class.new(**arguments).construct).to include(success: false, status: 'task.skipped',
                                                                    reason: :terminal_selection_contract_unavailable)
    end

    it 'commits the immutable selection fact without invoking Factory' do
      proposal = { format: 'whole_file', edits: candidate[:diff] }

      result = described_class.new(**arguments, proposal: proposal).construct

      expect(result).to include(success: false, status: 'task.skipped', effect: receipt,
                                terminal_selection: 'factory_receipt', terminal_selection_ref: 'selection-1',
                                terminal_selection_digest: selection_acknowledgement[:digest], reason: :invalid_manifest)
    end
  end
end
