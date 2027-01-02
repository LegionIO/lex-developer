# frozen_string_literal: true

RSpec.describe Legion::Extensions::Developer::Build::Helpers::PythonAdapter do
  let(:source) { "def value():\n    return 'before'\n" }
  let(:revised) { "def value():\n    return 'after'\n" }
  let(:pyproject) { "[project]\nname = 'developer-example'\ndependencies = [\n  'requests>=2.0'\n]\n" }
  let(:adapter) do
    {
      ref: 'python-adapter-1', revision: 1, name: 'python', roots: ['src'], runtime_ref: 'cpython-3.12',
      entry: 'src/example/main.py', callable: 'example.main:value', convention: 'package',
      dependencies: [{ name: 'requests', revision: '2' }]
    }
  end
  let(:sources) do
    {
      'README.md' => "# Example\n", 'pyproject.toml' => pyproject,
      'src/example/__init__.py' => '', 'src/example/main.py' => source
    }
  end
  let(:assignment) do
    {
      construction_policy: 'artifact_only', adapter_ref: adapter[:ref], adapter_revision: adapter[:revision], adapter: adapter,
      permitted_edits: [{ action: 'replace', path: 'src/example/main.py', prior_digest: Digest::SHA256.hexdigest(source) }]
    }
  end

  it 'inspects declared Python artifact bytes without importing them' do
    result = described_class.inspect_project(assignment: assignment, sources: sources)

    expect(result).to include(success: true, adapter: 'python', runtime_ref: 'cpython-3.12', entry: 'src/example/main.py')
    expect(result[:file_tree]).to include('src/example/__init__.py', 'src/example/main.py')
    expect(result[:pyproject]).to include(path: 'pyproject.toml', dependencies: ['requests'])
  end

  it 'applies an explicitly permitted whole-file replacement with exact parent bytes' do
    proposal = {
      format: 'whole_file', edits: [{ path: 'src/example/main.py', before: source, after: revised }]
    }

    result = described_class.apply(assignment: assignment, sources: sources, proposal: proposal)

    expect(result).to include(success: true, affected_paths: ['src/example/main.py'])
    expect(result[:sources]['src/example/main.py']).to eq(revised)
    expect(result[:manifest]['src/example/main.py']).to include(sha256: Digest::SHA256.hexdigest(revised))
  end

  it 'refuses partial Ruby-style edits instead of falling back to Ruby' do
    result = described_class.apply(
      assignment: assignment, sources: sources,
      proposal: { format: 'method_body', edits: [{ path: 'src/example/main.py' }] }
    )

    expect(result).to eq(success: false, reason: :unsupported_edit)
  end

  it 'rejects an undeclared path even when the bytes are otherwise valid' do
    proposal = {
      format: 'create', edits: [{ path: 'src/example/extra.py', content: "VALUE = 1\n" }]
    }

    expect(described_class.apply(assignment: assignment, sources: sources, proposal: proposal)).to eq(success: false, reason: :invalid_proposal)
  end

  it 'holds an unpinned Python runtime as unavailable' do
    invalid = assignment.merge(adapter: adapter.merge(runtime_ref: 'python'))

    expect(described_class.inspect_project(assignment: invalid, sources: sources)).to eq(success: false, reason: :runtime_unavailable)
  end
  it 'refuses native suite checks for static Python artifacts' do
    expect(described_class.inspect_project(assignment: assignment.merge(required_checks: ['rspec']), sources: sources))
      .to eq(success: false, reason: :unsupported_project_checks)
  end

  it 'refuses removal of the declared entry while preserving supported extra-file removal' do
    extra = "EXTRA = 1\n"
    material = sources.merge('src/example/extra.py' => extra)
    permitted = assignment.merge(permitted_edits: [
                                   { action: 'remove', path: adapter[:entry], prior_digest: Digest::SHA256.hexdigest(source) },
                                   { action: 'remove', path: 'src/example/extra.py', prior_digest: Digest::SHA256.hexdigest(extra) }
                                 ])
    removed = described_class.apply(assignment: permitted, sources: material,
                                    proposal: { format: 'remove', edits: [{ path: adapter[:entry], before: source }] })
    expect(removed).to eq(success: false, reason: :unsupported_project)
    valid = described_class.apply(assignment: permitted, sources: material,
                                  proposal: { format: 'remove', edits: [{ path: 'src/example/extra.py', before: extra }] })
    expect(valid).to include(success: true, affected_paths: ['src/example/extra.py'])
    expect(valid[:sources]).not_to have_key('src/example/extra.py')
  end
end
