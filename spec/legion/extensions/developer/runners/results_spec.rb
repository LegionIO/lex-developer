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

  context 'with a declared candidate and result output' do
    let(:owner) { Legion::Extensions::Developer::Helpers::ProjectRequest }
    let(:candidate) { { schema: 1, claim: 'project_candidate', manifest: { 'lib/example.rb' => { sha256: 'b' * 64 } } } }
    let(:candidate_bytes) { Legion::Extensions::Developer::Helpers::ProjectSchema.bytes(value: candidate) }
    let(:candidate_digest) { Digest::SHA256.hexdigest(candidate_bytes) }
    let(:result_document) do
      {
        schema: 1, claim: 'technical_result', outcome: 'constructed', project_ref: 'project-1', request_ref: 'request-1',
        request_revision: 1, request_digest: 'b' * 64, scope_ref: 'scope-1', operation_id: 'results-1',
        candidate_ref: 'candidate-1', candidate_digest: candidate_digest, candidate_manifest: candidate[:manifest]
      }
    end
    let(:result_bytes) { Legion::Extensions::Developer::Helpers::ProjectSchema.bytes(value: result_document) }
    let(:acknowledgement) { { success: true, reference: 'result-1', digest: Digest::SHA256.hexdigest(result_bytes), byte_length: result_bytes.bytesize } }
    let(:receipt) { { reference: 'effect-result-1', digest: 'c' * 64, payload: { observed_result: acknowledgement } } }
    let(:assignment) do
      {
        action: 'result', destination: { function_id: 19 }, project_ref: 'project-1', request_ref: 'request-1', request_revision: 1,
        request_digest: 'b' * 64, candidate_ref: 'candidate-1', candidate_digest: candidate_digest,
        outputs: { result: { reference: 'result-1', role: 'result', max_bytes: 10_000, expected_absence: true } }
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
      allow(Legion::Extensions::Developer).to receive(:build_enabled?).and_return(true)
      allow(owner).to receive(:resolve_assignment).and_return(success: true, assignment: assignment)
      allow(owner).to receive(:effect).and_return(success: true, state: :absent)
      allow(owner).to receive(:commit_effect).and_return(
        { success: true, state: :admitted, generation: 1, transition_digest: 'd' * 64 },
        { success: true, state: :submitted, generation: 2, transition_digest: 'e' * 64 },
        { success: true, state: :completed, generation: 3, transition_digest: 'f' * 64, receipt: receipt }
      )
      allow(owner).to receive(:commit_material).and_return(acknowledgement)
      allow(owner).to receive(:read_material) do |reference:, **|
        reference == 'candidate-1' ? { success: true, material: candidate_bytes } : acknowledgement.merge(material: result_bytes)
      end
    end

    it 'records one terminal technical receipt from the declared candidate' do
      result = described_class.record(**arguments)

      expect(result).to include(success: true, status: 'task.completed', outcome: :constructed,
                                receipt_ref: 'result-1', receipt_digest: acknowledgement[:digest], effect: receipt)
    end

    context 'with a selected Factory receipt' do
      let(:factory_receipt) do
        {
          schema: 1, claim: 'factory_receipt', project_report_ref: 'report-1', project_report_digest: 'e' * 64,
          coverage: { covered: 1, total: 1 }
        }
      end
      let(:factory_bytes) { Legion::Extensions::Developer::Helpers::ProjectSchema.bytes(value: factory_receipt) }
      let(:factory_digest) { Digest::SHA256.hexdigest(factory_bytes) }
      let(:terminal_selection) do
        {
          schema: 1, claim: 'terminal_selection', target: 'factory_receipt', candidate_ref: 'candidate-1', candidate_digest: candidate_digest,
          project_ref: 'project-1', request_ref: 'request-1', request_revision: 1, request_digest: 'b' * 64, scope_ref: 'scope-1',
          next_stage: 'factory-receipt-1'
        }
      end
      let(:terminal_selection_bytes) { Legion::Extensions::Developer::Helpers::ProjectSchema.bytes(value: terminal_selection) }
      let(:terminal_selection_digest) { Digest::SHA256.hexdigest(terminal_selection_bytes) }
      let(:assignment) do
        super().merge(terminal_selection: 'factory_receipt', terminal_selection_ref: 'selection-1', terminal_selection_digest: terminal_selection_digest,
                      factory_receipt_ref: 'factory-receipt-1', factory_receipt_digest: factory_digest)
      end
      let(:result_document) do
        super().merge(terminal_selection: 'factory_receipt', terminal_selection_ref: 'selection-1', terminal_selection_digest: terminal_selection_digest,
                      factory_receipt_ref: 'factory-receipt-1', factory_receipt_digest: factory_digest,
                      project_report_ref: 'report-1', project_report_digest: 'e' * 64, coverage: { covered: 1, total: 1 })
      end

      before do
        allow(owner).to receive(:resolve_request).and_return(success: true, request: {})
        recorded = instance_double(Legion::Extensions::Developer::Helpers::RecordedMaterial)
        allow(Legion::Extensions::Developer::Helpers::RecordedMaterial).to receive(:new).and_return(recorded)
        allow(recorded).to receive(:read).with(reference: 'factory-receipt-1', digest: factory_digest,
                                               role: 'factory_receipt', action: 'factory_receipt').and_return(artifact: factory_receipt)
        allow(owner).to receive(:read_material) do |reference:, **|
          case reference
          when 'candidate-1' then { success: true, material: candidate_bytes }
          when 'selection-1' then { success: true, material: terminal_selection_bytes }
          when 'factory-receipt-1' then { success: true, material: factory_bytes }
          else acknowledgement.merge(material: result_bytes)
          end
        end
      end

      it 'preserves the selected Factory receipt and report lineage' do
        result = described_class.record(**arguments)

        expect(result).to include(terminal_selection: 'factory_receipt', terminal_selection_ref: 'selection-1',
                                  terminal_selection_digest: terminal_selection_digest, factory_receipt_ref: 'factory-receipt-1',
                                  factory_receipt_digest: factory_digest,
                                  project_report_ref: 'report-1', project_report_digest: 'e' * 64, coverage: { covered: 1, total: 1 })
      end
    end
  end
end
