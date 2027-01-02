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
          materials: ['source-local'], next_stage: 'result-local',
          outputs: {
            candidate:  { reference: 'candidate-local', role: 'candidate', max_bytes: 32_768, expected_absence: true },
            next_input: { reference: 'result-input-local', role: 'assignment', max_bytes: 4096, expected_absence: true }
          }
        },
        'result-local':    {
          action: 'result', destination: { function_id: 18 }, input_ref: 'result-input-local', effect_receipt_ref: 'result-effect-local',
          materials: ['candidate-local'], outputs: { result: { reference: 'result-local', role: 'result', max_bytes: 32_768, expected_absence: true } }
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

  def factory_bound_request
    request = construct_request
    factory_operation = {
      action: 'factory_receipt', destination: { function_id: 18 }, input_ref: 'factory-input-local',
      effect_receipt_ref: 'factory-effect-local', materials: %w[candidate-local selection-local],
      outputs: {
        project_report:  { reference: 'factory-report-local', role: 'project_report', max_bytes: 32_768, expected_absence: true },
        factory_receipt: { reference: 'factory-receipt-local', role: 'factory_receipt', max_bytes: 32_768, expected_absence: true }
      }
    }
    construction = request.fetch(:operations).fetch(:'construct-local').merge(
      next_stage:         'factory-local',
      terminal_selection: { target: 'factory_receipt', next_stage: 'factory-local' },
      outputs:            request.fetch(:operations).fetch(:'construct-local').fetch(:outputs).merge(
        terminal_selection: { reference: 'selection-local', role: 'terminal_selection', max_bytes: 4096, expected_absence: true },
        next_input:         { reference: 'factory-input-local', role: 'assignment', max_bytes: 4096, expected_absence: true }
      )
    )

    request.merge(operations: request.fetch(:operations).merge('construct-local': construction, 'factory-local': factory_operation))
  end

  def bound_context(request_digest:)
    binding = {
      chain_id: 7, chain_name: 'developer.construct.v1', root_function_id: 16, scope_kind: 'project', scope_ref: 'local-build-scope',
      tenant_id: nil, graph_revision: 'a' * 64, invocation_ref: 21, invocation_digest: request_digest,
      request_revision: 1, request_digest: request_digest, request_kind: 'construct'
    }
    context.merge(local_operation: true, chain_id: 7, parent_id: 100, master_id: 100, relationship_id: 43, entry_binding: binding)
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
    receipt = owner.admission_receipt(project_ref: request[:project_ref], request_ref: request[:request_ref], task_context: context)
    result_input = receipt.dig(:receipt, :result_assignments, 0)
    expect(result_input).to include(
      scope_ref: assignment[:scope_ref], operation_id: 'result-local', input_ref: 'result-input-local', input_digest: be_a(String),
      candidate_ref: 'candidate-local', candidate_digest: result[:candidate_digest]
    )
    expect(result).not_to have_key(:next)

    result_context = context.merge(task_id: 102, function_id: 18)
    terminal = with_task_context(result_context) do
      Legion::Extensions::Developer::Build::Helpers::Results.new(**result_input.slice(:scope_ref, :operation_id, :input_ref, :input_digest)).record
    end

    expect(terminal).to include(success: true, status: 'task.completed', outcome: :constructed, receipt_ref: 'result-local')
    material = owner.read_material(
      scope_ref: result_input[:scope_ref], operation_id: result_input[:operation_id], reference: terminal[:receipt_ref],
      digest: terminal[:receipt_digest], role: 'result', task_context: result_context
    )
    expect(material).to include(success: true)
    expect(Legion::Extensions::Developer::Helpers::ProjectSchema.json_load(material[:material])).to include(claim: 'technical_result')
    status = Legion::Extensions::Developer::Helpers::RequestStatus.read(
      project_ref: request[:project_ref], request_ref: request[:request_ref], task_context: result_context
    )
    expect(status).to include(success: true, status: 'task.completed', outcome: 'constructed',
                              receipt_ref: terminal[:receipt_ref], receipt_digest: terminal[:receipt_digest],
                              operation_id: result_input[:operation_id], input_ref: result_input[:input_ref], input_digest: result_input[:input_digest])
    expect(status[:result]).to include(claim: 'technical_result', candidate_ref: result[:candidate_ref], candidate_digest: result[:candidate_digest])
    expect(status[:effect]).to eq(terminal[:effect])
    expect(status).not_to have_key(:assessment)
    allow(owner).to receive(:read_material).and_wrap_original do |original, **arguments|
      read = original.call(**arguments)
      arguments[:reference] == terminal[:receipt_ref] ? read.merge(material: "#{read[:material]} ") : read
    end
    expect(Legion::Extensions::Developer::Helpers::RequestStatus.read(
             project_ref: request[:project_ref], request_ref: request[:request_ref], task_context: result_context
           )).to include(success: false, status: 'unavailable', reason: :digest_mismatch)
    expect(Legion::Data::Model::Local::Developer::Effect.on.count).to eq(2)
  end

  it 'replays a completed local construction without a duplicate candidate, effect, or result assignment' do
    request = construct_request
    assignment = record_request(request: request, materials: [{ reference: 'source-local', role: 'source', bytes: source }])
    proposal = { format: 'whole_file', edits: [{ path: 'lib/local_example.rb', before: source, after: revised }] }

    first = with_task_context(context) do
      Legion::Extensions::Developer::Build::Helpers::Construction.new(**assignment, proposal: proposal).construct
    end
    second = with_task_context(context) do
      Legion::Extensions::Developer::Build::Helpers::Construction.new(**assignment, proposal: proposal).construct
    end
    receipt = owner.admission_receipt(project_ref: request[:project_ref], request_ref: request[:request_ref], task_context: context)

    expect(second).to include(success: true, candidate_ref: first[:candidate_ref], candidate_digest: first[:candidate_digest])
    expect(receipt.dig(:receipt, :result_assignments)).to contain_exactly(include(reference: 'result-input-local'))
    expect(Legion::Data::Model::Local::Developer::Effect.on.count).to eq(1)
    expect(Legion::Data::Model::Local::Developer::Material.on.count).to eq(4)
  end

  it 'returns a Tasker-proven Factory four-reference next input only for a bound LOCAL child' do
    request = factory_bound_request
    saved = owner.record_request(
      project_ref: request[:project_ref], request_ref: request[:request_ref], revision: request[:request_revision], request: request,
      expected_revision: nil, initial_materials: [{ reference: 'source-local', role: 'source', bytes: source }], task_context: context
    )
    task_context = bound_context(request_digest: saved[:request_digest])
    assignment = owner.commit_initial_assignment(project_ref: request[:project_ref], request_ref: request[:request_ref], task_context: task_context)
    proposal = { format: 'whole_file', edits: [{ path: 'lib/local_example.rb', before: source, after: revised }] }
    manager = instance_double('TaskerManager')
    construction = Legion::Extensions::Developer::Build::Helpers::Construction.new(**assignment, proposal: proposal)
    allow(construction).to receive(:next_manager).and_return(manager)
    expect(manager).to receive(:next_assignment).with(task_id: 101, function_id: 18).and_return(
      success: true, task_id: 101, relationship: { action_id: 18 }
    )

    result = with_task_context(task_context) { construction.construct }

    expect(result).to include(
      success: true, construction_policy: 'artifact_only', terminal_selection: 'factory_receipt',
      next: { scope_ref: 'local-build-scope', operation_id: 'factory-local', input_ref: 'factory-input-local', input_digest: be_a(String) }
    )
    outputs = Legion::Extensions::Developer::Build::Runners::Construction.definition_for(:construct).fetch(:outputs)
    expect(outputs.keys).to include(*result.keys)
    expect(outputs.values_at(*result.keys)).to all(include(persist: true))
    expect(Legion::Data::Model::Local::Developer::Effect.on.count).to eq(1)
  end

  it 'keeps a real completed candidate but refuses a bound continuation when native proof is unavailable' do
    request = factory_bound_request
    saved = owner.record_request(project_ref: request[:project_ref], request_ref: request[:request_ref], revision: 1,
                                 request: request, expected_revision: nil, initial_materials: [{ reference: 'source-local', role: 'source', bytes: source }],
                                 task_context: context)
    task_context = bound_context(request_digest: saved[:request_digest])
    assignment = owner.commit_initial_assignment(project_ref: request[:project_ref], request_ref: request[:request_ref], task_context: task_context)
    construction = Legion::Extensions::Developer::Build::Helpers::Construction.new(
      **assignment, proposal: { format: 'whole_file', edits: [{ path: 'lib/local_example.rb', before: source, after: revised }] }
    )
    manager = double('native continuation proof')
    allow(construction).to receive(:next_manager).and_return(manager)
    allow(manager).to receive(:next_assignment).and_return(success: false, reason: :graph_revision_changed)

    result = with_task_context(task_context) { construction.construct }

    expect(result).to include(success: false, status: 'task.skipped', candidate_ref: 'candidate-local', reason: :graph_revision_changed)
    expect(result).not_to have_key(:next)
    expect(owner.effect(scope_ref: request[:scope_ref], operation_id: 'construct-local', task_context: task_context)).to include(state: :completed)
    expect(Legion::Data::Model::Local::Developer::Effect.on.count).to eq(1)
  end

  context 'with an explicitly declared implementation output' do
    let(:source) { "module LocalExample\n  def self.value(value:)\n    value\n  end\nend\n" }
    let(:revised) { "module LocalExample\n  def self.value(value:)\n    value + 1\n  end\nend\n" }

    it 'uses ordinary authoring once and reopens the identical actual implementation without execution' do
      request = construct_request
      operation = request[:operations].fetch(:'construct-local').except(:next_stage).merge(
        exec_manifest: { schema_version: 1, entries: [{ path: 'lib/local_example.rb', role: 'source', mode: 0o644 }],
                         entry: 'lib/local_example.rb', receiver: 'LocalExample', method: 'value', calling_convention: 'keyword', dependencies: [] },
        context:       { schema: 1, required: true, max_bytes: 4096, items: [{ label: 'lib/local_example.rb', reference: 'source-local', role: 'source',
                                                                     digest: Digest::SHA256.hexdigest(source), byte_length: source.bytesize }] },
        outputs:       { candidate:        { reference: 'candidate-local', role: 'candidate', max_bytes: 32_768, expected_absence: true },
                         implementation:   { reference: 'implementation-local', role: 'implementation', max_bytes: 65_536, expected_absence: true },
                         consumed_context: { reference: 'context-receipt-local', role: 'consumed_context', max_bytes: 65_536, expected_absence: true } }
      )
      request = request.merge(operations: { 'construct-local': operation })
      assignment = record_request(request: request, materials: [{ reference: 'source-local', role: 'source', bytes: source }])
      reply = synthetic_model_reply
      reply.message[:content] = Legion::JSON.dump({ format: 'whole_file', edits: [{ path: 'lib/local_example.rb', before: source, after: revised }] })
      allow(Legion::LLM).to receive(:chat).and_return(reply)
      Legion::Settings.with_overlay(extensions: { exec: Legion::Extensions::Exec.default_settings }) do
        arguments = assignment.slice(:scope_ref, :operation_id, :input_ref, :input_digest)
        first = with_task_context(context) { Legion::Extensions::Developer::Build::Runners::Construction.construct(**arguments) }
        replay = with_task_context(context) { Legion::Extensions::Developer::Build::Runners::Construction.construct(**arguments) }
        expect(first).to include(success: true, implementation_ref: 'implementation-local', implementation_digest: be_a(String))
        expect(replay).to include(first.slice(:candidate_ref, :candidate_digest, :implementation_ref, :implementation_digest,
                                              :implementation_source_set_digest, :consumed_context_ref, :consumed_context_digest))
        context_receipt = owner.read_material(scope_ref: request[:scope_ref], operation_id: 'construct-local', reference: first[:consumed_context_ref],
                                              digest: first[:consumed_context_digest], role: 'consumed_context', task_context: context)
        expect(Legion::JSON.load(context_receipt[:material]).dig(:consumption, :state)).to eq('unknown')
        expect(Legion::LLM).to have_received(:chat).once
        material = owner.read_material(scope_ref: request[:scope_ref], operation_id: 'construct-local', reference: first[:implementation_ref],
                                       digest: first[:implementation_digest], role: 'implementation', task_context: context)
        document = Legion::JSON.load(material[:material])
        manifest = Legion::Extensions::Exec::Helpers::SourceManifest.new(document: document[:manifest])
        expect(manifest.valid?(limits: document[:limits], adapter: 'ruby')).to be(true)
        expect(document[:manifest][:entries].first[:bytes]).to eq(revised)
        expect(document[:source_set_digest]).to eq(first[:implementation_source_set_digest])
        expect(document[:parent_source_manifest]).to eq(request[:source_manifest])
        expect(document).not_to have_key(:execution)
        expect(Legion::Data::Model::Local::Developer::Effect.on.count).to eq(1)
      end
    end
  end

  it 'projects a real observed String as ordinary source context and records unknown use honestly' do
    skip 'native manifest isolation is unavailable' unless Legion::Extensions::Exec::Helpers::IsolatedProcess.sandbox_available?
    producer = <<~'RUBY'
      module ContextProducer
        def self.call(value:)
          "Context こんにちは: #{value}\n"
        end
      end
    RUBY
    public_input = '{"value":7}'
    raw = "Context こんにちは: 7\n"
    digest = Digest::SHA256.hexdigest(producer)
    manifest = { schema_version: 1, entries: [{ path: 'producer.rb', role: 'source', mode: 0o644, byte_length: producer.bytesize,
                                                sha256: digest, material_ref: 'producer-source' }],
                 entry: 'producer.rb', receiver: 'ContextProducer', method: 'call', calling_convention: 'keyword', dependencies: [] }
    manifest[:source_set_digest] = Legion::Extensions::Exec::Helpers::SourceManifest.new(document: manifest).source_set_digest
    runtime = Legion::Extensions::Exec::Helpers::PublicCall.new.configured_runtime
    request = construct_request
    construct = request[:operations].fetch(:'construct-local').except(:next_stage).merge(
      context_projection: { schema: 1, label: 'producer:ordinary-context', max_bytes: 4096, required: true },
      outputs:            { candidate:        { reference: 'candidate-local', role: 'candidate', max_bytes: 32_768, expected_absence: true },
                            consumed_context: { reference: 'consumption-local', role: 'consumed_context', max_bytes: 32_768, expected_absence: true } },
      materials:          %w[source-local raw-context]
    )
    observe = { action: 'observe', destination: { function_id: 18 }, input_ref: 'observe-input', effect_receipt_ref: 'observe-effect',
                exec_manifest: manifest, runtime: runtime, public_input_ref: 'producer-input', public_input_digest: Digest::SHA256.hexdigest(public_input),
                materials: %w[producer-source producer-input], next_stage: 'construct-local',
                outputs: { observation: { reference: 'producer-observation', role: 'observation', max_bytes: 65_536, expected_absence: true },
                           context:     { reference: 'raw-context', role: 'context', max_bytes: 4096, expected_absence: true },
                           next_input:  { reference: 'construct-input-local', role: 'assignment', max_bytes: 16_384, expected_absence: true } } }
    extra = [{ reference: 'producer-source', role: 'source', bytes: producer }, { reference: 'producer-input', role: 'public_input', bytes: public_input }]
    request = request.merge(initial_assignment: { operation_id: 'observe-local', max_bytes: 16_384 },
                            materials:          request[:materials] + extra.map do |item|
                              item.slice(:reference, :role).merge(byte_length: item[:bytes].bytesize,
                                                                  sha256:      Digest::SHA256.hexdigest(item[:bytes]))
                            end,
                            operations:         { 'observe-local': observe, 'construct-local': construct })
    observer_context = context.merge(function_id: 18)
    assignment = record_request(request: request, materials: [{ reference: 'source-local', role: 'source', bytes: source }] + extra,
                                task_context: observer_context)
    Legion::Settings.with_overlay(extensions: { exec: Legion::Extensions::Exec.default_settings }) do
      observed = with_task_context(observer_context) do
        Legion::Extensions::Developer::Build::Runners::Construction.observe(**assignment.slice(:scope_ref, :operation_id, :input_ref, :input_digest))
      end
      expect(observed).to include(success: true, outcome: :observed)
      expect(observed[:effect].dig(:payload, :observed_result, :context_output, :digest)).to eq(Digest::SHA256.hexdigest(raw))
      receipt = owner.admission_receipt(project_ref: request[:project_ref], request_ref: request[:request_ref], task_context: observer_context)
      input = receipt.dig(:receipt, :result_assignments).find { |item| item[:operation_id] == 'construct-local' }
      reply = synthetic_model_reply
      reply.message[:content] = Legion::JSON.dump({ format: 'whole_file', edits: [{ path: 'lib/local_example.rb', before: source, after: revised }] })
      expect(Legion::LLM).to receive(:chat) do |message:, **|
        expect(message.b).to include(raw.b)
        expect(message).not_to include('"execution":')
        reply
      end
      built = with_task_context(context.merge(task_id: 102)) do
        Legion::Extensions::Developer::Build::Runners::Construction.construct(**input.slice(:scope_ref, :operation_id, :input_ref, :input_digest))
      end
      expect(built).to include(success: true, candidate_ref: 'candidate-local')
      use = owner.read_material(scope_ref: request[:scope_ref], operation_id: 'construct-local', reference: built[:consumed_context_ref],
                                digest: built[:consumed_context_digest], role: 'consumed_context', task_context: context.merge(task_id: 102))
      record = Legion::JSON.load(use[:material])
      expect(record.dig(:consumption, :state)).to eq('unknown')
      expect(record.dig(:consumption, :items, 0, :lineage, :raw_string_sha256)).to eq(Digest::SHA256.hexdigest(raw))
    end
  end

  it 'refuses a caller-modified local Results four-reference input without a result effect' do
    request = construct_request
    assignment = record_request(request: request, materials: [{ reference: 'source-local', role: 'source', bytes: source }])
    proposal = { format: 'whole_file', edits: [{ path: 'lib/local_example.rb', before: source, after: revised }] }
    with_task_context(context) do
      Legion::Extensions::Developer::Build::Helpers::Construction.new(**assignment, proposal: proposal).construct
    end
    receipt = owner.admission_receipt(project_ref: request[:project_ref], request_ref: request[:request_ref], task_context: context)
    input = receipt.dig(:receipt, :result_assignments, 0).slice(:scope_ref, :operation_id, :input_ref, :input_digest)
    result_context = context.merge(task_id: 102, function_id: 18)

    result = with_task_context(result_context) do
      Legion::Extensions::Developer::Build::Helpers::Results.new(**input, input_digest: 'f' * 64).record
    end

    expect(result).to include(success: false, status: 'task.skipped', reason: :digest_mismatch)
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
