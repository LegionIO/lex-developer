# frozen_string_literal: true

RSpec.describe Legion::Extensions::Developer::Runners::Developer do
  include_context 'an owned candidate project'
  let(:runner) { Module.new { extend Legion::Extensions::Developer::Runners::Developer } }

  let(:work_item) do
    {
      work_item_id: 'candidate-1',
      repo_url:     fixture_url,
      source:       'github',
      source_ref:   'example/ruby#42',
      title:        'Fix sandbox timeout on macOS',
      description:  'The exec sandbox times out after 30s',
      repo:         { owner: 'example', name: 'ruby', default_branch: 'main', language: 'ruby' },
      config:       {
        priority:             :medium,
        complexity:           :moderate_feature,
        estimated_difficulty: 0.5,
        planning:             { enabled: true },
        implementation:       { solvers: 1, validators: 3, max_iterations: 5, models: nil },
        validation:           { enabled: true },
        feedback:             { drain_enabled: true, max_drain_rounds: 3, summarize_after: 2 },
        context:              { load_repo_docs: true, load_file_tree: true, max_context_files: 50 }
      },
      pipeline:     {
        stage:            'planned',
        trace:            [
          { stage: 'assessor', node: 'test', started_at: '2026-04-12T00:00:00Z', completed_at: '2026-04-12T00:00:01Z' },
          { stage: 'planner', node: 'test', started_at: '2026-04-12T00:00:01Z', completed_at: '2026-04-12T00:00:02Z' }
        ],
        attempt:          0,
        feedback_history: [],
        plan:             {
          approach:          'Increase default timeout',
          files_to_modify:   [{ path: 'lib/sandbox.rb', action: 'modify', reason: 'Fix timeout' }],
          test_strategy:     'Add unit test',
          estimated_changes: 2
        },
        changes:          nil,
        review_result:    nil,
        pr_number:        nil,
        branch_name:      fixture_branch,
        context_ref:      nil
      }
    }
  end

  describe '#implement' do
    [true, false].each do |reuse|
      it "rejects an escaping native task identity before #{reuse ? 'reuse' : 'materialization'} effects" do
        pipeline = work_item[:pipeline].merge(branch_name: reuse ? fixture_branch : nil)
        item = work_item.merge(task_id: '../outside', pipeline: pipeline)
        expect(Legion::Extensions::Exec::Runners::Git).not_to receive(:clone)
        expect do
          runner.implement(work_item: item)
        end.to raise_error(ArgumentError, 'workspace identifier must be one normalized relative path component')
        expect(Legion::LLM::Prompt).not_to have_received(:dispatch)
        expect(Legion::Extensions::Exec::Runners::Git).not_to have_received(:push)
        expect(File.read(File.join(project, 'lib/sandbox.rb'))).to eq(fixture_files['lib/sandbox.rb'])
      end
    end

    it 'requires the actual owner-constructed client to match before generation or provider access' do
      configured = Legion::Extensions::Github::Client.new(api_url: 'https://enterprise.example/api/v3')
      allow(Legion::Extensions::Github::Client).to receive(:new).and_return(configured)
      result = runner.implement(work_item: work_item)
      expect(result).to include(success: false, error: :unsupported_github_client)
      expect(Legion::LLM::Prompt).not_to have_received(:dispatch)
      expect(Legion::Extensions::Exec::Runners::Git).not_to have_received(:push)
      expect(File.read(File.join(project, 'lib/sandbox.rb'))).to eq(fixture_files['lib/sandbox.rb'])
    end

    [['https://github.com/example/ruby.git', 'git@github.com:example/ruby.git'],
     ['git@github.com:example/ruby.git', 'https://github.com/example/ruby.git']].each do |source, destination|
      it "preserves the configured public transport from #{source.split(':').first} to #{destination.split(':').first}" do
        remote = Legion::Extensions::Exec::Runners::Shell.execute(command: Shellwords.join(['git', 'remote', 'set-url', 'review', destination]), cwd: project)
        expect(remote[:success]).to be(true)
        result = runner.implement(work_item: work_item.merge(repo_url: source))
        expect(result[:success]).to be(true)
        expect(Legion::Extensions::Exec::Runners::Git).to have_received(:push).with(path: project, remote: 'review', branch: fixture_branch).once
      end
    end

    it 'holds two matching registered remotes rather than selecting a destination by name' do
      remote = Legion::Extensions::Exec::Runners::Shell.execute(command: Shellwords.join(['git', 'remote', 'add', 'duplicate', fixture_url]), cwd: project)
      expect(remote[:success]).to be(true)
      result = runner.implement(work_item: work_item)
      expect(result).to include(success: false, reason: :remote_ambiguous)
      expect(result).not_to have_key(:github_client)
      expect(Legion::LLM::Prompt).not_to have_received(:dispatch)
      expect(Legion::Extensions::Exec::Runners::Git).not_to have_received(:push)
    end

    it 'holds an unmatched API instance or payload credential before generation and provider access' do
      urls = ['https://enterprise.example/example/ruby.git', 'https://github.com:8443/example/ruby.git',
              'https://synthetic-token@github.com/example/ruby.git']
      expect(Legion::Extensions::Github::Client).not_to receive(:new)
      urls.each do |url|
        remote = Legion::Extensions::Exec::Runners::Shell.execute(command: Shellwords.join(['git', 'remote', 'set-url', 'review', url]), cwd: project)
        expect(remote[:success]).to be(true)
        result = runner.implement(work_item: work_item.merge(repo_url: url))
        expect(result).to include(success: false, error: :unsupported_github_source)
      end
      expect(Legion::LLM::Prompt).not_to have_received(:dispatch)
      expect(Legion::Extensions::Exec::Runners::Git).not_to have_received(:push)
      expect(File.read(File.join(project, 'lib/sandbox.rb'))).to eq(fixture_files['lib/sandbox.rb'])
    end

    it 'returns the native PR envelope identity and a separate candidate commitment from the real owned checkout' do
      input = work_item.merge(verification_binding: project_binding)
      original = Legion::JSON.dump(input)
      result = runner.implement(work_item: input)
      candidate = result.dig(:work_item, :verification_binding)
      identity = Legion::Extensions::Exec::Helpers::CheckoutIdentity.capture(workspace_path: project)

      expect(result[:success]).to be(true)
      expect(result.dig(:work_item, :pipeline, :pr_number)).to eq(99)
      expect(candidate).to include(project_binding.slice(:project_ref, :scope_ref, :operation_id, :check_contract_ref, :check_contract_digest, :check_contract))
      expect(candidate[:implementation_ref]).to eq(identity[:head])
      expect(candidate[:implementation_ref]).not_to eq(project_binding[:implementation_ref])
      expect(result.dig(:work_item, :base_ref)).to eq(project_binding[:implementation_ref])
      expect(Legion::Extensions::Exec::Helpers::SourceManifest.new(document: candidate[:manifest]).unchanged?(directory: project)).to be(true)
      expect(Legion::JSON.dump(input)).to eq(original)
      expect(Legion::Extensions::Exec::Runners::Git).to have_received(:push).with(path: project, remote: 'review', branch: fixture_branch).once
    end

    it 'keeps an unknown push and its exact committed candidate held without repeating the model or publication' do
      allow(Legion::Extensions::Exec::Runners::Git).to receive(:push).and_return(success: false, error: :timeout, truncated: false)
      allow(Legion::LLM::Prompt).to receive(:dispatch).and_return(synthetic_model_reply)
      result = runner.implement(work_item: work_item.merge(verification_binding: project_binding))
      retry_result = runner.implement(work_item: result[:work_item])

      expect(result).to include(success: false, operation: :push, uncertain: true)
      expect(result.dig(:work_item, :pipeline, :stage)).to eq('implementation_uncertain')
      expect(result.dig(:work_item, :verification_binding, :implementation_ref)).not_to eq(project_binding[:implementation_ref])
      expect(retry_result).to include(success: false, error: :implementation_reconciliation_required)
      expect(Legion::LLM::Prompt).to have_received(:dispatch).once
      expect(Legion::Extensions::Exec::Runners::Git).to have_received(:push).once
    end

    %i[add commit].each do |operation|
      it "stops on a real #{operation} failure and preserves partial written material for reconciliation" do
        lock = File.join(project, '.git/index.lock')
        if operation == :add
          allow(Legion::Extensions::Exec::Helpers::VerifiedWrite).to receive(:write).and_wrap_original do |original, **arguments|
            receipt = original.call(**arguments)
            File.write(lock, '') if arguments[:path] == 'spec/sandbox_spec.rb'
            receipt
          end
        else
          allow(Legion::Extensions::Exec::Runners::Git).to receive(:add).and_wrap_original do |original, **arguments|
            receipt = original.call(**arguments)
            File.write(lock, '')
            receipt
          end
        end
        result = runner.implement(work_item: work_item)

        expect(result).to include(success: false, operation: operation, uncertain: false)
        expect(result[:exit_code]).not_to eq(0)
        expect(result.dig(:work_item, :pipeline, :stage)).to eq('implementation_partial')
        expect(File.read(File.join(project, 'lib/sandbox.rb'))).to include('@timeout || 60')
        expect(Legion::Extensions::Exec::Runners::Git).not_to have_received(:push)
      end
    end

    it 'does not substitute the base repository when the native workspace receipt is missing' do
      allow(Legion::Extensions::Developer::Helpers::Implementation).to receive(:reuse_worktree).and_return(success: true, branch: fixture_branch,
                                                                                                           repo_path: project)
      allow(Legion::LLM::Prompt).to receive(:dispatch).and_return(synthetic_model_reply)
      result = runner.implement(work_item: work_item)

      expect(result[:success]).to be(false)
      expect(File.read(File.join(project, 'lib/sandbox.rb'))).to eq(fixture_files['lib/sandbox.rb'])
      expect(Legion::LLM::Prompt).not_to have_received(:dispatch)
    end

    it 'reads the planner shared cache key and preserves context through feedback and typed response extraction' do
      reference = "fleet:context:#{work_item[:work_item_id]}"
      Legion::Cache.set(reference, Legion::JSON.dump({ docs: 'ordinary project input', file_tree: ['lib/example.rb'] }))
      item = work_item.merge(pipeline: work_item[:pipeline].merge(context_ref: reference))
      prompts = []
      allow(Legion::LLM::Prompt).to receive(:dispatch) do |prompt, **|
        prompts << prompt
        response = synthetic_model_reply
        response.message[:content] = response.message[:content].gsub('60', '120') if prompts.size > 1
        response
      end

      result = runner.implement(work_item: item)
      retry_item = result[:work_item].merge(pipeline: result[:work_item][:pipeline].merge(attempt: 1))
      expect(runner.implement(work_item: retry_item)[:success]).to be true
      expect(prompts.size).to eq(2)
      expect(prompts).to all(include('ordinary project input', 'lib/example.rb'))
      expect(prompts.last).to include('Review Feedback')
      expect(result[:changes].map { |change| change[:path] }).to include('lib/sandbox.rb')
    end

    it 'reports malformed cached context with the native exception helper' do
      Legion::Cache.set('fleet:context:invalid', '{')
      item = work_item.merge(pipeline: work_item[:pipeline].merge(context_ref: 'fleet:context:invalid'))
      expect(Legion::Extensions::Developer::Helpers::Implementation).to receive(:handle_exception).with(instance_of(Legion::JSON::ParseError), level: :warn,
                                                      operation: :load_context, work_item_id: work_item[:work_item_id])
      expect(runner.implement(work_item: item)[:success]).to be true
    end

    it 'returns success' do
      result = runner.implement(work_item: work_item)
      expect(result[:success]).to be true
    end

    it 'sets pipeline stage to implemented' do
      result = runner.implement(work_item: work_item)
      expect(result[:work_item][:pipeline][:stage]).to eq('implemented')
    end

    it 'populates pipeline.changes with file paths' do
      result = runner.implement(work_item: work_item)
      expect(result[:work_item][:pipeline][:changes]).to be_an(Array)
      expect(result[:work_item][:pipeline][:changes]).not_to be_empty
    end

    it 'sets pipeline.branch_name' do
      result = runner.implement(work_item: work_item)
      expect(result[:work_item][:pipeline][:branch_name]).to match(%r{\Afleet/fix-})
    end

    it 'adds a trace entry for developer' do
      result = runner.implement(work_item: work_item)
      trace = result[:work_item][:pipeline][:trace]
      expect(trace.last[:stage]).to eq('developer')
    end

    it 'preserves existing trace entries' do
      result = runner.implement(work_item: work_item)
      trace = result[:work_item][:pipeline][:trace]
      expect(trace.size).to eq(3)
    end
  end

  describe '#incorporate_feedback' do
    let(:feedback_item) do
      work_item.merge(
        pipeline: work_item[:pipeline].merge(
          stage:            'validated',
          attempt:          1,
          feedback_history: [
            { verdict: 'rejected', issues: ['Missing error handling'], round: 0 }
          ],
          review_result:    { verdict: 'rejected', issues: ['Missing error handling'] }
        )
      )
    end

    it 'returns success' do
      result = runner.incorporate_feedback(work_item: feedback_item)
      expect(result[:success]).to be true
    end

    it 'increments the attempt counter' do
      result = runner.incorporate_feedback(work_item: feedback_item)
      expect(result[:work_item][:pipeline][:attempt]).to eq(2)
    end

    it 'sets stage to implemented' do
      result = runner.incorporate_feedback(work_item: feedback_item)
      expect(result[:work_item][:pipeline][:stage]).to eq('implemented')
    end

    it 'summarizes feedback when above threshold' do
      many_rounds = (0..3).map do |i|
        { verdict: 'rejected', issues: ["Issue #{i}"], round: i }
      end
      item = feedback_item.merge(
        pipeline: feedback_item[:pipeline].merge(
          attempt:          3,
          feedback_history: many_rounds
        )
      )
      result = runner.incorporate_feedback(work_item: item)
      history = result[:work_item][:pipeline][:feedback_history]
      expect(history.size).to be <= 3
    end

    it 'reuses existing worktree on retry instead of re-materializing' do
      retry_item = feedback_item.merge(
        pipeline: feedback_item[:pipeline].merge(
          attempt:     1,
          branch_name: fixture_branch
        )
      )
      Legion::Cache.set("fleet:worktree:#{retry_item[:work_item_id]}", fixture_branch)
      expect(Legion::Extensions::Exec::Helpers::RepoMaterializer).not_to receive(:materialize)
      result = runner.incorporate_feedback(work_item: retry_item)
      expect(result[:success]).to be true
      expect(result[:work_item][:pipeline][:branch_name]).to eq(fixture_branch)
    end

    it 'escalates when attempt reaches max_iterations' do
      escalated_item = feedback_item.merge(
        pipeline: feedback_item[:pipeline].merge(attempt: 4),
        config:   feedback_item[:config].merge(
          implementation: feedback_item[:config][:implementation].merge(max_iterations: 5)
        )
      )
      result = runner.incorporate_feedback(work_item: escalated_item)
      expect(result[:escalate]).to be true
      expect(result[:work_item][:pipeline][:stage]).to eq('escalated')
    end
  end
end
