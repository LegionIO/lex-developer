# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'legion/extensions/exec'
require 'legion/extensions/developer/helpers/verification_binding'

RSpec.describe Legion::Extensions::Developer::Helpers::VerificationBinding do
  let(:files) { { 'lib/sandbox.rb' => "TIMEOUT = 30\n", 'spec/sandbox_spec.rb' => "# independent project checks\n" } }
  let(:manifest) do
    document = {
      schema_version: 1, dependencies: [],
      entries: files.map do |path, bytes|
        { path: path, role: 'source', mode: 0o644, byte_length: bytes.bytesize, sha256: Digest::SHA256.hexdigest(bytes), bytes: bytes }
      end
    }
    document.merge(source_set_digest: Legion::Extensions::Exec::Helpers::SourceManifest.new(document: document).source_set_digest)
  end
  let(:contract) do
    Legion::JSON.dump({ schema_version: 1, checks: %w[rspec rubocop], rspec_example_ids: ['./spec/sandbox_spec.rb[1:1]'],
                        rubocop_paths: files.keys })
  end
  let(:baseline) do
    { project_ref: 'example/ruby', scope_ref: 'request-1', operation_id: 'verification-1', implementation_ref: 'a' * 40,
      source_set_digest: manifest[:source_set_digest], manifest: manifest, check_contract_ref: 'project-checks-1',
      check_contract_digest: Digest::SHA256.hexdigest(contract), check_contract: contract }
  end

  it 'derives native candidate identity while preserving the original input and independent check bytes' do
    original = Legion::JSON.dump(baseline)
    binding = described_class.new(binding: baseline)
    proposed = "TIMEOUT = 60\n"
    candidate = binding.derive!(changes: [{ path: 'lib/sandbox.rb', content: proposed }])
    result = binding.result(implementation_ref: 'b' * 40)

    expect(Legion::JSON.dump(baseline)).to eq(original)
    expect(result).to include(baseline.slice(:project_ref, :scope_ref, :operation_id, :check_contract_ref, :check_contract_digest, :check_contract))
    expect(result[:implementation_ref]).to eq('b' * 40)
    expect(result[:source_set_digest]).to eq(Legion::Extensions::Exec::Helpers::SourceManifest.new(document: result[:manifest]).source_set_digest)
    expect(candidate[:manifest][:entries].find { |entry| entry[:path] == 'lib/sandbox.rb' }[:bytes]).to eq(proposed)
    expect(candidate[:manifest][:entries].last).to eq(manifest[:entries].last)
    expect(binding.expected_sha256(path: 'lib/sandbox.rb')).to eq(Digest::SHA256.hexdigest(files['lib/sandbox.rb']))
  end

  it 'checks unchanged material as well as authored bytes through the native manifest owner' do
    Dir.mktmpdir('developer-binding-') do |directory|
      directory = File.realpath(directory)
      files.each do |path, bytes|
        target = File.join(directory, path)
        FileUtils.mkdir_p(File.dirname(target))
        File.write(target, bytes)
        File.chmod(0o644, target)
      end
      binding = described_class.new(binding: baseline)
      expect(binding.verify_material!(workspace_path: directory)).to be(true)
      File.write(File.join(directory, 'spec/sandbox_spec.rb'), '# changed elsewhere')
      expect { binding.verify_material!(workspace_path: directory) }.to raise_error(described_class::Invalid, 'source_changed')
    end
  end

  it 'refuses a conflicting check commitment and an escaping change before any authoring effect' do
    invalid = baseline.merge(check_contract_digest: '0' * 64)
    expect { described_class.new(binding: invalid) }.to raise_error(described_class::Invalid, 'invalid_check_contract')
    binding = described_class.new(binding: baseline)
    expect { binding.derive!(changes: [{ path: '../outside.rb', content: 'bad' }]) }.to raise_error(described_class::Invalid, 'invalid_changes')
  end
end
