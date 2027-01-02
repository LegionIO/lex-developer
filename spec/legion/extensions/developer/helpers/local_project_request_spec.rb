# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'

RSpec.describe Legion::Extensions::Developer::Helpers::LocalProjectRequest do
  let(:owner) { described_class }
  let(:context) do
    { task_id: 41, principal_id: 'process-owner-a', principal_type: :human, principal_source: :process, operation_owner: :process }
  end
  let(:verified_context) do
    { task_id: 41, principal_id: 'human-owner-a', principal_type: :human, principal_source: :jwt, principal_authenticated: true }
  end
  let(:source) { "# frozen_string_literal: true\n\nmodule LocalCustodyProbe\nend\n" }
  let(:request) do
    digest = Legion::Extensions::Developer::Helpers::ProjectSchema.digest(bytes: source)
    {
      schema: 1, project_ref: 'local-project', request_ref: 'local-request', request_revision: 1, scope_ref: 'local-scope',
      request_kind: 'construct', construction_policy: 'artifact_only',
      materials: [{ reference: 'source-local', role: 'source', byte_length: source.bytesize, sha256: digest }],
      initial_assignment: { operation_id: 'local-root', max_bytes: 4096 },
      operations: {
        'local-root': { action: 'submit', destination: { function_id: 1 }, input_ref: 'local-input',
                        effect_receipt_ref: 'local-effect', materials: ['source-local'], outputs: {} }
      }
    }
  end
  let(:initial_materials) { [{ reference: 'source-local', role: 'source', bytes: source }] }

  around do |example|
    Dir.mktmpdir('developer-local-custody-') do |directory|
      @database_path = File.join(directory, 'developer-local.sqlite3')
      Legion::Settings.with_overlay(
        extensions: {
          developer: {
            custody: { enabled: false, local_enabled: true, max_material_bytes: 1_048_576, max_manifest_entries: 1024 },
            build:   { enabled: true, service_enabled: true }
          }
        }
      ) do
        Legion::Data::Local.setup(database: @database_path)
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

  describe 'local owner custody' do
    it 'defaults all Developer feature gates on' do
      defaults = Legion::Extensions::Developer.default_settings

      expect(defaults.dig(:custody, :local_enabled)).to be(true)
      expect(defaults.dig(:custody, :enabled)).to be(true)
      expect(defaults.dig(:build, :enabled)).to be(true)
      expect(defaults.dig(:build, :service_enabled)).to be(true)
      expect(Legion::Extensions::Developer::Build.default_settings[:service_enabled]).to be(true)
    end

    it 'honors explicit false feature overrides' do
      Legion::Settings.with_overlay(
        extensions: { developer: { custody: { enabled: false, local_enabled: false }, build: { enabled: false, service_enabled: false } } }
      ) do
        expect(Legion::Extensions::Developer.data_required?).to be(false)
        expect(Legion::Extensions::Developer.build_enabled?).to be(false)
      end
    end

    it 'records, reopens, and preserves a local initial assignment across restart without an effect or fleet handoff' do
      recorded = owner.record_request(project_ref: 'local-project', request_ref: 'local-request', revision: 1, request: request,
                                      expected_revision: nil, initial_materials: initial_materials, task_context: context)
      expect(recorded).to include(success: true, project_ref: 'local-project', request_ref: 'local-request', request_revision: 1,
                                  scope_ref: 'local-scope')
      committed = owner.commit_initial_assignment(project_ref: 'local-project', request_ref: 'local-request', task_context: context)
      expect(committed).to include(success: true, scope_ref: 'local-scope', operation_id: 'local-root', input_ref: 'local-input',
                                   action: 'submit', destination: { function_id: 1 })
      expect(owner.initial_assignment(project_ref: 'local-project', request_ref: 'local-request', task_context: context)).to eq(committed)
      expect(Legion::Data::Model::Local::Developer::Effect.on.count).to eq(0)

      Legion::Data::Local.shutdown
      Legion::Data::Local.setup(database: @database_path)

      expect(owner.resolve_request(project_ref: 'local-project', request_ref: 'local-request', task_context: context))
        .to include(success: true, request_digest: recorded[:request_digest], scope_ref: 'local-scope')
      expect(owner.initial_assignment(project_ref: 'local-project', request_ref: 'local-request', task_context: context)).to eq(committed)
      expect(Legion::Data::Model::Local::Developer::Effect.on.count).to eq(0)
    end

    it 'attributes original imported material only to its real recording task and preserves historical unknowns' do
      native = context.merge(function_id: 1)
      predicted = '{"value":2}'
      source = { native_task_ref: native[:task_id], function_id: native[:function_id], scope_ref: request[:scope_ref],
                 source_operation: 'example.predict', input_ref: 'source-local', input_digest: request[:materials].first[:sha256] }
      declaration = { reference: 'prediction-local', role: 'prediction', byte_length: predicted.bytesize,
                      sha256: Digest::SHA256.hexdigest(predicted), source: source }
      value = request.merge(materials: request[:materials] + [declaration], operations: {
                              'local-root': request[:operations].fetch(:'local-root').merge(materials: %w[source-local prediction-local])
                            })
      materials = initial_materials + [{ reference: 'prediction-local', role: 'prediction', bytes: predicted }]
      read = { scope_ref: request[:scope_ref], operation_id: 'local-root', reference: 'prediction-local',
               digest: declaration[:sha256], role: 'prediction', task_context: native.merge(task_id: 42) }
      invalid = with_task_context(native.merge(task_id: 99)) do
        owner.record_request(project_ref: value[:project_ref], request_ref: value[:request_ref], revision: 1,
                             request: value, expected_revision: nil, initial_materials: materials, task_context: native.merge(task_id: 99))
      end
      expect(invalid).to include(success: false, reason: :source_provenance_conflict)
      recorded = with_task_context(native) do
        owner.record_request(project_ref: value[:project_ref], request_ref: value[:request_ref], revision: 1,
                             request: value, expected_revision: nil, initial_materials: materials, task_context: native)
      end
      expect(recorded).to include(success: true)
      expect(owner.read_material(**read)).to include(success: true, material: predicted, **source)
      replayed = with_task_context(native.merge(task_id: 42)) do
        owner.record_request(project_ref: value[:project_ref], request_ref: value[:request_ref], revision: 1,
                             request: value, expected_revision: nil, initial_materials: materials, task_context: native.merge(task_id: 42))
      end
      expect(replayed).to eq(recorded)
      allow(Legion::Data::Model::Local::Developer::Request).to receive(:resolve_record).and_wrap_original do |original, **arguments|
        original.call(**arguments).merge(original_recording_context: nil)
      end
      expect(owner.read_material(**read)).to include(success: false, reason: :source_provenance_unavailable)
    end

    it 'reopens the exact archived revision for recovery without substituting the latest pair or writing effects' do
      first = owner.record_request(project_ref: request[:project_ref], request_ref: request[:request_ref], revision: 1, request: request,
                                   expected_revision: nil, initial_materials: initial_materials, task_context: context)
      owner.commit_initial_assignment(project_ref: request[:project_ref], request_ref: request[:request_ref], task_context: context,
                                      **first.slice(:invocation_ref, :invocation_digest))
      revised = request.merge(request_revision: 2, scope_ref: 'local-scope-r2')
      second = owner.record_request(project_ref: revised[:project_ref], request_ref: revised[:request_ref], revision: 2, request: revised,
                                    expected_revision: 1, initial_materials: initial_materials, task_context: context)
      owner.commit_initial_assignment(project_ref: revised[:project_ref], request_ref: revised[:request_ref], task_context: context,
                                      **second.slice(:invocation_ref, :invocation_digest))
      arguments = { project_ref: request[:project_ref], request_ref: request[:request_ref], task_context: context }
      expect(Legion::Extensions::Developer::Helpers::RequestStatus.read(**arguments))
        .to include(success: false, reason: :request_revision_ambiguous)
      recovered = Legion::Extensions::Developer::Helpers::RequestStatus.read(**arguments, **first.slice(:invocation_ref, :invocation_digest))
      expect(recovered).to include(success: true, recovery_only: true, request_revision: 1, request_digest: first[:request_digest],
                                   scope_ref: request[:scope_ref], original_request: request)
      expect(Legion::Extensions::Developer::Helpers::RequestStatus.read(**arguments, request_ref: 'different-request',
                                                                                     **first.slice(:invocation_ref, :invocation_digest)))
        .to include(success: false, reason: :origin_conflict)
      material = owner.read_material(scope_ref: request[:scope_ref], operation_id: 'local-root', reference: 'source-local',
                                     digest: request[:materials].first[:sha256], role: 'source', task_context: context,
                                     **first.slice(:invocation_ref, :invocation_digest))
      expect(material).to include(success: true, material: source)
      expect(Legion::Data::Model::Local::Developer::Request.on.count).to eq(2)
      expect(Legion::Data::Model::Local::Developer::Effect.on.count).to eq(0)
    end

    it 'projects a content-free owner-scoped initial assignment and declared material receipt' do
      owner.record_request(project_ref: 'local-project', request_ref: 'local-request', revision: 1, request: request,
                           expected_revision: nil, initial_materials: initial_materials, task_context: context)
      owner.commit_initial_assignment(project_ref: 'local-project', request_ref: 'local-request', task_context: context)

      receipt = owner.admission_receipt(project_ref: 'local-project', request_ref: 'local-request', task_context: context)

      expect(receipt).to include(success: true)
      expect(receipt[:receipt][:request]).to include(id: be_a(Integer), project_ref: 'local-project', request_ref: 'local-request')
      expect(receipt[:receipt][:initial_assignment]).to include(
        material_id: be_a(Integer), reference: 'local-input', operation_id: 'local-root', input_ref: 'local-input', input_digest: be_a(String)
      )
      expect(receipt[:receipt][:materials]).to contain_exactly(
        include(id: be_a(Integer), reference: 'source-local', role: 'source', digest: Digest::SHA256.hexdigest(source), byte_length: source.bytesize)
      )
      expect(Legion::JSON.dump(receipt[:receipt])).not_to include(source)
    end

    it 'projects declared technical-need material binding without its bytes' do
      need = '{"schema_version":1,"kind":"technical_need","scope_ref":"local-scope"}'
      need_digest = Digest::SHA256.hexdigest(need)
      need_declaration = { reference: 'need-local', role: 'technical_need', byte_length: need.bytesize, sha256: need_digest }
      value = request.merge(
        materials:  request[:materials] + [need_declaration],
        operations: request[:operations].merge(
          'local-root': request[:operations].fetch(:'local-root').merge(materials: %w[source-local need-local])
        )
      )
      materials = initial_materials + [{ reference: 'need-local', role: 'technical_need', bytes: need }]
      owner.record_request(project_ref: 'local-project', request_ref: 'local-request', revision: 1, request: value,
                           expected_revision: nil, initial_materials: materials, task_context: context)
      owner.commit_initial_assignment(project_ref: 'local-project', request_ref: 'local-request', task_context: context)

      receipt = owner.admission_receipt(project_ref: 'local-project', request_ref: 'local-request', task_context: context)
      declaration = receipt.dig(:receipt, :technical_need, :declarations, 0)

      expect(declaration).to include(
        id: be_a(Integer), reference: 'need-local', role: 'technical_need', digest: need_digest,
        byte_length: need.bytesize, operation_ids: ['local-root']
      )
      expect(Legion::JSON.dump(receipt[:receipt])).not_to include(need)
    end

    it 'projects an actual owner-scoped verification material without report bytes' do
      check_contract = Legion::JSON.dump(
        {
          schema_version: 1, checks: %w[rspec rubocop], rspec_example_ids: ['./spec/local_spec.rb[1:1]'],
          rubocop_paths: %w[Gemfile lib/local_probe.rb]
        }
      )
      check_digest = Digest::SHA256.hexdigest(check_contract)
      expected = {
        schema: 1, claim: 'project_verification_expected',
        producer: Legion::Extensions::Developer::Helpers::VerificationHandoff::EXEC_PROJECT_REPORT,
        project_ref: 'local-verification-project', scope_ref: 'local-verification-scope', operation_id: 'verify-local',
        implementation_ref: 'candidate-local', source_set_digest: 'a' * 64,
        check_contract_ref: 'check-contract-local', check_contract_digest: check_digest, checks: %w[rspec rubocop]
      }
      expected_bytes = Legion::JSON.dump(expected)
      expected_digest = Digest::SHA256.hexdigest(expected_bytes)
      verification_request = {
        schema: 1, project_ref: 'local-verification-project', request_ref: 'local-verification-request', request_revision: 1,
        scope_ref: 'local-verification-scope', request_kind: 'construct', construction_policy: 'independently_assessed',
        materials: [
          { reference: 'verification-expected-local', role: 'verification_expected', byte_length: expected_bytes.bytesize, sha256: expected_digest },
          { reference: 'check-contract-local', role: 'check_contract', byte_length: check_contract.bytesize, sha256: check_digest }
        ],
        initial_assignment: { operation_id: 'verify-local', max_bytes: 4096 },
        operations: {
          'verify-local':  {
            action: 'verify', destination: { function_id: 17 }, input_ref: 'verify-input-local', effect_receipt_ref: 'verify-effect-local',
            materials: %w[verification-expected-local check-contract-local], verification_expected_ref: 'verification-expected-local',
            verification_expected_digest: expected_digest, verification_expected: expected, next_stage: 'measure-local',
            outputs: {
              project_verification: { reference: 'verification-report-local', role: 'project_verification', max_bytes: 65_536,
                                      expected_absence: true },
              next_input:           { reference: 'measure-input-local', role: 'assignment', max_bytes: 65_536, expected_absence: true }
            }
          },
          'measure-local': {
            action: 'measure', destination: { function_id: 18 }, input_ref: 'measure-input-local', effect_receipt_ref: 'measure-effect-local',
            materials: ['verification-report-local'],
            outputs: {
              project_measurement: { reference: 'measurement-local', role: 'project_measurement', max_bytes: 65_536,
                                     expected_absence: true }
            }
          }
        }
      }
      materials = [
        { reference: 'verification-expected-local', role: 'verification_expected', bytes: expected_bytes },
        { reference: 'check-contract-local', role: 'check_contract', bytes: check_contract }
      ]
      verification_context = context.merge(function_id: 17)

      owner.record_request(project_ref: 'local-verification-project', request_ref: 'local-verification-request', revision: 1,
                           request: verification_request, expected_revision: nil, initial_materials: materials, task_context: verification_context)
      assignment = owner.commit_initial_assignment(project_ref: 'local-verification-project', request_ref: 'local-verification-request',
                                                   task_context: verification_context)
      report_base = {
        schema_version: 2, project_ref: 'local-verification-project', scope_ref: 'local-verification-scope', operation_id: 'verify-local',
        implementation_ref: 'candidate-local', source_set_digest: 'a' * 64, check_contract_ref: 'check-contract-local',
        check_contract_digest: check_digest,
        executions: [{ start_id: 'rspec-local', check: 'rspec' }, { start_id: 'rubocop-local', check: 'rubocop' }],
        report: { success: true, rspec: { success: true }, rubocop: { success: true } }
      }
      report_digest = Legion::Extensions::Exec::Helpers::SourceManifest.digest(value: report_base)
      report = report_base.merge(success: true, status: :observed, report_digest: report_digest)
      report_bytes = Legion::JSON.dump(report)
      expected_result = expected.except(:schema, :claim, :producer).merge(
        execution_refs: %w[rspec-local rubocop-local], report_digest: report_digest
      )
      producer_result = {
        success: true, status: :observed, report: report, report_bytes: report_bytes, report_digest: report_digest,
        verification_expected: expected_result
      }
      result = with_task_context(verification_context) do
        Legion::Extensions::Developer::Helpers::Verification.new(
          scope_ref: assignment[:scope_ref], operation_id: assignment[:operation_id], input_ref: assignment[:input_ref],
          input_digest: assignment[:input_digest], producer_result: producer_result
        ).record
      end
      replayed = with_task_context(verification_context) do
        Legion::Extensions::Developer::Helpers::Verification.new(
          scope_ref: assignment[:scope_ref], operation_id: assignment[:operation_id], input_ref: assignment[:input_ref],
          input_digest: assignment[:input_digest], producer_result: producer_result
        ).record
      end

      receipt = owner.admission_receipt(project_ref: 'local-verification-project', request_ref: 'local-verification-request',
                                        task_context: verification_context)
      projection = receipt.dig(:receipt, :verification_materials, 0)
      expect(result).to include(success: true, status: 'task.completed', outcome: :recorded, verification_ref: 'verification-report-local',
                                verification_digest: Digest::SHA256.hexdigest(report_bytes), report_digest: report_digest)
      expect(result).not_to have_key(:next)
      expect(replayed).to include(success: true, status: 'task.completed', outcome: :recorded, verification_ref: 'verification-report-local')
      expect(Legion::Data::Model::Local::Developer::Effect.on.count).to eq(1)
      expect(projection).to include(reference: 'verification-report-local', digest: result[:verification_digest], byte_length: report_bytes.bytesize,
                                    operation_id: 'verify-local')
      expect(receipt.dig(:receipt, :result_assignments, 0)).to include(
        scope_ref: 'local-verification-scope', operation_id: 'measure-local', input_ref: 'measure-input-local',
        verification_ref: 'verification-report-local', verification_digest: result[:verification_digest]
      )
      expect(Legion::JSON.dump(receipt[:receipt])).not_to include(report)

      other_owner = verification_context.merge(principal_id: 'process-owner-b')
      expect(owner.admission_receipt(project_ref: 'local-verification-project', request_ref: 'local-verification-request', task_context: other_owner))
        .to include(success: false, reason: :unavailable_material)
    end

    it 'isolates identical public request references by process owner key' do
      first = owner.record_request(project_ref: 'local-project', request_ref: 'local-request', revision: 1, request: request,
                                   expected_revision: nil, initial_materials: initial_materials, task_context: context)
      second_context = context.merge(principal_id: 'process-owner-b')

      expect(owner.resolve_request(project_ref: 'local-project', request_ref: 'local-request', task_context: second_context))
        .to include(success: false, reason: :unavailable_material)
      second = owner.record_request(project_ref: 'local-project', request_ref: 'local-request', revision: 1, request: request,
                                    expected_revision: nil, initial_materials: initial_materials, task_context: second_context)
      expect(second).to include(success: true, request_digest: first[:request_digest])
      expect(Legion::Data::Model::Local::Developer::Request.on.count).to eq(2)
    end

    it 'persists and reopens one owner-scoped bound-root origin without accepting a changed association' do
      saved = owner.record_request(project_ref: 'local-project', request_ref: 'local-request', revision: 1, request: request,
                                   expected_revision: nil, initial_materials: initial_materials, task_context: context)
      binding = {
        chain_id: 7, chain_name: 'developer.construct.v1', root_function_id: 17, scope_kind: 'project', scope_ref: 'local-scope',
        tenant_id: nil, request_revision: 1, request_digest: saved[:request_digest], request_kind: 'construct',
        graph_revision: 'a' * 64, invocation_ref: saved[:invocation_ref], invocation_digest: saved[:invocation_digest]
      }
      args = { project_ref: 'local-project', request_ref: 'local-request' }
      resolver_context = context.merge(source: 'api', local_operation: true, function_id: 17)
      prepared = with_task_context(resolver_context) do
        Legion::Extensions::Developer::Helpers::ProjectRequest.prepare_origin(
          function_id: 17, args: args,
          origin: { invocation_ref: saved[:invocation_ref], invocation_digest: saved[:invocation_digest] }, task_context: resolver_context
        )
      end
      frozen = owner.freeze_origin(
        invocation_ref: saved[:invocation_ref], invocation_digest: saved[:invocation_digest], function_id: 17, args: args,
        idempotency_key: 'local-origin-1', entry_binding: binding, task_context: context
      )

      Legion::Data::Local.shutdown
      Legion::Data::Local.setup(database: @database_path)

      resolved = with_task_context(resolver_context) do
        Legion::Extensions::Developer::Helpers::ProjectRequest.resolve_origin(
          function_id: 17, args: args,
          origin: { invocation_ref: saved[:invocation_ref], invocation_digest: saved[:invocation_digest] }, task_context: resolver_context
        )
      end
      expect(frozen).to include(success: true, entry_binding: binding)
      expect(prepared).to include(
        success: true, root_function_id: 17, invocation_ref: saved[:invocation_ref], request_kind: 'construct', tenant_id: nil,
        idempotency_key: match(/\A[0-9a-f]{64}\z/)
      )
      expect(resolved).to include(
        success: true, root_function_id: 17, chain_id: 7, request_revision: 1, request_digest: saved[:request_digest], request_kind: 'construct'
      )
      expect(owner.freeze_origin(
               invocation_ref: saved[:invocation_ref], invocation_digest: saved[:invocation_digest], function_id: 17, args: args,
               idempotency_key: 'other-key', entry_binding: binding, task_context: context
             )).to include(success: false, reason: :request_conflict)
      expect(owner.resolve_origin(function_id: 17, args: args.merge(request_ref: 'other-request'),
                                  origin: { invocation_ref: saved[:invocation_ref], invocation_digest: saved[:invocation_digest] },
                                  task_context: context)).to include(success: false, reason: :origin_conflict)
    end

    it 'preserves verified-caller ownership when Host authentication is enabled' do
      process_row = owner.record_request(project_ref: 'local-project', request_ref: 'local-request', revision: 1, request: request,
                                         expected_revision: nil, initial_materials: initial_materials, task_context: context)
      verified_row = owner.record_request(project_ref: 'local-project', request_ref: 'local-request', revision: 1, request: request,
                                          expected_revision: nil, initial_materials: initial_materials, task_context: verified_context)

      expect(process_row).to include(success: true)
      expect(verified_row).to include(success: true, request_digest: process_row[:request_digest])
      expect(owner.resolve_request(project_ref: 'local-project', request_ref: 'local-request', task_context: context))
        .to include(success: true, request_digest: process_row[:request_digest])
      expect(owner.resolve_request(project_ref: 'local-project', request_ref: 'local-request', task_context: verified_context))
        .to include(success: true, request_digest: verified_row[:request_digest])
      expect(Legion::Data::Model::Local::Developer::Request.on.count).to eq(2)
    end

    it 'accepts only a complete Host-validated bound LOCAL context with persisted lineage' do
      binding = {
        chain_id: 7, chain_name: 'developer.construct.v1', root_function_id: 17, scope_kind: 'project', scope_ref: 'local-scope',
        tenant_id: nil, graph_revision: 'a' * 64, invocation_ref: 22, invocation_digest: 'b' * 64,
        request_revision: 1, request_digest: 'c' * 64, request_kind: 'construct'
      }
      bound = context.merge(local_operation: true, chain_id: 7, parent_id: 41, master_id: 41, relationship_id: 9, entry_binding: binding)

      expect(owner.local_candidate?(task_context: bound)).to be(true)
      expect(owner.record_request(project_ref: 'local-project', request_ref: 'local-request', revision: 1, request: request,
                                  expected_revision: nil, initial_materials: initial_materials, task_context: bound)).to include(success: true)

      [bound.except(:local_operation), bound.merge(entry_binding: binding.except(:graph_revision)),
       bound.merge(parent_id: nil)].each do |invalid|
        expect(owner.local_candidate?(task_context: invalid)).to be(false)
      end
    end

    it 'refuses unmarked, mixed-mode, service, fleet-bound, and caller-tenant local requests without rows' do
      unmarked = context.except(:operation_owner)
      expect(owner.record_request(project_ref: 'local-project', request_ref: 'local-request', revision: 1, request: request,
                                  expected_revision: nil, initial_materials: initial_materials, task_context: unmarked))
        .to include(success: false, reason: :owner_scope_unavailable)

      mixed_mode = context.merge(principal_authenticated: true)
      expect(owner.record_request(project_ref: 'local-project', request_ref: 'local-request', revision: 1, request: request,
                                  expected_revision: nil, initial_materials: initial_materials, task_context: mixed_mode))
        .to include(success: false, reason: :owner_scope_unavailable)

      false_authenticated = context.merge(principal_authenticated: false)
      expect(owner.record_request(project_ref: 'local-project', request_ref: 'local-request', revision: 1, request: request,
                                  expected_revision: nil, initial_materials: initial_materials, task_context: false_authenticated))
        .to include(success: false, reason: :owner_scope_unavailable)

      service = context.merge(principal_type: :service)
      expect(owner.record_request(project_ref: 'local-project', request_ref: 'local-request', revision: 1, request: request,
                                  expected_revision: nil, initial_materials: initial_materials, task_context: service))
        .to include(success: false, reason: :owner_scope_unavailable)

      fleet_bound = context.merge(tenant_id: 'workload-tenant')
      expect(owner.record_request(project_ref: 'local-project', request_ref: 'local-request', revision: 1, request: request,
                                  expected_revision: nil, initial_materials: initial_materials, task_context: fleet_bound))
        .to include(success: false, reason: :local_fleet_handoff_forbidden)

      forged_local_marker = context.merge(local_operation: true, chain_id: 7, relationship_id: 9)
      expect(owner.record_request(project_ref: 'local-project', request_ref: 'local-request', revision: 1, request: request,
                                  expected_revision: nil, initial_materials: initial_materials, task_context: forged_local_marker))
        .to include(success: false, reason: :local_fleet_handoff_forbidden)

      tenant_claim = request.merge(tenant_id: 'caller-tenant')
      expect(owner.record_request(project_ref: 'local-project', request_ref: 'local-request', revision: 1, request: tenant_claim,
                                  expected_revision: nil, initial_materials: initial_materials, task_context: context))
        .to include(success: false, reason: :local_tenant_forbidden)
      expect(Legion::Data::Model::Local::Developer::Request.on.count).to eq(0)
      expect(Legion::Data::Model::Local::Developer::Material.on.count).to eq(0)
      expect(Legion::Data::Model::Local::Developer::Effect.on.count).to eq(0)
    end
  end
end
