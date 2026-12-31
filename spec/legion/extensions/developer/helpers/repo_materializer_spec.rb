# frozen_string_literal: true

RSpec.describe Legion::Extensions::Developer::Helpers::RepoMaterializer do
  describe '.repo_cache_path' do
    it 'returns path under ~/.legionio/fleet/repos/' do
      result = described_class.repo_cache_path(owner: 'LegionIO', name: 'lex-exec')
      expect(result).to end_with('fleet/repos/LegionIO/lex-exec')
    end

    it 'includes the owner and repo name' do
      result = described_class.repo_cache_path(owner: 'MyOrg', name: 'my-repo')
      expect(result).to include('MyOrg/my-repo')
    end
  end

  describe '.branch_name' do
    it 'generates a fleet branch name' do
      result = described_class.branch_name(repo_name: 'lex-exec', source_ref: 'LegionIO/lex-exec#42')
      expect(result).to match(%r{\Afleet/fix-lex-exec-})
    end

    it 'sanitizes special characters' do
      result = described_class.branch_name(repo_name: 'my repo!', source_ref: 'Org/repo#99')
      expect(result).not_to include(' ')
      expect(result).not_to include('!')
    end
  end

  describe '.materialize' do
    it 'preserves legacy arguments and holds missing actual native custody before any effect' do
      expect(Legion::Extensions::Exec::Helpers::RepoMaterializer).not_to receive(:materialize)
      result = described_class.materialize(owner: 'LegionIO', name: 'lex-exec', default_branch: 'main',
                                           source_ref: 'LegionIO/lex-exec#42', work_item_id: 'uuid-001', extra_context: true)
      expect(result).to eq(success: false, reason: :materialization_context_required)
      expect(Legion::Cache.get('fleet:worktree:uuid-001')).to be_nil
    end

    it 'preserves the native failure without fabricating a workspace or branch-cache entry' do
      item = { work_item_id: 'uuid-001', repo_url: 'https://github.com/LegionIO/lex-exec.git', repo: { owner: 'LegionIO', name: 'lex-exec' } }
      failure = { success: false, reason: :invalid_repo_path }
      allow(Legion::Extensions::Exec::Helpers::RepoMaterializer).to receive(:materialize).and_return(failure)
      result = described_class.materialize(owner: 'LegionIO', name: 'lex-exec', default_branch: 'main', source_ref: 'LegionIO/lex-exec#42',
                                           work_item_id: 'uuid-001', work_item: item)
      expect(result).to eq(failure)
      expect(Legion::Cache.get('fleet:worktree:uuid-001')).to be_nil
    end
    it 'rejects a malformed native positive without storing fabricated metadata' do
      item = { work_item_id: 'uuid-001', repo_url: 'https://github.com/LegionIO/lex-exec.git', repo: { owner: 'LegionIO', name: 'lex-exec' } }
      allow(Legion::Extensions::Exec::Helpers::RepoMaterializer).to receive(:materialize).and_return(success: true)
      result = described_class.materialize(owner: 'LegionIO', name: 'lex-exec', default_branch: 'main', source_ref: 'LegionIO/lex-exec#42',
                                           work_item_id: 'uuid-001', work_item: item)
      expect(result).to eq(success: false, reason: :materialization_unverified)
      expect(Legion::Cache.get('fleet:worktree:uuid-001')).to be_nil
    end
  end
end
