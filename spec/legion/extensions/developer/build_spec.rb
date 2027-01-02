# frozen_string_literal: true

RSpec.describe Legion::Extensions::Developer::Build do
  it 'discovers bundled Build runners from the component directory' do
    expect(described_class.settings_path).to eq(%i[developer build])
    expect(described_class.extension_path).to end_with('/legion/extensions/developer/build')
    expect(described_class.runner_files).to contain_exactly(a_string_ending_with('/runners/construction.rb'))
  end

  it 'registers Construction from the component runner file' do
    previous = described_class.instance_variable_get(:@runners)
    described_class.instance_variable_set(:@runners, {})

    described_class.build_runners

    expect(described_class.runners.fetch(:construction)).to include(
      runner_module: Legion::Extensions::Developer::Build::Runners::Construction
    )
  ensure
    described_class.instance_variable_set(:@runners, previous)
  end

  it 'honors an explicit false Build override' do
    Legion::Settings.with_overlay(extensions: { developer: { build: { enabled: false, service_enabled: true } } }) do
      expect(described_class.enabled?).to be(false)
    end
  end
end
