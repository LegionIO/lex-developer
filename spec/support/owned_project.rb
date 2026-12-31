# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'

RSpec.shared_context 'an owned candidate project' do
  let(:fixture_branch) { 'fleet/fix-ruby-42' }
  let(:fixture_url) { 'https://github.com/example/ruby.git' }
  let(:fixture_files) do
    { 'Gemfile' => "source 'https://rubygems.org'\n", 'Gemfile.lock' => '',
      'lib/sandbox.rb' => "# frozen_string_literal: true\n\nclass Sandbox\n  def timeout\n    @timeout || 30\n  end\nend\n",
      'spec/sandbox_spec.rb' => <<~SPEC }
        # frozen_string_literal: true

        require_relative '../lib/sandbox'

        RSpec.describe Sandbox do
          it 'defaults to 60 second timeout' do
            expect(described_class.new.timeout).to eq(60)
          end
        end
      SPEC
  end
  let(:project) { @owned_project }
  let(:pr_transport) { @pr_transport }
  let(:project_binding) do
    entries = fixture_files.map do |path, bytes|
      { path: path, role: 'source', mode: 0o644, byte_length: bytes.bytesize, sha256: Digest::SHA256.hexdigest(bytes), bytes: bytes }
    end
    document = { schema_version: 1, entries: entries, dependencies: [] }
    document[:source_set_digest] = Legion::Extensions::Exec::Helpers::SourceManifest.new(document: document).source_set_digest
    contract = Legion::JSON.dump({ schema_version: 1, checks: %w[rspec rubocop], rspec_example_ids: ['./spec/sandbox_spec.rb[1:1]'],
                                  rubocop_paths: %w[Gemfile lib/sandbox.rb spec/sandbox_spec.rb] })
    { project_ref: 'example/ruby', scope_ref: 'request-1', operation_id: 'verify-1', implementation_ref: @owned_base,
      source_set_digest: document[:source_set_digest], manifest: document, check_contract_ref: 'project-checks-1',
      check_contract_digest: Digest::SHA256.hexdigest(contract), check_contract: contract }
  end

  around do |example|
    environment = {
      'GIT_AUTHOR_NAME' => 'Example', 'GIT_AUTHOR_EMAIL' => 'user@example.com',
      'GIT_COMMITTER_NAME' => 'Example', 'GIT_COMMITTER_EMAIL' => 'user@example.com',
      'GIT_CONFIG_GLOBAL' => File::NULL, 'GIT_CONFIG_NOSYSTEM' => '1',
      'GIT_CONFIG_COUNT' => '1', 'GIT_CONFIG_KEY_0' => 'core.hooksPath', 'GIT_CONFIG_VALUE_0' => File::NULL
    }
    original = environment.to_h { |key, _| [key, ENV.fetch(key, nil)] }
    ENV.update(environment)
    Dir.mktmpdir('developer-project-') do |directory|
      @owned_project = File.join(File.realpath(directory), 'candidate-1')
      Dir.mkdir(@owned_project)
      fixture_files.each do |path, bytes|
        target = File.join(@owned_project, path)
        FileUtils.mkdir_p(File.dirname(target))
        File.binwrite(target, bytes)
        File.chmod(0o644, target)
      end
      git = Legion::Extensions::Exec::Runners::Git
      [git.init(path: @owned_project), git.add(path: @owned_project, files: fixture_files.keys), git.commit(path: @owned_project, message: 'Fixture baseline'),
       git.checkout(path: @owned_project, ref: fixture_branch, create: true)].each do |receipt|
        raise 'controlled Git fixture setup failed' unless receipt[:success] && receipt[:exit_code] == 0 && receipt[:truncated] == false
      end
      remote = Legion::Extensions::Exec::Runners::Shell.execute(command: "git remote add review #{fixture_url}", cwd: @owned_project)
      raise 'controlled remote fixture setup failed' unless remote[:success] && remote[:exit_code] == 0 && remote[:truncated] == false

      identity = Legion::Extensions::Exec::Helpers::CheckoutIdentity.capture(workspace_path: @owned_project)
      raise 'controlled checkout fixture identity unavailable' unless identity[:success] && identity[:clean]

      @owned_base = identity[:head]
      Legion::Settings.with_overlay(fleet: { workspace: { worktree_base: File.realpath(directory), repo_base: File.join(File.realpath(directory), 'repos') } }) { example.run }
    end
  ensure
    original&.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  before do
    allow(Legion::Extensions::Exec::Runners::Git).to receive(:push).with(path: project, remote: 'review', branch: fixture_branch)
                                                                   .and_return(success: true, stdout: '', stderr: '', exit_code: 0, truncated: false)
    connection = Faraday.new(url: 'https://api.github.com') do |transport|
      transport.request :json
      transport.response :json, content_type: /\bjson$/
      transport.adapter :test do |stubs|
        stubs.post('/repos/example/ruby/pulls') do
          head = Legion::Extensions::Exec::Helpers::CheckoutIdentity.capture(workspace_path: project)[:head]
          [201, { 'Content-Type' => 'application/json' }, Legion::JSON.dump({ id: 99, number: 99, head: { sha: head } })]
        end
      end
    end
    @pr_transport = connection
    allow(Legion::Extensions::Github::Runners::PullRequests).to receive(:connection).and_return(connection)
    allow(Legion::Extensions::Github::Client).to receive(:new).and_wrap_original do |original, **options|
      reader = original.call(**options)
      allow(reader).to receive(:connection) do |**connection_options|
        next connection unless connection_options[:json_decoder] == Legion::JSON

        Faraday.new(url: 'https://api.github.com') do |transport|
          transport.request :json
          transport.response :json, content_type: /\bjson$/, parser_options: { decoder: Legion::JSON }
          transport.adapter :test do |stubs|
            stubs.post('/graphql') { [200, { 'Content-Type' => 'application/json' }, Legion::JSON.dump(fixture_pull_request)] }
          end
        end
      end
      reader
    end
  end

  def fixture_pull_request
    head = Legion::Extensions::Exec::Helpers::CheckoutIdentity.capture(workspace_path: project)[:head]
    page = { nodes: [], totalCount: 0, pageInfo: { hasNextPage: false, endCursor: nil } }
    pull = { id: 'PR-99', number: 99, headRefOid: head, baseRefName: 'main', baseRefOid: @owned_base,
             state: 'OPEN', isDraft: true, updatedAt: '2026-12-31T12:00:00Z', reviewDecision: nil,
             baseRepository: { id: 'REPO-1', nameWithOwner: 'example/ruby' }, threadCount: { totalCount: 0 }, reviewCount: { totalCount: 0 },
             commits: { nodes: [{ commit: { oid: head, statusCheckRollup: nil } }] }, threads: page, reviews: page }
    { data: { repository: { nameWithOwner: 'example/ruby', pullRequest: pull } } }
  end
end
