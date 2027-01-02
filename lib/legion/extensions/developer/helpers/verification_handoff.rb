# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/helpers/lex'
require 'legion/extensions/developer/helpers/project_schema'
require 'legion/extensions/exec/helpers/source_manifest'

module Legion
  module Extensions
    module Developer
      module Helpers
        # Validates immutable verification declarations and prepares the bounded
        # Validator successor assignment. Exec remains the report producer; this
        # helper neither invokes Exec nor writes custody records.
        module VerificationHandoff
          include Legion::Extensions::Helpers::Lex
          extend self

          EXEC_PROJECT_REPORT = {
            runner_class: 'Legion::Extensions::Exec::Runners::ProjectReport',
            function:     'verify'
          }.freeze
          CHECKS = %w[rspec rubocop].freeze
          DECLARATION_FIELDS = %i[
            schema claim producer project_ref scope_ref operation_id implementation_ref source_set_digest
            check_contract_ref check_contract_digest checks
          ].freeze
          EXPECTED_FIELDS = %i[
            project_ref scope_ref operation_id implementation_ref source_set_digest check_contract_ref
            check_contract_digest checks execution_refs report_digest
          ].freeze

          def producer_result(result:, declaration:, **)
            report = result.is_a?(Hash) ? result[:report] : nil
            bytes = result.is_a?(Hash) ? result[:report_bytes] : nil
            report_digest = result.is_a?(Hash) ? result[:report_digest] : nil
            expected = result.is_a?(Hash) ? result[:verification_expected] : nil
            valid = result.is_a?(Hash) && report.is_a?(Hash) && bytes.is_a?(String) && report_digest.is_a?(String) && expected.is_a?(Hash)
            reject!(reason: :verification_unavailable) unless valid
            digest(value: report_digest)
            decoded = json_load(bytes)
            canonical_report = json_load(json_dump(report))
            reject!(reason: :verification_bytes_mismatch) unless decoded == canonical_report
            validate_report(report: decoded, report_digest: report_digest, expected: expected, declaration: declaration)

            { success: true, report_bytes: bytes, report_digest: report_digest, verification_expected: expected }
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :developer_verification_report)
            { success: false, reason: :invalid_verification_report }
          rescue Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid => e
            { success: false, reason: e.reason }
          end

          def validate_request(request:, materials:, **)
            return true unless request.is_a?(Hash) && request[:operations].is_a?(Hash)

            request[:operations].each do |operation_id, operation|
              next unless operation.is_a?(Hash) && verification_operation?(operation: operation)

              declaration = expected_declaration(request: request, operation_id: operation_id, operation: operation, materials: materials)
              check_contract(declaration: declaration, materials: materials)
            end
            true
          end

          def successor_assignment(request:, request_digest:, verification_operation_id:, verification:, predecessor:, **)
            current = request_operation(request: request, operation_id: verification_operation_id)
            declaration = declaration_from_operation(request: request, operation_id: verification_operation_id, operation: current)
            reference = verification_reference(value: verification)
            expected = expected_result(value: verification.fetch(:expected), declaration: declaration)
            predecessor_reference = predecessor_reference(value: predecessor)
            digest(value: request_digest)

            slot = output_slot(operation: current, role: 'project_verification')
            reject!(reason: :verification_contract_unavailable) unless slot[:reference] == reference[:ref]
            successor_slot = output_slot(operation: current, role: 'assignment')
            next_operation_id = current[:next_stage]
            identifier(value: next_operation_id)
            next_operation = request_operation(request: request, operation_id: next_operation_id)
            valid_measurement_operation?(operation: next_operation, verification_ref: reference[:ref], successor_slot: successor_slot)

            assignment = next_operation.except(:input_ref, :materials).merge(
              schema:                    1,
              project_ref:               request[:project_ref],
              request_ref:               request[:request_ref],
              request_revision:          request[:request_revision],
              request_digest:            request_digest,
              scope_ref:                 request[:scope_ref],
              operation_id:              next_operation_id,
              output_scope:              request[:scope_ref],
              predecessor_effect_ref:    predecessor_reference[:ref],
              predecessor_effect_digest: predecessor_reference[:digest],
              verification_ref:          reference[:ref],
              verification_digest:       reference[:digest],
              verification_expected:     expected
            )
            assignment[:construction_policy] = request[:construction_policy] if request[:request_kind] == 'construct'
            bytes = Legion::Extensions::Developer::Helpers::ProjectSchema.bytes(value: assignment)
            { success: true, assignment: assignment, bytes: bytes, digest: Digest::SHA256.hexdigest(bytes) }
          rescue Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid => e
            { success: false, reason: e.reason }
          end

          private

          def verification_operation?(operation:, **)
            operation.key?(:verification_expected_ref) || operation.key?(:verification_expected_digest)
          end

          def expected_declaration(request:, operation_id:, operation:, materials:, **)
            declaration = declaration_from_operation(request: request, operation_id: operation_id, operation: operation)
            reference = operation[:verification_expected_ref]
            expected_digest = operation[:verification_expected_digest]
            material = Array(materials).find do |item|
              item.is_a?(Hash) && item[:reference] == reference && item[:role] == 'verification_expected'
            end
            reject!(reason: :verification_expected_unavailable) unless material && material[:bytes].is_a?(String)
            reject!(reason: :digest_mismatch) unless Digest::SHA256.hexdigest(material[:bytes]) == expected_digest
            decoded = json_load(material[:bytes])
            reject!(reason: :invalid_verification_expected) unless decoded == declaration

            declaration
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :developer_verification_expected)
            reject!(reason: :invalid_verification_expected)
          end

          def declaration_from_operation(request:, operation_id:, operation:, **)
            reject!(reason: :verification_contract_unavailable) unless operation[:action] == 'verify'
            reference = operation[:verification_expected_ref]
            expected_digest = operation[:verification_expected_digest]
            identifier(value: reference)
            digest(value: expected_digest)
            value = operation[:verification_expected]
            reject!(reason: :verification_contract_unavailable) unless value.is_a?(Hash)
            validate_declaration(value: value, request: request, operation_id: operation_id)
            value
          end

          def validate_declaration(value:, request:, operation_id:, **)
            valid = value.keys.sort == DECLARATION_FIELDS.sort && value[:schema] == 1 &&
                    value[:claim] == 'project_verification_expected' && value[:producer] == EXEC_PROJECT_REPORT &&
                    value[:project_ref] == request[:project_ref] && value[:scope_ref] == request[:scope_ref] &&
                    value[:operation_id] == operation_id.to_s && value[:checks] == CHECKS
            reject!(reason: :invalid_verification_expected) unless valid
            %i[project_ref scope_ref operation_id implementation_ref check_contract_ref].each { |key| identifier(value: value[key]) }
            %i[source_set_digest check_contract_digest].each { |key| digest(value: value[key]) }
            value
          end

          def check_contract(declaration:, materials:, **)
            material = check_contract_material(declaration: declaration, materials: materials)
            reject!(reason: :digest_mismatch) unless Digest::SHA256.hexdigest(material[:bytes]) == declaration[:check_contract_digest]

            contract = json_load(material[:bytes])
            reject!(reason: :invalid_check_contract) unless valid_check_contract?(contract: contract)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :developer_check_contract)
            reject!(reason: :invalid_check_contract)
          end

          def check_contract_material(declaration:, materials:, **)
            material = Array(materials).find do |item|
              item.is_a?(Hash) && item[:reference] == declaration[:check_contract_ref] && item[:role] == 'check_contract'
            end
            reject!(reason: :check_contract_unavailable) unless material && material[:bytes].is_a?(String)

            material
          end

          def valid_check_contract?(contract:, **)
            return false unless contract.is_a?(Hash) && contract.keys.sort == %i[checks rspec_example_ids rubocop_paths schema_version]
            return false unless contract[:schema_version] == 1 && contract[:checks] == CHECKS

            %i[rspec_example_ids rubocop_paths].all? { |key| valid_check_rows?(value: contract[key]) }
          end

          def valid_check_rows?(value:, **)
            value.is_a?(Array) && value.any? && value.all? { |item| item.is_a?(String) && !item.empty? } && value.uniq == value
          end

          def expected_result(value:, declaration:, **)
            valid = value.is_a?(Hash) && value.keys.sort == EXPECTED_FIELDS.sort && value[:checks] == CHECKS
            reject!(reason: :invalid_verification_expected) unless valid
            %i[project_ref scope_ref operation_id implementation_ref check_contract_ref].each { |key| identifier(value: value[key]) }
            %i[source_set_digest check_contract_digest report_digest].each { |key| digest(value: value[key]) }
            execution_refs = value[:execution_refs]
            valid_refs = execution_refs.is_a?(Array) && execution_refs.size == CHECKS.size && execution_refs.uniq == execution_refs &&
                         execution_refs.all? { |item| item.is_a?(String) && !item.empty? }
            reject!(reason: :invalid_execution_references) unless valid_refs
            identity = DECLARATION_FIELDS - %i[schema claim producer]
            reject!(reason: :verification_identity_mismatch) unless identity.all? { |key| value[key] == declaration[key] }

            value
          end

          def validate_report(report:, report_digest:, expected:, declaration:, **)
            required = %i[
              schema_version project_ref scope_ref operation_id implementation_ref source_set_digest check_contract_ref
              check_contract_digest executions report status success report_digest
            ]
            reject!(reason: :invalid_verification_report) unless required.all? { |key| report.key?(key) } && report[:schema_version] == 2
            canonical = {
              schema_version:        report[:schema_version],
              project_ref:           report[:project_ref],
              scope_ref:             report[:scope_ref],
              operation_id:          report[:operation_id],
              implementation_ref:    report[:implementation_ref],
              source_set_digest:     report[:source_set_digest],
              check_contract_ref:    report[:check_contract_ref],
              check_contract_digest: report[:check_contract_digest],
              executions:            report[:executions],
              report:                report[:report]
            }
            actual_digest = Legion::Extensions::Exec::Helpers::SourceManifest.digest(value: canonical)
            reject!(reason: :report_digest_mismatch) unless report[:report_digest] == report_digest && actual_digest == report_digest
            expected_value = expected_result(value: expected, declaration: declaration)
            identity = %i[
              project_ref scope_ref operation_id implementation_ref source_set_digest check_contract_ref check_contract_digest
            ]
            reject!(reason: :verification_identity_mismatch) unless identity.all? { |key| report[key] == expected_value[key] }
            starts = report[:executions].is_a?(Array) ? report[:executions].map { |execution| execution[:start_id] } : nil
            reject!(reason: :invalid_execution_references) unless starts == expected_value[:execution_refs]
          end

          def request_operation(request:, operation_id:, **)
            identifier(value: operation_id)
            operation = request.is_a?(Hash) && request[:operations].is_a?(Hash) ? request[:operations][operation_id.to_sym] : nil
            reject!(reason: :verification_contract_unavailable) unless operation.is_a?(Hash)

            operation
          end

          def valid_measurement_operation?(operation:, verification_ref:, successor_slot:, **)
            valid = operation[:action] == 'measure' && Array(operation[:materials]).include?(verification_ref) &&
                    operation[:input_ref] == successor_slot[:reference] && !operation.key?(:verification_ref) &&
                    !operation.key?(:verification_digest) && !operation.key?(:verification_expected)
            reject!(reason: :verification_contract_unavailable) unless valid
            output_slot(operation: operation, role: 'project_measurement')
          end

          def output_slot(operation:, role:, **)
            slots = operation.fetch(:outputs, {}).values.select { |slot| slot.is_a?(Hash) && slot[:role] == role }
            reject!(reason: :verification_contract_unavailable) unless slots.size == 1

            slots.first
          end

          def verification_reference(value:, **)
            reject!(reason: :verification_contract_unavailable) unless value.is_a?(Hash) && value.keys.sort == %i[digest expected ref]
            identifier(value: value[:ref])
            digest(value: value[:digest])

            value
          end

          def predecessor_reference(value:, **)
            reject!(reason: :verification_contract_unavailable) unless value.is_a?(Hash) && value.keys.sort == %i[digest ref]
            identifier(value: value[:ref])
            digest(value: value[:digest])

            value
          end

          def identifier(value:, **)
            Legion::Extensions::Developer::Helpers::ProjectSchema.identifier(value: value)
          end

          def digest(value:, **)
            valid = value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
            reject!(reason: :digest_mismatch) unless valid
          end

          def reject!(reason:, **)
            Legion::Extensions::Developer::Helpers::ProjectSchema.reject!(reason: reason)
          end
        end
      end
    end
  end
end
