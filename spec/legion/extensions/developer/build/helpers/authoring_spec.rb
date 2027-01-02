# frozen_string_literal: true

RSpec.describe Legion::Extensions::Developer::Build::Helpers::Authoring do
  let(:source) { "VALUE = 'context bytes'\n" }
  let(:context) do
    {
      docs: {}, file_tree: ['lib/example.rb'],
      relevant_files: [{ path: 'producer:example', source: source, sha256: Digest::SHA256.hexdigest(source) }]
    }
  end
  let(:consumption) do
    { schema: 1, state: :offered, items: [{ label: 'producer:example', reference: 'context-1', digest: Digest::SHA256.hexdigest(source) }] }
  end
  let(:work_item) { { title: 'Construct an artifact', plan: { approach: 'replace one file', test_strategy: 'none' } } }
  let(:policy) { { legal_edits: [], strategy: {}, thinking: {} } }
  let(:content) { '{"format":"whole_file","edits":[]}' }

  def response(audit:)
    DeveloperModelFixture::Reply.new(
      message: { content: content }, routing: { model: 'stub-model', provider: 'stub-provider' }, audit: audit, request_id: 'request-1'
    )
  end

  it 'uses the public native chat entry with automatic tools and no pinned model or provider' do
    expect(Legion::LLM).to receive(:chat).with(hash_including(
                                                 message: be_a(String), tools: nil, intent: { capability: :moderate },
                                                 agent: be_a(Hash), tracing: {}, thinking: {}
                                               )).and_return(response(audit: {}))

    expect(described_class.generate(work_item: work_item, context: context, policy: policy)).to include(success: true)
  end

  it 'retains exact canonical context evidence while keeping submission conformance unknown' do
    offered = Legion::Extensions::Developer::Helpers::PromptBuilder.construction_prompt_document(
      work_item: work_item, context: context, legal_edits: [], strategy: {}
    )
    final_text = "system prefix\n#{offered[:prompt]}"
    field = { path: [:messages, 0, :content], bytes: final_text.bytesize, sha256: Digest::SHA256.hexdigest(final_text), encoding: 'UTF-8' }
    audit = {
      effective_input: [
        {
          request_id: 'request-1', execution_id: 'execution-1', attempt: 1, tool_round: 0, outcome: :callable_completed,
          material: { messages: [{ content: final_text }] }, text_fields: [field]
        }
      ]
    }
    allow(Legion::LLM).to receive(:chat).and_return(response(audit: audit))

    result = described_class.generate(work_item: work_item, context: context, policy: policy, consumption: consumption)

    expect(result).to include(success: true, content: content)
    expect(result[:consumed_context]).to include(state: :unknown, reason: :submission_conformance_unavailable, request_id: 'request-1')
    expect(result[:consumed_context].dig(:effective_input, :ranges, 0)).to include(path: 'producer:example', sha256: Digest::SHA256.hexdigest(source))
  end

  it 'records a replay without fresh consumption when the effective attempt is a cache replay' do
    audit = { effective_input: [{ request_id: 'request-1', outcome: :cache_replay }] }
    allow(Legion::LLM).to receive(:chat).and_return(response(audit: audit))

    result = described_class.generate(work_item: work_item, context: context, policy: policy, consumption: consumption)

    expect(result[:consumed_context]).to include(state: :replayed, reason: :cache_replay)
  end
  it 'does not accept a false encoding declaration as exact context evidence' do
    text = 'source'
    field = { bytes: text.bytesize, sha256: Digest::SHA256.hexdigest(text), encoding: 'ASCII-8BIT' }

    expect(described_class.valid_effective_field?(field: field, text: text)).to be(false)
  end
end
