# frozen_string_literal: true

require 'spec_helper'
require 'yaml'

RSpec.describe 'developer.construct.v1 workflow manifest' do
  let(:path) { File.expand_path('../../workflows/developer.construct.v1.yml', __dir__) }
  let(:manifest) { YAML.safe_load_file(path, symbolize_names: true) }
  let(:request_relationship) { manifest.fetch(:relationships).fetch(0) }
  let(:factory_relationship) { manifest.fetch(:relationships).fetch(1) }

  it 'packages one inactive exact Requests-to-Construction chain edge' do
    expect(manifest).to include(
      name:       'developer.construct.v1',
      version:    2,
      requires:   %w[lex-developer lex-tasker lex-factory],
      scope_kind: 'project',
      active:     false,
      settings:   {}
    )
    expect(manifest.fetch(:relationships)).to contain_exactly(request_relationship, factory_relationship)
    expect(request_relationship).to include(
      name:              'requests-submit-to-construction',
      conditions:        {
        all: [
          { fact: 'results.success', operator: 'equal', value: true },
          { fact: 'results.construction_policy', operator: 'equal', value: 'artifact_only' }
        ]
      },
      transformation:    '$.results.next',
      engine:            'jsonpath',
      delay:             0,
      relationship_type: 'chain',
      allow_new_chains:  false,
      options:           { local_operation: true },
      active:            false,
      status:            'inactive'
    )
    expect(request_relationship.fetch(:trigger)).to eq(extension: 'developer', runner: 'requests', function: 'submit')
    expect(request_relationship.fetch(:action)).to eq(extension: 'developer_build', runner: 'construction', function: 'construct')
  end

  it 'keeps the Factory Receipt handoff in the same inactive saved chain' do
    expect(factory_relationship).to include(
      name:              'construction-to-factory-receipt',
      conditions:        {
        all: [
          { fact: 'results.success', operator: 'equal', value: true },
          { fact: 'results.construction_policy', operator: 'equal', value: 'artifact_only' },
          { fact: 'results.terminal_selection', operator: 'equal', value: 'factory_receipt' }
        ]
      },
      transformation:    '$.results.next',
      engine:            'jsonpath',
      delay:             0,
      relationship_type: 'chain',
      allow_new_chains:  false,
      options:           { local_operation: true },
      active:            false,
      status:            'inactive'
    )
    expect(factory_relationship.fetch(:trigger)).to eq(extension: 'developer_build', runner: 'construction', function: 'construct')
    expect(factory_relationship.fetch(:action)).to eq(extension: 'factory', runner: 'receipt', function: 'record')
  end
end
