# frozen_string_literal: true

require 'legion/extensions/developer/helpers/recorded_material'

module Legion
  module Extensions
    module Developer
      module Build
        module Helpers
          # Independent measurement keeps its declared answer/control objects out of authoring inputs.
          class IndependentInputs
            include Legion::Extensions::Helpers::Lex
            include Legion::Extensions::Developer::Helpers::ProjectSchema

            def initialize(request:, assignment:, owner:, task_context:, **)
              @request = request
              @assignment = assignment
              @owner = owner
              @context = task_context
              @reader = Legion::Extensions::Developer::Helpers::RecordedMaterial.new(request: request, owner: owner, task_context: task_context)
            end

            def verify(**)
              reference, expected_digest = @assignment.values_at(:evaluator_ref, :evaluator_digest)
              reject!(reason: :evaluator_unavailable) unless reference.is_a?(String) && digest?(value: expected_digest)
              evidence = @reader.read(reference: reference, digest: expected_digest, role: 'assessment', action: 'freeze_checks')
              artifact = evidence[:artifact]
              definition = artifact[:definition]
              valid = artifact[:schema_version] == 2 && artifact[:status] == 'sealed' && definition.is_a?(Hash) &&
                      definition[:scope_ref] == @request[:scope_ref]
              reject!(reason: :evaluator_unavailable) unless valid
              producer = @request.fetch(:request).fetch(:operations).fetch(evidence[:operation_id].to_sym)
              function = Legion::Data::Model::Function[producer.dig(:destination, :function_id)]
              valid_function = function && function.name == 'freeze_checks' && function.runner &&
                               function.runner.namespace == 'Legion::Extensions::Eval::Runners::Behavior'
              reject!(reason: :evaluator_unavailable) unless valid_function
              protected = [reference, reference_name(value: definition[:verifier_ref])]
              protected.concat(Array(definition[:cases]).flat_map do |item|
                [reference_name(value: item[:expected_ref]), reference_name(value: item[:control_ref])]
              end)
              verifier = read_verifier(reference: definition[:verifier_ref], operation_id: evidence[:operation_id])
              control_keys = %i[competent_ref wrong_ref parent_ref absence_ref]
              protected.concat(Array(verifier[:cases]).flat_map { |item| control_keys.map { |key| reference_name(value: item[key]) } })
              { artifact: artifact, protected_refs: protected.compact.uniq }
            end

            def read_verifier(reference:, operation_id:, **)
              name = reference_name(value: reference)
              reject!(reason: :evaluator_unavailable) unless name && digest?(value: reference[:digest])
              request = @request.fetch(:request)
              declarations = request.fetch(:materials, []) + request.fetch(:operations).values.flat_map { |operation| operation.fetch(:outputs).values }
              roles = declarations.select { |item| item[:reference] == name }.map { |item| item[:role] }.uniq
              reject!(reason: :evaluator_unavailable) unless roles.size == 1
              @reader.material(operation_id: operation_id, reference: name, digest: reference[:digest], role: roles.first)
            end

            def reference_name(value:, **)
              value[:reference] if value.is_a?(Hash) && value[:reference].is_a?(String)
            end

            def reject_contamination!(protected_refs:, references:, **)
              reject!(reason: :independent_input_conflict) if references.compact.intersect?(protected_refs)
            end
          end
        end
      end
    end
  end
end
