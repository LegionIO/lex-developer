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
        extensions: { developer: { custody: { enabled: false, local_enabled: true, max_material_bytes: 1_048_576, max_manifest_entries: 1024 } } }
      ) do
        Legion::Data::Local.setup(database: @database_path)
        example.run
      ensure
        Legion::Data::Local.shutdown
      end
    end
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
