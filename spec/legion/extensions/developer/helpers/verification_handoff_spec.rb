# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Developer::Helpers::VerificationHandoff do
  let(:check_contract) do
    Legion::JSON.dump(
      {
        schema_version: 1, checks: %w[rspec rubocop], rspec_example_ids: ['./spec/probe_spec.rb[1:1]'],
        rubocop_paths: %w[Gemfile lib/probe.rb]
      }
    )
  end
  let(:check_contract_digest) { Digest::SHA256.hexdigest(check_contract) }
  let(:declaration) do
    {
      schema: 1, claim: 'project_verification_expected',
      producer: described_class::EXEC_PROJECT_REPORT,
      project_ref: 'verification-project', scope_ref: 'verification-scope', operation_id: 'verify-project',
      implementation_ref: 'candidate-project', source_set_digest: 'a' * 64,
      check_contract_ref: 'check-contract-project', check_contract_digest: check_contract_digest,
      checks: %w[rspec rubocop]
    }
  end
  let(:declaration_bytes) { Legion::JSON.dump(declaration) }
  let(:declaration_digest) { Digest::SHA256.hexdigest(declaration_bytes) }
  let(:request) do
    {
      schema: 1, project_ref: 'verification-project', request_ref: 'verification-request', request_revision: 1,
      scope_ref: 'verification-scope', request_kind: 'construct', construction_policy: 'independently_assessed',
      materials: [
        { reference: 'verification-expected-project', role: 'verification_expected', byte_length: declaration_bytes.bytesize,
          sha256: declaration_digest },
        { reference: 'check-contract-project', role: 'check_contract', byte_length: check_contract.bytesize, sha256: check_contract_digest }
      ],
      operations: {
        'verify-project':  {
          action: 'verify', destination: { function_id: 17 }, input_ref: 'verify-input-project', effect_receipt_ref: 'verify-effect-project',
          materials: %w[verification-expected-project check-contract-project],
          verification_expected_ref: 'verification-expected-project', verification_expected_digest: declaration_digest,
          verification_expected: declaration, next_stage: 'measure-project',
          outputs: {
            project_verification: { reference: 'verification-report-project', role: 'project_verification', max_bytes: 65_536,
                                    expected_absence: true },
            next_input:           { reference: 'measure-input-project', role: 'assignment', max_bytes: 65_536, expected_absence: true }
          }
        },
        'measure-project': {
          action: 'measure', destination: { function_id: 18 }, input_ref: 'measure-input-project', effect_receipt_ref: 'measure-effect-project',
          materials: ['verification-report-project'],
          outputs: {
            project_measurement: { reference: 'measurement-project', role: 'project_measurement', max_bytes: 65_536, expected_absence: true }
          }
        }
      }
    }
  end
  let(:materials) do
    [
      { reference: 'verification-expected-project', role: 'verification_expected', bytes: declaration_bytes },
      { reference: 'check-contract-project', role: 'check_contract', bytes: check_contract }
    ]
  end
  let(:report_base) do
    {
      schema_version:        2,
      project_ref:           declaration[:project_ref],
      scope_ref:             declaration[:scope_ref],
      operation_id:          declaration[:operation_id],
      implementation_ref:    declaration[:implementation_ref],
      source_set_digest:     declaration[:source_set_digest],
      check_contract_ref:    declaration[:check_contract_ref],
      check_contract_digest: declaration[:check_contract_digest],
      executions:            [
        { start_id: 'start-rspec-project', check: 'rspec' },
        { start_id: 'start-rubocop-project', check: 'rubocop' }
      ],
      report:                { rspec: { success: true }, rubocop: { success: true } }
    }
  end
  let(:report_digest) { Legion::Extensions::Exec::Helpers::SourceManifest.digest(value: report_base) }
  let(:report) { report_base.merge(success: true, status: :observed, report_digest: report_digest) }
  let(:report_bytes) { Legion::JSON.dump(report) }
  let(:verification_expected) do
    declaration.except(:schema, :claim, :producer).merge(
      execution_refs: %w[start-rspec-project start-rubocop-project], report_digest: report_digest
    )
  end
  let(:producer_result) do
    {
      success: true, status: :observed, report: report, report_bytes: report_bytes, report_digest: report_digest,
      verification_expected: verification_expected
    }
  end

  it 'accepts the exact Exec report bytes while keeping material digest separate from report digest' do
    result = described_class.producer_result(result: producer_result, declaration: declaration)

    expect(result).to eq(
      success: true, report_bytes: report_bytes, report_digest: report_digest, verification_expected: verification_expected
    )
    expect(Digest::SHA256.hexdigest(report_bytes)).not_to eq(report_digest)
  end

  it 'refuses producer bytes that do not decode to the returned report' do
    result = described_class.producer_result(result:      producer_result.merge(report_bytes: Legion::JSON.dump(report.merge(success: false))),
                                             declaration: declaration)

    expect(result).to eq(success: false, reason: :verification_bytes_mismatch)
  end

  it 'validates immutable expected-check material and builds a canonical Validator successor assignment' do
    expect { described_class.validate_request(request: request, materials: materials) }.not_to raise_error

    result = described_class.successor_assignment(
      request: request, request_digest: 'c' * 64, verification_operation_id: 'verify-project',
      verification: { ref: 'verification-report-project', digest: 'd' * 64, expected: verification_expected },
      predecessor: { ref: 'verify-effect-project', digest: 'e' * 64 }
    )

    expect(result).to include(success: true, digest: Digest::SHA256.hexdigest(result[:bytes]))
    expect(result[:assignment]).to include(
      schema: 1, action: 'measure', operation_id: 'measure-project', verification_ref: 'verification-report-project',
      verification_digest: 'd' * 64, verification_expected: verification_expected,
      predecessor_effect_ref: 'verify-effect-project', predecessor_effect_digest: 'e' * 64
    )
    expect(result[:assignment]).not_to have_key(:verification_bytes)
    expect(Legion::Extensions::Developer::Helpers::ProjectSchema.json_load(result[:bytes])).to eq(result[:assignment])
  end

  it 'refuses altered expected material before a request is admitted' do
    altered = materials.map(&:dup)
    altered.first[:bytes] = Legion::JSON.dump(declaration.merge(implementation_ref: 'other-candidate'))

    expect do
      described_class.validate_request(request: request, materials: altered)
    end.to raise_error(Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid, 'digest_mismatch')
  end

  it 'refuses a producer result whose immutable identity disagrees with its declaration' do
    result = described_class.successor_assignment(
      request: request, request_digest: 'c' * 64, verification_operation_id: 'verify-project',
      verification: { ref: 'verification-report-project', digest: 'd' * 64,
                      expected: verification_expected.merge(implementation_ref: 'other-candidate') },
      predecessor: { ref: 'verify-effect-project', digest: 'e' * 64 }
    )

    expect(result).to eq(success: false, reason: :verification_identity_mismatch)
  end

  it 'refuses caller-prepopulated verification fields on the Validator operation' do
    request[:operations][:'measure-project'][:verification_ref] = 'caller-report'

    result = described_class.successor_assignment(
      request: request, request_digest: 'c' * 64, verification_operation_id: 'verify-project',
      verification: { ref: 'verification-report-project', digest: 'd' * 64, expected: verification_expected },
      predecessor: { ref: 'verify-effect-project', digest: 'e' * 64 }
    )

    expect(result).to eq(success: false, reason: :verification_contract_unavailable)
  end
end
