# frozen_string_literal: true

# Native custody scenarios run in fresh controlled processes, so no test rebinds
# a model or installs a raw adapter. RSpec assertions/mocks remain the test boundary.
require_relative 'native_data_lifecycle'
require 'rspec/expectations'
require 'rspec/mocks'
require 'legion/tenant_context'
require 'legion/extensions/audit'

RSpec::Mocks.configuration.syntax = :expect

module DeveloperCustodyFixture
  include RSpec::Mocks::ExampleMethods
  include RSpec::Matchers
  extend self

  CASES = {
    'reopens two tenant namesakes with distinct binary bytes, revisions and exact native invocation references'   => :tenant_revisions,
    'retains intent, uncertainty and terminal evidence across interruption without performing an external effect' => :effect_lifecycle,
    'rejects missing tenants, invalid schemas, paths, digests and changed immutable bytes'                        => :invalid_custody,
    'retains one native identity for racing identical records'                                                    => :racing_records,
    'keeps pre-default loading optional and rejects changes to an active native request binding'                  => :active_binding,
    'validates declared source bytes, finite strategy and edits while retaining explicit dependency changes'      => :source_contract,
    'reproduces both shared vectors using the loaded native Legion JSON adapter'                                  => :canonical_vectors,
    'commits one declared initial assignment after immutable request custody without an effect or child'          => :initial_assignment,
    'recovers the identical winner after losing an effect compare-and-swap'                                       => :identical_cas,
    'rejects the contradictory winner after losing an effect compare-and-swap'                                    => :contradictory_cas,
    'preserves earlier native writes when a later material conflicts without an application transaction'          => :partial_materials,
    'stores a genuine supported pending approval without returning an approval or starting external effects'      => :native_pending_approval,
    'commits assessment material before a lost acknowledgement'                                                   => :material_ack_write,
    'recovers assessment material after owner reconnect'                                                          => :material_ack_read,
    'rejects ineligible or stale material recovery intents'                                                       => :material_recovery_boundaries,
    'persists one exact native origin association across owner resolution'                                        => :origin_association
  }.freeze

  def identical_cas(**)
    compare_and_swap_case(output: 2, accepted: true)
  end

  def contradictory_cas(**)
    compare_and_swap_case(output: 3, accepted: false)
  end

  def schema(**)
    Legion::Extensions::Developer::Helpers::ProjectSchema
  end

  def context(**)
    { tenant_id: 'tenant-a', task_id: 8, master_id: 3, parent_id: 3, function_id: 17 }
  end

  def operation(**)
    { action: 'observe', destination: { function_id: 17 }, input_ref: 'input-1', effect_receipt_ref: 'effect-8', materials: ['source-1'],
      outputs: { observation: { reference: 'observation-8', role: 'observation', max_bytes: 1024, expected_absence: true },
                 next_input:  { reference: 'grade-input-1', role: 'assignment', max_bytes: 4096, expected_absence: true } } }
  end

  def request(**)
    { schema: 1, project_ref: 'project-1', request_ref: 'request-1', request_revision: 1, scope_ref: 'scope-1',
      request_kind: 'construct', construction_policy: 'independently_assessed', materials: [],
      operations: { 'observe-1': operation,
                    'grade-1':   { action: 'grade', destination: { function_id: 18 }, input_ref: 'grade-input-1', effect_receipt_ref: 'effect-grade-1',
                                 outputs: { assessment: { reference: 'assessment-1', role: 'assessment', max_bytes: 1024, expected_absence: true } } } } }
  end

  def save_request(value: request, task_context: context, expected_revision: nil, initial_materials: [], **)
    Legion::Extensions::Developer::Helpers::ProjectRequest.record_request(
      project_ref: value[:project_ref], request_ref: value[:request_ref], revision: value[:request_revision], request: value,
      expected_revision: expected_revision, initial_materials: initial_materials, task_context: task_context
    )
  end

  def prepare_assignment(saved:, task_context: context, **)
    row = Legion::Extensions::Developer::Data::Model::DeveloperRequest.reopen(
      invocation_ref: saved[:invocation_ref], invocation_digest: saved[:invocation_digest],
      task_context: task_context
    )
    declared = row.request.fetch(:operations).fetch(:'observe-1')
    assignment = { schema: 1, project_ref: 'project-1', request_ref: 'request-1', request_revision: 1, request_digest: saved[:request_digest],
                   scope_ref: 'scope-1', operation_id: 'observe-1', action: 'observe', destination: declared[:destination], output_scope: 'scope-1',
                   outputs: declared[:outputs], effect_receipt_ref: 'effect-8', next_stage: 'grade', construction_policy: 'independently_assessed' }
    bytes = schema.bytes(value: assignment)
    Legion::Extensions::Developer::Data::Model::DeveloperMaterial.commit(request: row, reference: 'input-1', role: 'assignment', bytes: bytes,
                                                                         task_context: task_context)
    [assignment, schema.digest(bytes: bytes)]
  end

  def effect_payload(saved:, input_digest:, task_context: context, identity: nil, observed_result: {}, **)
    { schema: 1, action: 'observe', destination: { function_id: 17 },
      request: { tenant_id: task_context[:tenant_id], project_ref: 'project-1', request_ref: 'request-1', request_revision: 1,
        request_digest: saved[:request_digest] },
      input: { reference: 'input-1', digest: input_digest }, effect: { kind: 'process', identity: identity, task_id: 8, root_task_id: 3 },
        observed_result: observed_result }
  end

  def transition(payload:, from: :absent, state: :admitted, previous: {}, task_context: context, **)
    Legion::Extensions::Developer::Helpers::ProjectRequest.commit_effect(
      scope_ref: 'scope-1', operation_id: 'observe-1', input_digest: payload.dig(:input, :digest), expected_state: from,
      state: state, payload: payload, task_context: task_context, expected_generation: previous[:generation],
      expected_receipt_digest: previous[:transition_digest]
    )
  end

  def tenant_revisions(**)
    saved = %w[tenant-a tenant-b].map do |tenant_id|
      task_context = context.merge(tenant_id: tenant_id)
      bytes = "\x00\xff#{tenant_id}\r\n".b
      value = request.merge(materials: [{ reference: 'source-1', role: 'source', byte_length: bytes.bytesize, sha256: schema.digest(bytes: bytes) }])
      result = save_request(value: value, task_context: task_context, initial_materials: [{ reference: 'source-1', role: 'source', bytes: bytes }])
      expect(result[:success]).to be true
      [result, task_context, bytes]
    end
    second = request.merge(request_revision: 2, scope_ref: 'scope-2', context: 'new exact input')
    revision_two = save_request(value: second, expected_revision: 1)
    expect(revision_two).to include(success: true, request_revision: 2, invocation_digest: revision_two[:request_digest])
    expect(revision_two[:invocation_ref]).not_to eq(saved.first.first[:invocation_ref])
    expect(Legion::Extensions::Developer::Helpers::ProjectRequest.resolve_request(project_ref: 'project-1', request_ref: 'request-1',
                                                                                  task_context: context)).to include(reason: :request_revision_ambiguous)
    expect(save_request(value: second.merge(context: 'conflict'), expected_revision: 1)).to include(reason: :request_conflict)
    verify_saved_revisions(records: saved)
    reopened = Legion::Extensions::Developer::Data::Model::DeveloperRequest.reopen(
      invocation_ref: revision_two[:invocation_ref],
      invocation_digest: revision_two[:invocation_digest], task_context: context
    )
    expect(reopened.request).to eq(second)
    expect(reopened[:invocation_association]).to be_nil
  end

  def verify_saved_revisions(records:, **)
    records.each do |result, task_context, bytes|
      row = Legion::Extensions::Developer::Data::Model::DeveloperRequest.reopen(
        invocation_ref: result[:invocation_ref], invocation_digest: result[:invocation_digest],
        task_context: task_context
      )
      expect(row.request[:request_revision]).to eq(1)
      bound = task_context.merge(entry_binding: { tenant_id: task_context[:tenant_id], request_revision: 1, request_digest: result[:request_digest],
scope_ref: 'scope-1' })
      expect(Legion::Extensions::Developer::Helpers::ProjectRequest.resolve_request(project_ref: 'project-1', request_ref: 'request-1',
                                                                                    task_context: bound)).to include(request_digest: result[:request_digest])
      expect(Legion::Extensions::Developer::Helpers::ProjectRequest.read_material(
               scope_ref: 'scope-1', operation_id: 'observe-1', reference: 'source-1',
               digest: schema.digest(bytes: bytes), role: 'source',
               task_context: bound
             )).to include(success: true, material: bytes)
    end
  end

  def origin_association(**)
    saved = save_request
    args = { project_ref: 'project-1', request_ref: 'request-1' }
    binding = {
      chain_id: 9, chain_name: 'developer.construct.v1', root_function_id: 17, scope_kind: 'project', scope_ref: 'scope-1',
      tenant_id: 'tenant-a', request_revision: 1, request_digest: saved[:request_digest], request_kind: 'construct',
      graph_revision: 'a' * 64, invocation_ref: saved[:invocation_ref], invocation_digest: saved[:invocation_digest]
    }
    prepared = Legion::TenantContext.with('tenant-a') do
      Legion::Extensions::Developer::Helpers::ProjectRequest.prepare_origin(
        function_id: 17, args: args, origin: { invocation_ref: saved[:invocation_ref], invocation_digest: saved[:invocation_digest] }
      )
    end
    frozen = Legion::Extensions::Developer::Helpers::ProjectRequest.freeze_origin(
      invocation_ref: saved[:invocation_ref], invocation_digest: saved[:invocation_digest], function_id: 17, args: args,
      idempotency_key: 'fleet-origin-1', entry_binding: binding, task_context: context
    )
    resolved = Legion::TenantContext.with('tenant-a') do
      Legion::Extensions::Developer::Helpers::ProjectRequest.resolve_origin(
        function_id: 17, args: args, origin: { invocation_ref: saved[:invocation_ref], invocation_digest: saved[:invocation_digest] }
      )
    end

    expect(frozen).to include(success: true, function_id: 17, args: args, entry_binding: binding)
    expect(prepared).to include(
      success: true, root_function_id: 17, invocation_ref: saved[:invocation_ref], request_kind: 'construct', tenant_id: 'tenant-a',
      idempotency_key: match(/\A[0-9a-f]{64}\z/)
    )
    expect(resolved).to include(
      success: true, invocation_ref: saved[:invocation_ref], root_function_id: 17, chain_id: 9,
      request_revision: 1, request_digest: saved[:request_digest], request_kind: 'construct'
    )
    expect(Legion::Extensions::Developer::Helpers::ProjectRequest.freeze_origin(
             invocation_ref: saved[:invocation_ref], invocation_digest: saved[:invocation_digest], function_id: 17, args: args,
             idempotency_key: 'fleet-origin-other', entry_binding: binding, task_context: context
           )).to include(success: false, reason: :request_conflict)
    expect(Legion::TenantContext.with('tenant-a') do
      Legion::Extensions::Developer::Helpers::ProjectRequest.resolve_origin(
        function_id: 17, args: args.merge(request_ref: 'other-request'),
        origin: { invocation_ref: saved[:invocation_ref], invocation_digest: saved[:invocation_digest] }
      )
    end).to include(success: false, reason: :origin_conflict)
  end

  def effect_lifecycle(**)
    receipts = %w[tenant-a tenant-b].map { |tenant_id| persist_effect_trace(tenant_id: tenant_id) }
    receipts.each do |saved, task_context, completed|
      expect(Legion::Extensions::Developer::Helpers::ProjectRequest.effect(scope_ref: 'scope-1', operation_id: 'observe-1',
                                                                           task_context: task_context)).to eq(completed)
      next_operation = request[:operations][:'grade-1']
      next_input = { schema: 1, project_ref: 'project-1', request_ref: 'request-1', request_revision: 1, request_digest: saved[:request_digest],
        scope_ref: 'scope-1',
                     operation_id: 'grade-1', action: 'grade', destination: next_operation[:destination], output_scope: 'scope-1',
                       outputs: next_operation[:outputs],
                     effect_receipt_ref: 'effect-grade-1', predecessor_effect_ref: completed[:receipt][:reference],
                     predecessor_effect_digest: completed[:receipt][:digest], next_stage: 'results', construction_policy: 'independently_assessed' }
      bytes = schema.bytes(value: next_input)
      material = Legion::Extensions::Developer::Helpers::ProjectRequest.commit_material(
        scope_ref: 'scope-1', operation_id: 'observe-1', role: 'assignment', bytes: bytes, expected_absence: true,
        task_context: task_context
      )
      expect(material).to include(success: true, reference: 'grade-input-1', digest: schema.digest(bytes: bytes))
      expect(Legion::Extensions::Developer::Helpers::ProjectRequest.commit_material(
               scope_ref: 'scope-1', operation_id: 'observe-1', role: 'assignment', bytes: bytes, expected_absence: true,
               task_context: task_context
             )).to eq(material)
      child = task_context.merge(task_id: 9, parent_id: 8, function_id: 18)
      expect(Legion::Extensions::Developer::Helpers::ProjectRequest.resolve_assignment(
               scope_ref: 'scope-1', operation_id: 'grade-1', input_ref: material[:reference], input_digest: material[:digest],
               action: 'grade', task_context: child
             )).to include(success:    true,
                           assignment: next_input)
      expect(Legion::Extensions::Developer::Helpers::ProjectRequest.resolve_assignment(
               scope_ref: 'scope-1', operation_id: 'grade-1', input_ref: material[:reference], input_digest: material[:digest],
               action: 'grade', task_context: child.merge(parent_id: 99)
             )).to include(reason: :effect_conflict)
    end
    expect(receipts.map { |_, _, completed| completed[:receipt][:digest] }.uniq.size).to eq(2)
  end

  def persist_effect_trace(tenant_id:, **)
    task_context = context.merge(tenant_id: tenant_id)
    saved = save_request(value: request.merge(context: tenant_id), task_context: task_context)
    _, input_digest = prepare_assignment(saved: saved, task_context: task_context)
    intent = effect_payload(saved: saved, input_digest: input_digest, task_context: task_context)
    admitted = transition(payload: intent, task_context: task_context)
    expect(admitted).to include(success: true, state: :admitted, receipt: nil, generation: 1)
    expect(transition(payload: intent, task_context: task_context)).to eq(admitted)
    uncertain = transition(payload: intent, from: :admitted, state: :uncertain, previous: admitted, task_context: task_context)
    expect(uncertain).to include(success: true, state: :uncertain)
    actual = intent.merge(effect: intent[:effect].merge(identity: "execution-#{tenant_id}"), observed_result: { status: 'completed', output: 2 })
    started = actual.merge(observed_result: { status: 'submitted' })
    submitted = transition(payload: started, from: :uncertain, state: :submitted, previous: uncertain, task_context: task_context)
    expect(submitted).to include(success: true, state: :submitted)
    expect(transition(payload: started, from: :uncertain, state: :submitted, previous: uncertain, task_context: task_context)).to eq(submitted)
    completed = complete_effect_trace(actual: actual, started: started, submitted: submitted, admitted: admitted, task_context: task_context)
    [saved, task_context, completed]
  end

  def complete_effect_trace(actual:, started:, submitted:, admitted:, task_context:, **)
    uncertain = transition(payload: started, from: :submitted, state: :uncertain, previous: submitted, task_context: task_context)
    expect(transition(payload: actual, from: :uncertain, state: :completed, previous: admitted,
                      task_context: task_context)).to include(reason: :effect_conflict)
    completed = transition(payload: actual, from: :uncertain, state: :completed, previous: uncertain, task_context: task_context)
    expect(completed).to include(success: true, state: :completed)
    expect(transition(payload: actual, from: :uncertain, state: :completed, previous: uncertain, task_context: task_context)).to eq(completed)
    expect(transition(payload: actual.merge(observed_result: { output: 3 }), from: :completed, state: :completed, previous: completed,
                      task_context: task_context)).to include(reason: :effect_conflict)
    completed
  end

  def invalid_custody(**)
    expect(save_request(task_context: context.except(:tenant_id))).to include(reason: :tenant_scope_unavailable)
    expect(save_request(expected_revision: '0')).to include(reason: :invalid_manifest)
    [request.merge(schema: 2), request.merge(construction_policy: 'other'), request.merge(materials: [1]), request.merge(permitted_edits: [{ path: '../escape',
      action: 'create', expected_absence: true }]),
     request.merge(permitted_edits: [{ path: 'lib/a/', action: 'create', expected_absence: true }]),
     request.merge(permitted_edits: %w[lib/a lib/a/b].map { |path| { path: path, action: 'create', expected_absence: true } })].each do |value|
      expect(save_request(value: value)[:success]).to be false
    end
    expect(Legion::Extensions::Developer::Data::Model::DeveloperRequest.count).to eq(0)
    verify_invalid_effect_and_material
    verify_unavailable_storage
  end

  def verify_invalid_effect_and_material(**)
    saved = save_request
    _, input_digest = prepare_assignment(saved: saved)
    payload = effect_payload(saved: saved, input_digest: input_digest)
    expect(transition(payload: payload, task_context: context.merge(function_id: 18))).to include(reason: :invalid_manifest)
    admitted = transition(payload: payload)
    refused_payload = payload.merge(observed_result: { reason: 'not_started' })
    refused = transition(payload: refused_payload, from: :admitted, state: :refused, previous: admitted)
    expect(refused).to include(success: true, state: :refused, receipt: nil)
    expect(transition(payload: refused_payload, from: :admitted, state: :refused, previous: admitted)).to eq(refused)
    expect(Legion::Extensions::Developer::Helpers::ProjectRequest.read_material(
             scope_ref: 'scope-1', operation_id: 'observe-1', reference: 'input-1', digest: '0' * 64, role: 'assignment',
             task_context: context
           )).to include(reason: :digest_mismatch)
    expect(Legion::Extensions::Developer::Helpers::ProjectRequest.commit_material(
             scope_ref: 'scope-1', operation_id: 'observe-1', role: 'observation', bytes: '1.5', expected_absence: true,
             task_context: context
           )).to include(success: true)
    expect(Legion::Extensions::Developer::Helpers::ProjectRequest.commit_material(
             scope_ref: 'scope-1', operation_id: 'observe-1', role: 'observation', bytes: '2.5', expected_absence: true,
             task_context: context
           )).to include(reason: :material_conflict)
  end

  def verify_unavailable_storage(**)
    Legion::Settings.with_overlay(extensions: { developer: { custody: { enabled: false } } }) do
      expect(Legion::Extensions::Developer.data_required?).to be false
      expect(Legion::Extensions::Developer::Helpers::ProjectRequest.effect(scope_ref: 'scope-1', operation_id: 'observe-1',
                                                                           task_context: context)).to include(reason: :custody_unavailable)
    end
    Legion::Settings.with_overlay(data: { connected: false }) do
      expect(Legion::Extensions::Developer::Helpers::ProjectRequest.effect(scope_ref: 'scope-1', operation_id: 'observe-1',
                                                                           task_context: context)).to include(reason: :custody_unavailable)
    end
    allow(Legion::Extensions::Developer::Data::Model::DeveloperRequest).to receive(:where).and_raise(Sequel::DatabaseError, 'storage unavailable')
    expect(Legion::Extensions::Developer::Helpers::ProjectRequest.effect(scope_ref: 'scope-1', operation_id: 'observe-1',
                                                                         task_context: context)).to eq(success: false, reason: :custody_unavailable)
    allow(Legion::Extensions::Developer::Data::Model::DeveloperRequest).to receive(:where).and_raise(NoMethodError, 'programming error')
    expect do
      Legion::Extensions::Developer::Helpers::ProjectRequest.effect(scope_ref: 'scope-1', operation_id: 'observe-1',
                                                                    task_context: context)
    end.to raise_error(NoMethodError)
  end

  def racing_records(**)
    start = Queue.new
    request_threads = Array.new(2) do
      Thread.new do
        start.pop
        test_settings = Legion::Extensions::Developer.default_settings
        test_settings[:custody][:enabled] = true
        Legion::Settings.with_overlay(extensions: { developer: test_settings }) { save_request }
      end
    end
    2.times { start << true }
    saved_requests = request_threads.map(&:value)
    expect(saved_requests.uniq.size).to eq(1)
    saved = saved_requests.first
    _, input_digest = prepare_assignment(saved: saved)
    payload = effect_payload(saved: saved, input_digest: input_digest)
    threads = Array.new(2) do
      Thread.new do
        start.pop
        test_settings = Legion::Extensions::Developer.default_settings
        test_settings[:custody][:enabled] = true
        Legion::Settings.with_overlay(extensions: { developer: test_settings }) { transition(payload: payload) }
      end
    end
    2.times { start << true }
    results = threads.map(&:value)
    expect(results.first).to include(success: true, generation: 1)
    expect(results.uniq.size).to eq(1)
    expect(Legion::Extensions::Developer::Data::Model::DeveloperEffect.count).to eq(1)
  end

  def active_binding(**)
    Legion::Settings.with_overlay(extensions: { developer: nil }) do
      expect(Legion::Extensions::Developer.data_required?).to be false
    end
    expect(Legion::Extensions::Developer.data_required?).to be true
    saved = save_request
    second = save_request(value: request.merge(request_revision: 2, scope_ref: 'scope-2'), expected_revision: 1)
    binding = { tenant_id: 'tenant-a', request_revision: 1, request_digest: saved[:request_digest], scope_ref: 'scope-1' }
    Thread.current[:legion_context] = context.merge(entry_binding: binding)
    forged = context.merge(entry_binding: binding.merge(request_revision: 2, request_digest: second[:request_digest], scope_ref: 'scope-2'))
    expect(Legion::Extensions::Developer::Helpers::ProjectRequest.resolve_request(project_ref: 'project-1', request_ref: 'request-1',
                                                                                  task_context: forged)).to include(reason: :effect_conflict)
  end

  def compare_and_swap_case(output:, accepted:, **)
    saved = save_request
    _, input_digest = prepare_assignment(saved: saved)
    intent = effect_payload(saved: saved, input_digest: input_digest)
    admitted = transition(payload: intent)
    started = intent.merge(effect: intent[:effect].merge(identity: 'execution-9'))
    submitted = transition(payload: started, from: :admitted, state: :submitted, previous: admitted)
    actual = started.merge(observed_result: { status: 'completed', output: 2 })
    winner = actual.merge(observed_result: actual[:observed_result].merge(output: output))
    encoded = schema.bytes(value: winner)
    digest = schema.digest(bytes: encoded)
    inserted = false
    model = Legion::Extensions::Developer::Data::Model::DeveloperEffect

    # Inject competing evidence at the conditional-write boundary.
    # The original conditional SQL still executes against the real test Data store.
    allow(model).to receive(:conditional_transition).and_wrap_original do |original, **comparison|
      unless inserted
        inserted = true
        winner_values = comparison.fetch(:values).merge(state: 'completed', generation: submitted[:generation] + 1,
                                                        payload_bytes: encoded, payload_digest: digest,
                                                        evidence_bytes: encoded, evidence_digest: digest)
        expect(original.call(**comparison, values: winner_values)).to eq(1)
      end
      original.call(**comparison)
    end

    result = transition(payload: actual, from: :submitted, state: :completed, previous: submitted)
    expect(inserted).to be true
    observed = Legion::Extensions::Developer::Helpers::ProjectRequest.effect(scope_ref: 'scope-1', operation_id: 'observe-1', task_context: context)
    expect(observed).to include(success: true, state: :completed, generation: submitted[:generation] + 1,
                                receipt: { reference: 'effect-8', digest: digest, payload: winner })
    if accepted
      expect(result).to include(success: true, state: :completed, generation: submitted[:generation] + 1,
                                receipt: { reference: 'effect-8', digest: digest, payload: actual })
    else
      expect(result).to include(success: false, reason: :effect_conflict)
    end
  end

  def assessment_material(tenant_id:, role: 'assessment', admit: true, kind: 'material', commit: true, **)
    task_context = context.merge(tenant_id: tenant_id)
    Legion::Data::Model::Tenant.create(tenant_id: tenant_id, name: 'Synthetic material recovery')
    source = 'original assessment source'
    outputs = operation[:outputs].merge(observation: operation[:outputs][:observation].merge(role: role))
    value = request.merge(materials:  [{ reference: 'source-1', role: 'source', byte_length: source.bytesize, sha256: schema.digest(bytes: source) }],
                          operations: request[:operations].merge('observe-1': operation.merge(outputs: outputs)))
    saved = save_request(value: value, task_context: task_context, initial_materials: [{ reference: 'source-1', role: 'source', bytes: source }])
    expect(saved).to include(success: true)
    task_context = task_context.merge(entry_binding: { tenant_id: tenant_id, request_revision: 1,
                                                      request_digest: saved[:request_digest], scope_ref: 'scope-1' })
    _, input_digest = prepare_assignment(saved: saved, task_context: task_context)
    payload = effect_payload(saved: saved, input_digest: input_digest, task_context: task_context)
    payload = payload.merge(effect: payload[:effect].merge(kind: kind))
    prior = transition(payload: payload, task_context: task_context) if admit
    expect(prior).to include(success: true, state: :admitted, receipt: nil) if admit
    bytes = Legion::JSON.dump({ score: 0.5, accepted: false, evidence: 'actual pure assessment bytes' })
    if commit
      receipt = Legion::Extensions::Developer::Helpers::ProjectRequest.commit_material(
        scope_ref: 'scope-1', operation_id: 'observe-1', role: role, bytes: bytes, expected_absence: true, task_context: task_context
      )
      expect(receipt).to include(success: true, reference: 'observation-8')
    end
    { context: task_context, payload: payload, prior: prior, receipt: receipt, bytes: bytes, role: role }
  end

  def material_ack_write(**)
    records = [%w[tenant-admitted assessment], %w[tenant-uncertain project_measurement]].map do |tenant_id, role|
      record = assessment_material(tenant_id: tenant_id, role: role)
      if role == 'project_measurement'
        record[:prior] = transition(payload: record[:payload], from: :admitted, state: :uncertain,
                                    previous: record[:prior], task_context: record[:context])
        expect(record[:prior]).to include(success: true, state: :uncertain, receipt: nil)
      end
      record
    end
    # Expected data is for the owning full-suite observer, never a supplied acknowledgement.
    File.binwrite(File.join(Dir.pwd, 'material-recovery-expected.json'), Legion::JSON.dump(records))
  end

  def recover_material(record:, **overrides)
    Legion::Extensions::Developer::Helpers::ProjectRequest.read_material(
      scope_ref: 'scope-1', operation_id: 'observe-1', reference: 'observation-8', digest: nil,
      role: record[:role], task_context: record[:context], **overrides
    )
  end

  def material_ack_read(**)
    records = Legion::JSON.load(File.binread(File.join(Dir.pwd, 'material-recovery-expected.json')))
    records.each { |record| verify_recovered_material(record: record) }
    expect(Legion::Extensions::Developer::Data::Model::DeveloperEffect.count).to eq(2)
    expect(Legion::Extensions::Developer::Data::Model::DeveloperMaterial.count).to eq(6)
  end

  def verify_recovered_material(record:, **)
    before = Legion::Extensions::Developer::Helpers::ProjectRequest.effect(scope_ref: 'scope-1', operation_id: 'observe-1', task_context: record[:context])
    expect(before).to include(success: true, state: record[:prior][:state].to_sym, receipt: nil)
    recovered = recover_material(record: record)
    expect(recovered).to eq(record[:receipt].merge(material: record[:bytes]))
    expect(Legion::Extensions::Developer::Helpers::ProjectRequest.effect(scope_ref: 'scope-1', operation_id: 'observe-1',
                                                                         task_context: record[:context])).to eq(before)
    payload = record[:payload].merge(effect:          record[:payload][:effect].merge(identity: recovered[:reference]),
                                     observed_result: recovered.slice(:success, :reference, :digest, :byte_length))
    submitted = transition(payload: payload, from: before[:state], state: :submitted, previous: before, task_context: record[:context])
    expect(submitted).to include(success: true, state: :submitted)
    known = recover_material(record: record, digest: recovered[:digest])
    expect(known).to eq(success: true, material: record[:bytes], reference: recovered[:reference], digest: recovered[:digest])
    completed = transition(payload: payload, from: :submitted, state: :completed, previous: submitted, task_context: record[:context])
    expect(completed).to include(success: true, state: :completed, receipt: submitted[:receipt])
    expect(transition(payload: payload, from: :submitted, state: :completed, previous: submitted, task_context: record[:context])).to eq(completed)
  end

  def material_recovery_boundaries(**)
    record = assessment_material(tenant_id: 'tenant-guarded')
    [
      { reference: 'input-1', role: 'assignment' }, { reference: 'source-1', role: 'source' },
      { role: 'project_measurement' }, { digest: '0' * 64 }, { digest: false }, { digest: 123 },
      { task_context: record[:context].merge(task_id: 99) },
      { task_context: record[:context].merge(master_id: 99) },
      { task_context: record[:context].merge(function_id: 18) },
      { task_context: record[:context].merge(entry_binding: record[:context][:entry_binding].merge(request_revision: 2)) }
    ].each do |mismatch|
      expect(recover_material(record: record, **mismatch)).to include(success: false)
    end
    [['tenant-no-admission', { admit: false }], ['tenant-wrong-kind', { kind: 'process' }],
     ['tenant-no-output', { commit: false }]].each do |tenant_id, options|
      other = assessment_material(tenant_id: tenant_id, **options)
      expect(recover_material(record: other)).to include(success: false)
    end
    expect(recover_material(record: record, digest: record[:receipt][:digest])).to eq(
      success: true, material: record[:bytes], reference: 'observation-8', digest: record[:receipt][:digest]
    )
    bad_payload = record[:payload].merge(effect: record[:payload][:effect].merge(identity: record[:receipt][:reference]), observed_result: { score: 0.5 })
    expect(transition(payload: bad_payload, from: :admitted, state: :submitted, previous: record[:prior],
                      task_context: record[:context])).to include(success: false, reason: :invalid_manifest)
    expect(Legion::Extensions::Developer::Helpers::ProjectRequest.effect(scope_ref: 'scope-1', operation_id: 'observe-1',
                                                                         task_context: record[:context])).to eq(record[:prior])
  end

  def native_pending_approval(**)
    expect(defined?(Legion::Extensions::Audit::Transport::Messages::Audit)).to be_nil
    receipt = nil
    allow(Legion::Extensions::Developer::Helpers::Shipping).to receive(:check_consent)
      .and_return(domain: 'fleet.shipping', tier: :consult, allowed: false, needs_notify: false, needs_consult: true, human_only: false)
    allow(Legion::Extensions::Audit::Runners::ApprovalQueue).to receive(:submit).and_wrap_original do |native, **submission|
      receipt = native.call(**submission)
    end
    expect(Legion::Extensions::Github::Client).not_to receive(:new)
    expect(Legion::Extensions::Exec::Helpers::Worktree).not_to receive(:remove)
    item = { work_item_id: 'native-approval-fixture', source_ref: 'synthetic/approval#1',
             config: { escalation: { consent_domain: 'fleet.shipping' } }, pipeline: { stage: 'validated', trace: [] } }
    result = Legion::Settings.with_overlay(fleet: { workspace: { worktree_base: Dir.pwd } }) do
      Legion::Extensions::Developer::Runners::Ship.finalize(work_item: item)
    end
    expect(result).to include(success: true, awaiting_approval: true, work_item: item)
    expect(result.dig(:work_item, :pipeline)).not_to have_key(:resumed)
    expect(receipt).to include(success: true, status: 'pending')
    stored = Legion::Extensions::Audit::Runners::ApprovalQueue.show_approval(id: receipt.fetch(:approval_id))
    expect(stored).to include(success: true)
    expect(stored.dig(:approval, :status)).to eq('pending')
    payload = Legion::JSON.load(stored.fetch(:approval).fetch(:payload))
    expect(payload.dig(:data, :work_item, :pipeline, :resumed)).to be true
    expect(Legion::Settings[:transport][:connected]).not_to be true
  end

  def partial_materials(**)
    existing_bytes = 'other immutable owner'
    existing = request.merge(project_ref: 'other-project', request_ref: 'other-request',
                             materials: [{ reference: 'source-2', role: 'source', byte_length: existing_bytes.bytesize,
                                           sha256: schema.digest(bytes: existing_bytes) }])
    expect(save_request(value: existing, initial_materials: [{ reference: 'source-2', role: 'source', bytes: existing_bytes }])).to include(success: true)
    materials = [{ reference: 'source-1', role: 'source', bytes: 'first committed bytes' },
                 { reference: 'source-2', role: 'source', bytes: 'conflicting request bytes' }]
    declarations = materials.map do |material|
      material.slice(:reference, :role).merge(byte_length: material[:bytes].bytesize, sha256: schema.digest(bytes: material[:bytes]))
    end
    result = save_request(value: request.merge(materials: declarations), initial_materials: materials)
    expect(result).to include(success: false, reason: :material_conflict)
    row = Legion::Extensions::Developer::Data::Model::DeveloperRequest.resolve_record(project_ref: 'project-1', request_ref: 'request-1', task_context: context)
    first = Legion::Extensions::Developer::Data::Model::DeveloperMaterial.read_record(request_id: row[:id], scope_ref: row[:scope_ref], reference: 'source-1',
                                                                                      task_context: context)
    expect(first[:material]).to eq(materials.first[:bytes])
    expect do
      Legion::Extensions::Developer::Data::Model::DeveloperMaterial.read_record(request_id: row[:id], scope_ref: row[:scope_ref], reference: 'source-2',
                                                                                task_context: context)
    end.to raise_error(Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid, 'unavailable_material')
  end

  def source_contract(**)
    bytes = "original\n"
    digest = schema.digest(bytes: bytes)
    source = { schema: 1, revision: 1, entries: [{ path: 'lib/source.rb', role: 'source', mode: '100644', byte_length: bytes.bytesize,
                                                sha256: digest, material_ref: 'source-1' }],
               dependencies: [{ name: 'example', revision: '>= 2.0' }], calling_convention: { entry_path: 'lib/source.rb', function: 'call' } }
    value = request.merge(materials: [{ reference: 'source-1', role: 'source', byte_length: bytes.bytesize, sha256: digest }],
                          source_manifest: source, permitted_edits: [{ path: 'lib/source.rb', action: 'replace', prior_digest: digest }],
                          strategy: { max_model_requests: 1, max_tool_calls: 0, max_revisions: 1, prior_requests: [] })
    material = [{ reference: 'source-1', role: 'source', bytes: bytes }]
    expect(save_request(value:             value.merge(strategy: value[:strategy].merge(max_model_requests: -1)),
                        initial_materials: material)).to include(reason: :invalid_manifest)
    expect(save_request(value: value, initial_materials: material.map { |item| item.merge(bytes: 'changed') })).to include(reason: :digest_mismatch)
    expect(save_request(value:             value.merge(permitted_edits: [{ path: 'lib/source.rb', action: 'create', expected_absence: true }]),
                        initial_materials: material)).to include(reason: :invalid_manifest)
    expect(save_request(value: value, initial_materials: material)).to include(success: true)
  end

  def initial_assignment(**)
    source_bytes = "# frozen_string_literal: true\n\nmodule DisposableProject\nend\n"
    source = { reference: 'source-1', role: 'source', byte_length: source_bytes.bytesize, sha256: schema.digest(bytes: source_bytes) }
    construct = { action: 'construct', destination: { function_id: 17 }, input_ref: 'construct-input-1',
                  effect_receipt_ref: 'effect-construct-1', materials: ['source-1'], outputs: {} }
    value = request.merge(materials: [source], operations: { 'construct-1': construct },
                          initial_assignment: { operation_id: 'construct-1', max_bytes: 4096 })
    owner = Legion::Extensions::Developer::Helpers::ProjectRequest

    expect(owner.declared_initial_assignment(project_ref: 'project-1', request_ref: 'request-1', request: value,
                                             task_context: context)).to eq(success: true)
    saved = save_request(value: value, initial_materials: [{ reference: 'source-1', role: 'source', bytes: source_bytes }])
    expect(saved).to include(success: true)
    committed = owner.commit_initial_assignment(project_ref: 'project-1', request_ref: 'request-1', task_context: context)
    expect(committed).to include(success: true, scope_ref: 'scope-1', operation_id: 'construct-1', input_ref: 'construct-input-1',
                                 action: 'construct', destination: { function_id: 17 })
    expect(owner.commit_initial_assignment(project_ref: 'project-1', request_ref: 'request-1', task_context: context)).to eq(committed)
    expect(owner.initial_assignment(project_ref: 'project-1', request_ref: 'request-1', task_context: context)).to eq(committed)
    expect(owner.effect(scope_ref: 'scope-1', operation_id: 'construct-1', task_context: context)).to eq(success: true, state: :absent,
                                                                                                         receipt: nil)
    child = context.merge(task_id: 9, parent_id: 8, master_id: 8, function_id: 17)
    expect(owner.resolve_assignment(scope_ref: 'scope-1', operation_id: 'construct-1', input_ref: committed[:input_ref],
                                    input_digest: committed[:input_digest], action: 'construct', task_context: child)).to include(success: true)

    missing = value.merge(project_ref: 'project-2', request_ref: 'request-2', scope_ref: 'scope-2').except(:initial_assignment)
    expect(save_request(value: missing, initial_materials: [{ reference: 'source-1', role: 'source', bytes: source_bytes }])).to include(success: true)
    expect(owner.commit_initial_assignment(project_ref: 'project-2', request_ref: 'request-2', task_context: context))
      .to include(success: false, reason: :initial_assignment_unavailable)
  end

  def canonical_vectors(**)
    fixtures = __dir__
    { 'effect_evidence.json' => '2e8d90ca56afa82abad53374773725d8e27f365af711ce455739d2f050e9569d',
      'successor_input.json' => 'b058c9a3678fafe0e68ffcf2fbbb7ba40804d5737bb592b7844509fe5bea5672' }.each do |file, expected|
      bytes = File.binread(File.join(fixtures, file))
      expect(Legion::JSON.method(:dump).source_location.first).not_to end_with('spec_helper.rb')
      expect(Legion::JSON.dump(Legion::JSON.load(bytes))).to eq(bytes)
      expect(schema.bytes(value: Legion::JSON.load(bytes))).to eq(bytes)
      expect(schema.digest(bytes: bytes)).to eq(expected)
    end
    [{ a: 1, 'a' => 2 }, { value: 1.5 }, { value: Float::INFINITY }, { value: Object.new }].each do |value|
      expect { schema.bytes(value: value) }.to raise_error(Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid)
    end
    expect(schema.bytes(value: { value: "e\u0301\r\n" })).not_to eq(schema.bytes(value: { value: "é\n" }))
  end
end

phase = ARGV.fetch(0)
directory = ARGV.fetch(1)
Legion::Logging.setup(level: 'fatal', log_file: File::NULL, log_stdout: false)
data = { adapter: 'sqlite', connected: false, creds: { database: File.join(directory, 'custody.sqlite3') }, max_connections: 2,
         query_log: false, log: false, dev_fallback: false, local: { enabled: false }, cache: { auto_enable: false, static_cache: false } }
previous_data = Legion::Settings.loader.settings[:data]
Legion::Settings.loader.settings[:data] =
  Legion::Settings::DeepMerge.deep_merge(previous_data, data.merge(models: { loaded: false }, migrations: { ran: false }))
Legion::Settings.with_overlay(extensions: { developer: Legion::Extensions::Developer.default_settings }) do
  Legion::Data.setup_global
  Legion::Extensions::Developer.build_settings
  Legion::Extensions::Developer.build_data
  Legion::Settings.with_overlay(extensions: { developer: { custody: { enabled: true } } }) do
    RSpec::Mocks.with_temporary_scope do
      DeveloperCustodyFixture.public_send(DeveloperCustodyFixture::CASES.fetch(phase))
    end
  end
ensure
  Legion::Data.shutdown
  Legion::Settings.loader.settings[:data] = previous_data
end
puts 'native-custody-scenario-passed'
