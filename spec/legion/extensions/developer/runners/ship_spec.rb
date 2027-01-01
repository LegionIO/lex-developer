# frozen_string_literal: true

RSpec.describe Legion::Extensions::Developer::Runners::Ship do
  let(:runner) { Module.new { extend Legion::Extensions::Developer::Runners::Ship } }

  let(:work_item) do
    {
      work_item_id: 'uuid-ship-001',
      repo_url:     'https://github.com/LegionIO/lex-exec.git',
      source:       'github',
      source_ref:   'LegionIO/lex-exec#42',
      title:        'Fix sandbox timeout on macOS',
      description:  'The exec sandbox times out after 30s',
      repo:         { owner: 'LegionIO', name: 'lex-exec', default_branch: 'main', language: 'ruby' },
      config:       {
        priority:   :medium,
        complexity: :moderate_feature,
        escalation: { on_max_iterations: :human, consent_domain: 'fleet.shipping' }
      },
      pipeline:     {
        stage:            'validated',
        trace:            [
          { stage: 'assessor', node: 'test', started_at: '2026-04-12T00:00:00Z',
            completed_at: '2026-04-12T00:00:01Z' },
          { stage: 'developer', node: 'test', started_at: '2026-04-12T00:00:02Z',
            completed_at: '2026-04-12T00:00:03Z' },
          { stage: 'validator', node: 'test', started_at: '2026-04-12T00:00:04Z',
            completed_at: '2026-04-12T00:00:05Z' }
        ],
        attempt:          0,
        feedback_history: [],
        plan:             { approach: 'Fix timeout' },
        changes:          ['lib/sandbox.rb', 'spec/sandbox_spec.rb'],
        review_result:    { verdict: 'approved', score: 0.92 },
        pr_number:        99,
        branch_name:      'fleet/fix-lex-exec-42',
        context_ref:      'fleet:context:uuid-ship-001'
      }
    }
  end

  before do
    allow(Legion::Extensions::Audit::Runners::Audit).to receive(:write).and_return(success: true, audit_id: 1, record_hash: 'a' * 64)
    allow(Legion::Extensions::Audit::Runners::ApprovalQueue).to receive(:submit).and_return(success: true, approval_id: 1, status: 'pending')
    transport = Faraday.new(url: 'https://api.github.com') do |connection|
      connection.request :json
      connection.response :json, content_type: /\bjson$/
      connection.adapter :test do |stubs|
        stubs.get('/repos/LegionIO/lex-exec/pulls/99') { [200, { 'Content-Type' => 'application/json' }, '{"node_id":"PR-fixture-99"}'] }
        stubs.post('/graphql') do
          [200, { 'Content-Type' => 'application/json' }, '{"data":{"markPullRequestAsReady":{"pullRequest":{"id":"PR-fixture-99","isDraft":false}}}}']
        end
        stubs.post('/repos/LegionIO/lex-exec/issues/42/labels') do
          [200, { 'Content-Type' => 'application/json' }, Legion::JSON.dump(@labels_fixture || [{ name: 'fleet:pr-open' }, { name: 'fleet:attempt-0' }])]
        end
        stubs.post('/repos/LegionIO/lex-exec/issues/42/comments') { [201, { 'Content-Type' => 'application/json' }, Legion::JSON.dump(@comment_fixture || { id: 7 })] }
      end
    end
    @shipping_transport = transport
    allow(Legion::Extensions::Github::Client).to receive(:new).and_wrap_original do |original, **opts|
      client = original.call(**opts)
      allow(client).to receive_messages(connection: @shipping_transport, graphql_connection: @shipping_transport)
      client
    end
  end

  describe '#finalize' do
    it 'rejects an escaping native task identity before consent, provider or cleanup effects' do
      expect(Legion::Extensions::Github::Client).not_to receive(:new)
      expect do
        runner.finalize(work_item: work_item.merge(task_id: '../outside'))
      end.to raise_error(ArgumentError, 'workspace identifier must be one normalized relative path component')
      expect(Legion::Extensions::Audit::Runners::ApprovalQueue).not_to have_received(:submit)
      expect(Legion::Extensions::Audit::Runners::Audit).not_to have_received(:write)
      expect(Legion::Extensions::Exec::Helpers::Worktree).not_to have_received(:remove)
    end

    it 'returns success' do
      result = runner.finalize(work_item: work_item)
      expect(result[:success]).to be true
    end

    it 'sets pipeline stage to shipped' do
      result = runner.finalize(work_item: work_item)
      expect(result[:work_item][:pipeline][:stage]).to eq('shipped')
    end

    it 'adds a trace entry for ship' do
      result = runner.finalize(work_item: work_item)
      trace = result[:work_item][:pipeline][:trace]
      expect(trace.last[:stage]).to eq('ship')
    end

    it 'clears Redis refs on completion' do
      Legion::Cache.set("fleet:payload:#{work_item[:work_item_id]}", 'data', async: false)
      Legion::Cache.set("fleet:context:#{work_item[:work_item_id]}", 'data', async: false)
      Legion::Cache.set("fleet:worktree:#{work_item[:work_item_id]}", 'fleet/fix-lex-exec-42', async: false)
      runner.finalize(work_item: work_item)
      expect(Legion::Cache.get("fleet:payload:#{work_item[:work_item_id]}")).to be_nil
      expect(Legion::Cache.get("fleet:context:#{work_item[:work_item_id]}")).to be_nil
      expect(Legion::Cache.get("fleet:worktree:#{work_item[:work_item_id]}")).to be_nil
    end

    it 'clears dedup cache' do
      fp = Digest::SHA256.hexdigest("#{work_item[:source]}:#{work_item[:source_ref]}:#{work_item[:title]}")
      Legion::Cache.set("fleet:active:#{fp}", '1', async: false)
      runner.finalize(work_item: work_item)
      expect(Legion::Cache.get("fleet:active:#{fp}")).to be_nil
    end

    it 'preserves local custody and refuses an unknown publication without repeating it' do
      @shipping_transport = Faraday.new(url: 'https://api.github.com') do |connection|
        connection.request :json
        connection.response :json, content_type: /\bjson$/
        connection.adapter :test do |stubs|
          stubs.get('/repos/LegionIO/lex-exec/pulls/99') { [200, { 'Content-Type' => 'application/json' }, '{"node_id":"PR-fixture-99"}'] }
          stubs.post('/graphql') { [200, { 'Content-Type' => 'application/json' }, '{"errors":[{"message":"synthetic refusal"}]}'] }
        end
      end
      result = runner.finalize(work_item: work_item)
      expect(result).to include(success: false, error: :pr_ready_unverified, uncertain: true)
      expect(result.dig(:work_item, :pipeline, :stage)).to eq('shipping_uncertain')
      expect(Legion::Extensions::Exec::Helpers::Worktree).not_to have_received(:remove)
      expect(Legion::Extensions::Audit::Runners::Audit).not_to have_received(:write)
      expect(runner.finalize(work_item: result[:work_item])).to include(error: :shipping_reconciliation_required)
    end

    it 'keeps Audit optional for a caller that has not selected it' do
      hide_const('Legion::Extensions::Audit::Runners::Audit')
      expect(runner.finalize(work_item: work_item)).to include(success: true)
    end

    it 'holds mismatched source ownership before any provider access' do
      expect(Legion::Extensions::Github::Client).not_to receive(:new)
      result = runner.finalize(work_item: work_item.merge(repo_url: 'https://enterprise.example/LegionIO/lex-exec.git'))
      expect(result).to include(success: false, error: :unsupported_github_source)
      expect(Legion::Extensions::Exec::Helpers::Worktree).not_to have_received(:remove)
    end

    it 'preserves custody when the native label result is incomplete' do
      @labels_fixture = []
      result = runner.finalize(work_item: work_item)
      expect(result).to include(success: false, error: :labels_unverified, uncertain: true)
      expect(Legion::Extensions::Exec::Helpers::Worktree).not_to have_received(:remove)
      expect(Legion::Extensions::Audit::Runners::Audit).not_to have_received(:write)
    end

    it 'preserves custody when the native comment result is incomplete' do
      @comment_fixture = {}
      result = runner.finalize(work_item: work_item)
      expect(result).to include(success: false, error: :comment_unverified, uncertain: true)
      expect(Legion::Extensions::Exec::Helpers::Worktree).not_to have_received(:remove)
    end

    it 'requires the selected actual Audit result before cleanup' do
      allow(Legion::Extensions::Audit::Runners::Audit).to receive(:write).and_return(success: false)
      result = runner.finalize(work_item: work_item)
      expect(result).to include(success: false, error: :audit_unverified, uncertain: true)
      expect(Legion::Extensions::Exec::Helpers::Worktree).not_to have_received(:remove)
    end

    it 'holds a selected Audit storage interruption without repeating known publication' do
      allow(Legion::Extensions::Audit::Runners::Audit).to receive(:write).and_raise(Sequel::DatabaseError, 'synthetic store unavailable')
      result = runner.finalize(work_item: work_item)
      expect(result).to include(success: false, error: :shipping_uncertain, uncertain: true)
      expect(Legion::Extensions::Exec::Helpers::Worktree).not_to have_received(:remove)
      expect(runner.finalize(work_item: result[:work_item])).to include(error: :shipping_reconciliation_required)
    end

    [
      [{ tier: :autonomous, allowed: false }, :consent_denied],
      [{ tier: :act_notify, allowed: false, needs_notify: true }, :consent_notification_required],
      [{ allowed: true }, :consent_unverified],
      [nil, :consent_unverified],
      [{ tier: :autonomous }, :consent_unverified],
      [{ tier: :act_notify, allowed: true }, :consent_unverified],
      [{ tier: :unknown, allowed: true }, :consent_unverified],
      [{ tier: :consult, allowed: true }, :consent_unverified]
    ].each do |receipt, error|
      it "holds #{receipt.inspect} without manufacturing consent or notify acknowledgement" do
        allow(Legion::Extensions::Developer::Helpers::Shipping).to receive(:check_consent).and_return(receipt)
        expect(Legion::Extensions::Github::Client).not_to receive(:new)
        expect(runner.finalize(work_item: work_item)).to include(success: false, error: error)
        expect(Legion::Extensions::Audit::Runners::ApprovalQueue).not_to have_received(:submit)
        expect(Legion::Extensions::Audit::Runners::Audit).not_to have_received(:write)
        expect(Legion::Extensions::Exec::Helpers::Worktree).not_to have_received(:remove)
      end
    end

    context 'when consent requires human approval' do
      before do
        allow(Legion::Extensions::Developer::Helpers::Shipping).to receive(:check_consent).and_return({ tier: :consult, allowed: false })
      end

      it 'retains an unknown approval submission instead of claiming a pending approval' do
        allow(Legion::Extensions::Audit::Runners::ApprovalQueue).to receive(:submit).and_return(success: true)
        result = runner.finalize(work_item: work_item)
        expect(result).to include(success: false, error: :approval_submission_uncertain)
        expect(result).not_to have_key(:awaiting_approval)
        expect(Legion::Extensions::Exec::Helpers::Worktree).not_to have_received(:remove)
      end

      it 'returns awaiting_approval: true' do
        result = runner.finalize(work_item: work_item)
        expect(result[:awaiting_approval]).to be true
      end

      it 'does not advance the stage to shipped' do
        result = runner.finalize(work_item: work_item)
        expect(result[:work_item][:pipeline][:stage]).not_to eq('shipped')
      end

      it 'keeps the supported resume payload with its pending owner and returns no manufactured resume marker' do
        result = runner.finalize(work_item: work_item)
        expect(result[:work_item][:pipeline]).not_to have_key(:resumed)
        expect(Legion::Extensions::Audit::Runners::ApprovalQueue).to have_received(:submit) do |**submission|
          expect(submission[:approval_type]).to eq('fleet.shipping')
          expect(submission.dig(:payload, :work_item, :pipeline, :resumed)).to be true
        end
        expect(Legion::Extensions::Github::Client).not_to have_received(:new)
      end
    end

    context 'when resuming after approval' do
      let(:resumed_item) { work_item.merge(pipeline: work_item[:pipeline].merge(resumed: true)) }

      it 'honors the existing native-approved resume payload' do
        result = runner.finalize(work_item: resumed_item)
        expect(result[:work_item][:pipeline][:stage]).to eq('shipped')
      end
    end
  end
end
