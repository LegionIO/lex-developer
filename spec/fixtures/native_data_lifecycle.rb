# frozen_string_literal: true

# Executed only as a controlled child of the owning full suite. No daemon,
# transport setup, provider call or application actor is started here.
require 'legion'
require 'digest'
require 'legion/data'
require 'legion/extensions/developer'

Process.setproctitle('DeveloperDataLifecycleFixture') if $PROGRAM_NAME == __FILE__

module DeveloperDataLifecycleFixture
  extend self

  def check(value:, message:, **)
    raise message unless value
  end

  def context(tenant_id:, **)
    { tenant_id: tenant_id, task_id: 8, master_id: 3, parent_id: 3, function_id: 17 }
  end

  def request(revision:, bytes:, **)
    {
      schema: 1, project_ref: 'project-1', request_ref: 'request-1', request_revision: revision, scope_ref: "scope-#{revision}",
      request_kind: 'construct', construction_policy: 'independently_assessed',
      materials: [{ reference: 'source-1', role: 'source', byte_length: bytes.bytesize, sha256: Digest::SHA256.hexdigest(bytes) }],
      operations: { 'observe-1': { action: 'observe', destination: { function_id: 17 }, input_ref: 'input-1', effect_receipt_ref: 'effect-8',
                                 materials: ['source-1'], outputs: {} } }
    }
  end

  def record(revision:, bytes:, task_context:, **)
    value = request(revision: revision, bytes: bytes)
    saved = Legion::Extensions::Developer::Helpers::ProjectRequest.record_request(
      project_ref: 'project-1', request_ref: 'request-1', revision: revision, request: value,
      expected_revision: revision == 1 ? nil : revision - 1, task_context: task_context,
      initial_materials: [{ reference: 'source-1', role: 'source', bytes: bytes }]
    )
    check(value: saved[:success], message: 'native request record failed')
    saved
  end

  def record_effect(saved:, task_context:, **)
    schema = Legion::Extensions::Developer::Helpers::ProjectSchema
    row = Legion::Extensions::Developer::Data::Model::DeveloperRequest.reopen(invocation_ref: saved[:invocation_ref],
                                                                              invocation_digest: saved[:invocation_digest], task_context: task_context)
    operation = row.request[:operations][:'observe-1']
    assignment = { schema: 1, project_ref: 'project-1', request_ref: 'request-1', request_revision: 1, request_digest: saved[:request_digest],
                   scope_ref: 'scope-1', operation_id: 'observe-1', action: operation[:action], destination: operation[:destination],
                   output_scope: 'scope-1', outputs: operation[:outputs], effect_receipt_ref: operation[:effect_receipt_ref],
                   construction_policy: 'independently_assessed' }
    bytes = schema.bytes(value: assignment)
    Legion::Extensions::Developer::Data::Model::DeveloperMaterial.commit(request: row, reference: 'input-1', role: 'assignment', bytes: bytes,
                                                                         task_context: task_context)
    payload = { schema: 1, action: 'observe', destination: operation[:destination],
                request: { tenant_id: task_context[:tenant_id], project_ref: 'project-1', request_ref: 'request-1', request_revision: 1,
                           request_digest: saved[:request_digest] },
                input: { reference: 'input-1', digest: schema.digest(bytes: bytes) },
                effect: { kind: 'process', identity: nil, task_id: 8, root_task_id: 3 }, observed_result: {} }
    previous = {}
    [%i[absent admitted], %i[admitted submitted], %i[submitted completed]].each do |from, state|
      if state != :admitted
        payload = payload.merge(effect:          payload[:effect].merge(identity: "synthetic-fixture-#{task_context[:tenant_id]}"),
                                observed_result: { status: state.to_s, fixture: true })
      end
      previous = Legion::Extensions::Developer::Helpers::ProjectRequest.commit_effect(
        scope_ref: 'scope-1', operation_id: 'observe-1', input_digest: payload[:input][:digest], expected_state: from, state: state,
        payload: payload, task_context: task_context, expected_generation: previous[:generation], expected_receipt_digest: previous[:transition_digest]
      )
      check(value: previous[:success], message: 'synthetic native effect record failed')
    end
    previous
  end

  def write_records(**)
    %w[tenant-a tenant-b].map do |tenant_id|
      Legion::Data::Model::Tenant.create(tenant_id: tenant_id, name: 'Synthetic lifecycle fixture')
      task_context = context(tenant_id: tenant_id)
      first_bytes = "\x00\xff#{tenant_id}\r\n".b
      first = record(revision: 1, bytes: first_bytes, task_context: task_context)
      effect = record_effect(saved: first, task_context: task_context)
      second_bytes = "\x00\xfe#{tenant_id}-revision-2\r\n".b
      second = record(revision: 2, bytes: second_bytes, task_context: task_context)
      { tenant_id: tenant_id,
        revisions: [first.merge(bytes_hex: first_bytes.unpack1('H*')), second.merge(bytes_hex: second_bytes.unpack1('H*'))],
        effect:    effect }
    end
  end

  def read_records(records:, **)
    owner = Legion::Extensions::Developer::Helpers::ProjectRequest
    records.each do |saved|
      task_context = context(tenant_id: saved[:tenant_id])
      check(value: Legion::Data::Model::Tenant.where(tenant_id: saved[:tenant_id]).count == 1, message: 'native tenant identity changed')
      saved[:revisions].each do |revision|
        row = Legion::Extensions::Developer::Data::Model::DeveloperRequest.reopen(invocation_ref: revision[:invocation_ref],
                                                                                  invocation_digest: revision[:invocation_digest], task_context: task_context)
        check(value:   row.request[:request_revision] == revision[:request_revision] && row[:invocation_association].nil?,
              message: 'exact request identity changed')
        material = owner.read_material(scope_ref: row[:scope_ref], operation_id: 'observe-1', reference: 'source-1', role: 'source',
                                       digest: row.request[:materials].first[:sha256], task_context: task_context)
        check(value: material[:success] && material[:material].unpack1('H*') == revision[:bytes_hex], message: 'exact material bytes changed')
      end
      effect = owner.effect(scope_ref: 'scope-1', operation_id: 'observe-1', task_context: task_context)
      expected = saved[:effect]
      check(value: effect[:success] && effect[:state].to_s == expected[:state] && effect.slice(:generation, :transition_digest, :receipt) ==
                   expected.slice(:generation, :transition_digest, :receipt), message: 'exact effect receipt changed')
      unbound = owner.resolve_request(project_ref: 'project-1', request_ref: 'request-1', task_context: task_context)
      check(value: unbound[:reason] == :request_revision_ambiguous, message: 'reopen selected a later request revision')
    end
    check(value: records.map { |row| row[:effect][:receipt][:digest] }.uniq.size == 2, message: 'tenant namesakes shared effect identity')
  end

  def record_counts(**)
    [Legion::Extensions::Developer::Data::Model::DeveloperRequest.count, Legion::Extensions::Developer::Data::Model::DeveloperMaterial.count,
     Legion::Extensions::Developer::Data::Model::DeveloperEffect.count]
  end

  def prepare_owner(phase:, **)
    check(value: Legion::Mode.current == (phase == 'write' ? :infra : :agent), message: 'native owner used an unexpected process mode')
    Legion::Data.setup_global
    Legion::Extensions::Developer.build_settings
    check(value: Legion::Extensions::Developer.settings[:custody][:enabled] == true, message: 'custody default did not activate before native owner startup')
    Legion::Extensions::Developer.build_data
    check(value:   Legion::Extensions::Developer::Data.models_class.equal?(Legion::Extensions::Developer::Data::Model),
          message: 'native default model namespace changed')
    tables = [Legion::Extensions::Developer::Data::Model::DeveloperRequest.table_name,
              Legion::Extensions::Developer::Data::Model::DeveloperMaterial.table_name,
              Legion::Extensions::Developer::Data::Model::DeveloperEffect.table_name]
    check(value: tables == %i[developer_requests developer_materials developer_effects], message: 'native Developer table identities changed')
    check(value:   Legion::Extensions::Developer.settings[:custody][:enabled] == true && Legion::Extensions::Developer.data_required?,
          message: 'native owner startup did not retain default custody')
    catalog = Legion::Data::Model::Extension[namespace: 'Legion::Extensions::Developer']
    check(value: catalog && catalog[:schema_version] == 2, message: 'native catalog migration identity missing')
    check(value:   Legion::Extensions::Developer::Data::Model::DeveloperRequest.columns.include?(:original_recording_context),
          message: 'additive source provenance column missing')
    check(value: Legion::Extensions::Developer::Data::Model::DeveloperRequest.available?, message: 'native owner bound another store')
    before_missing_read = record_counts
    Legion::Extensions::Developer::Helpers::ProjectRequest.effect(scope_ref: 'scope-1', operation_id: 'observe-1',
                                                                  task_context: context(tenant_id: 'tenant-a'))
    check(value: record_counts == before_missing_read, message: 'default custody synthesized missing material')
    record_counts
  end

  def run(phase:, database_path:, identity_path:, **)
    Legion::Logging.setup(level: 'fatal', log_file: File::NULL, log_stdout: false)
    data = { adapter: 'sqlite', connected: false, creds: { database: database_path }, max_connections: 2,
             query_log: false, log: false, dev_fallback: false, local: { enabled: false }, cache: { auto_enable: false, static_cache: false } }
    previous_data = Legion::Settings.loader.settings[:data]
    Legion::Settings.loader.settings[:data] =
      Legion::Settings::DeepMerge.deep_merge(previous_data, data.merge(models: { loaded: false }, migrations: { ran: false }))
    Legion::Settings.with_overlay(extensions: { developer: Legion::Extensions::Developer.default_settings }) do
      counts = prepare_owner(phase: phase)
      Legion::Settings.with_overlay(extensions: { developer: { custody: { enabled: false } } }) do
        unavailable = Legion::Extensions::Developer::Helpers::ProjectRequest.effect(scope_ref: 'scope-1', operation_id: 'observe-1',
                                                                                    task_context: context(tenant_id: 'tenant-a'))
        check(value: unavailable[:reason] == :custody_unavailable, message: 'explicit false custody override did not hold')
      end
      Legion::Settings.with_overlay(extensions: { developer: { custody: { enabled: true } } }) do
        if phase == 'write'
          check(value: counts == [0, 0, 0], message: 'disabled startup created project records')
          File.binwrite(identity_path, Legion::JSON.dump(write_records))
        else
          check(value: counts == [4, 6, 2], message: 'restart lost committed fixture identities')
          read_records(records: Legion::JSON.load(File.binread(identity_path)))
        end
      end
      check(value: Legion::Extensions::Developer.settings[:custody][:enabled] == true, message: 'explicit test overlay escaped its scope')
      check(value: record_counts == [4, 6, 2], message: 'native record identity set changed')
      check(value: Legion::Extensions::Developer.instance_variable_get(:@actors).nil?, message: 'data-only owner started actors')
      check(value: Legion::Settings[:transport][:connected] != true, message: 'data-only owner started transport')
    ensure
      Legion::Data.shutdown
      Legion::Settings.loader.settings[:data] = previous_data
    end
    puts phase == 'write' ? 'synthetic-records-committed' : 'native-owner-reopened'
  end
end

DeveloperDataLifecycleFixture.run(phase: ARGV.fetch(0), database_path: ARGV.fetch(1), identity_path: ARGV.fetch(2)) if $PROGRAM_NAME == __FILE__
