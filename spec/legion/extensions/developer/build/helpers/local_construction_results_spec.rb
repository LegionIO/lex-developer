# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'

RSpec.describe 'LOCAL Developer Construction and Results' do
  let(:owner) { Legion::Extensions::Developer::Helpers::LocalProjectRequest }
  let(:context) do
    {
      task_id: 101, function_id: 17, principal_id: 'process-owner-a', principal_type: :human,
      principal_source: :process, operation_owner: :process
    }
  end
  let(:source) { "class LocalExample\n  def value\n    1\n  end\nend\n" }
  let(:revised) { "class LocalExample\n  def value\n    2\n  end\nend\n" }

  around do |example|
    Dir.mktmpdir('developer-local-build-') do |directory|
      Legion::Settings.with_overlay(
        extensions: {
          developer: {
            custody: { enabled: false, local_enabled: true, max_material_bytes: 1_048_576, max_manifest_entries: 1024 },
            build:   { enabled: true, service_enabled: true }
          }
        }
      ) do
        Legion::Data::Local.setup(database: File.join(directory, 'developer-local.sqlite3'))
        example.run
      ensure
        Legion::Data::Local.shutdown
      end
    end
  end

  def with_task_context(value)
    previous = Thread.current[:legion_context]
    Thread.current[:legion_context] = value
    yield
  ensure
    Thread.current[:legion_context] = previous
  end

  def construct_request
    source_digest = Digest::SHA256.hexdigest(source)
    {
      schema: 1, project_ref: 'local-build-project', request_ref: 'local-build-request', request_revision: 1, scope_ref: 'local-build-scope',
      request_kind: 'construct', construction_policy: 'artifact_only',
      materials: [{ reference: 'source-local', role: 'source', byte_length: source.bytesize, sha256: source_digest }],
      source_manifest: {
        schema: 1, revision: 1, source_set_digest: 'c' * 64,
        entries: [{ path: 'lib/local_example.rb', role: 'source', mode: '100644', byte_length: source.bytesize,
                    sha256: source_digest, material_ref: 'source-local' }]
      },
      permitted_edits: [{ action: 'replace', path: 'lib/local_example.rb', prior_digest: source_digest }],
      initial_assignment: { operation_id: 'construct-local', max_bytes: 4096 },
      operations: {
        'construct-local': {
          action: 'construct', destination: { function_id: 17 }, input_ref: 'construct-input-local', effect_receipt_ref: 'construct-effect-local',
          materials: ['source-local'], outputs: { candidate: { reference: 'candidate-local', role: 'candidate', max_bytes: 32_768, expected_absence: true } }
        }
      }
    }
  end

  def record_request(request:, materials:, task_context: context)
    owner.record_request(
      project_ref: request[:project_ref], request_ref: request[:request_ref], revision: request[:request_revision], request: request,
      expected_revision: nil, initial_materials: materials, task_context: task_context
    )
    owner.commit_initial_assignment(project_ref: request[:project_ref], request_ref: request[:request_ref], task_context: task_context)
  end

  it 'persists a local candidate and terminal effect without a successor or fleet handoff' do
    request = construct_request
    assignment = record_request(request: request, materials: [{ reference: 'source-local', role: 'source', bytes: source }])
    proposal = { format: 'whole_file', edits: [{ path: 'lib/local_example.rb', before: source, after: revised }] }

    result = with_task_context(context) do
      Legion::Extensions::Developer::Build::Helpers::Construction.new(**assignment, proposal: proposal).construct
    end

    expect(result).to include(success: true, status: 'task.completed', outcome: :constructed, candidate_ref: 'candidate-local')
    expect(result).not_to have_key(:next)
    candidate = owner.read_material(
      scope_ref: assignment[:scope_ref], operation_id: assignment[:operation_id], reference: result[:candidate_ref],
      digest: result[:candidate_digest], role: 'candidate', task_context: context
    )
    expect(candidate).to include(success: true)
    parsed = Legion::Extensions::Developer::Helpers::ProjectSchema.json_load(candidate[:material])
    expect(parsed.dig(:sources, :'lib/local_example.rb')).to eq(revised)
    expect(Legion::Data::Model::Local::Developer::Effect.on.count).to eq(1)
  end

  it 'persists a local standalone technical result from a declared candidate without a chain' do
    candidate = {
      schema: 1, claim: 'project_candidate', project_ref: 'local-result-project', request_ref: 'local-result-request', request_revision: 1,
      request_digest: 'd' * 64, scope_ref: 'local-result-scope', operation_id: 'construct-local', source_set_digest: 'e' * 64,
      sources: { 'lib/example.rb': source }, manifest: { 'lib/example.rb': { byte_length: source.bytesize, sha256: Digest::SHA256.hexdigest(source) } },
      diff: [], affected_paths: []
    }
    candidate_bytes = Legion::Extensions::Developer::Helpers::ProjectSchema.bytes(value: candidate)
    candidate_digest = Digest::SHA256.hexdigest(candidate_bytes)
    request = {
      schema: 1, project_ref: 'local-result-project', request_ref: 'local-result-request', request_revision: 1, scope_ref: 'local-result-scope',
      request_kind: 'construct', construction_policy: 'artifact_only',
      materials: [{ reference: 'candidate-seed-local', role: 'candidate', byte_length: candidate_bytes.bytesize, sha256: candidate_digest }],
      initial_assignment: { operation_id: 'result-local', max_bytes: 4096 },
      operations: {
        'result-local': {
          action: 'result', destination: { function_id: 18 }, input_ref: 'result-input-local', effect_receipt_ref: 'result-effect-local',
          materials: ['candidate-seed-local'], candidate_ref: 'candidate-seed-local', candidate_digest: candidate_digest,
          outputs: { result: { reference: 'result-local', role: 'result', max_bytes: 32_768, expected_absence: true } }
        }
      }
    }
    result_context = context.merge(task_id: 102, function_id: 18)
    assignment = record_request(
      request: request, materials: [{ reference: 'candidate-seed-local', role: 'candidate', bytes: candidate_bytes }], task_context: result_context
    )

    result = with_task_context(result_context) do
      Legion::Extensions::Developer::Build::Helpers::Results.new(**assignment).record
    end

    expect(result).to include(success: true, status: 'task.completed', outcome: :constructed, receipt_ref: 'result-local')
    receipt = owner.read_material(
      scope_ref: assignment[:scope_ref], operation_id: assignment[:operation_id], reference: result[:receipt_ref],
      digest: result[:receipt_digest], role: 'result', task_context: result_context
    )
    expect(receipt).to include(success: true)
    expect(Legion::Extensions::Developer::Helpers::ProjectSchema.json_load(receipt[:material])).to include(claim: 'technical_result')
    expect(Legion::Data::Model::Local::Developer::Effect.on.count).to eq(1)
  end

  it 'preserves the strict selector and refuses a tenantless fleet-shaped local context' do
    request = construct_request
    record_request(request: request, materials: [{ reference: 'source-local', role: 'source', bytes: source }])

    expect(Legion::Extensions::Developer::Build::Helpers::Assignment.custody_owner(task_context: context.merge(chain_id: 9)))
      .to eq(Legion::Extensions::Developer::Helpers::ProjectRequest)
    result = owner.initial_assignment(
      project_ref: request[:project_ref], request_ref: request[:request_ref], task_context: context.merge(relationship_id: 9)
    )

    expect(result).to include(success: false, reason: :local_fleet_handoff_forbidden)
    expect(Legion::Data::Model::Local::Developer::Effect.on.count).to eq(0)
  end
end
