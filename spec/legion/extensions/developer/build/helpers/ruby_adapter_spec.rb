# frozen_string_literal: true

RSpec.describe Legion::Extensions::Developer::Build::Helpers::RubyAdapter do
  let(:assignment) { { construction_policy: 'artifact_only' } }
  let(:sources) { { 'lib/example.rb' => "class Example\n  def value\n    1\n  end\nend\n" } }

  it 'inspects declared Ruby sources without loading project code' do
    result = described_class.inspect_project(assignment: assignment, sources: sources)

    expect(result).to include(success: true, adapter: 'ruby', file_tree: ['lib/example.rb'])
    expect(result[:manifest]).to include('lib/example.rb' => include(byte_length: sources['lib/example.rb'].bytesize))
  end

  it 'applies one explicit whole-file replacement through Codegen' do
    proposal = {
      format: 'whole_file',
      edits:  [{ path: 'lib/example.rb', before: sources['lib/example.rb'], after: "class Example\n  def value\n    2\n  end\nend\n" }]
    }

    result = described_class.apply(assignment: assignment, sources: sources, proposal: proposal)

    expect(result).to include(success: true, affected_paths: ['lib/example.rb'])
    expect(result[:sources]['lib/example.rb']).to include('    2')
  end
end
