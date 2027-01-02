# frozen_string_literal: true

module Legion
  module Extensions
    module Developer
      module Helpers
        module DestinationResolver
          include Legion::Extensions::Developer::Helpers::ProjectSchema
          extend self

          def resolve(request:, task_context: nil, **)
            return { success: false, reason: :invalid_destination } unless request.is_a?(Hash) && request[:operations].is_a?(Hash)

            context = operation_context(task_context: task_context)
            operations = request[:operations].to_h do |operation_id, operation|
              resolved = resolve_operation(operation: operation, task_context: context)
              return resolved unless resolved[:success]

              [operation_id, resolved[:operation]]
            end
            { success: true, request: request.merge(operations: operations) }
          rescue Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid => e
            { success: false, reason: e.reason }
          end

          def resolve_operation(operation:, task_context:, **)
            return { success: false, reason: :invalid_destination } unless operation.is_a?(Hash)

            destination = operation[:destination]
            return { success: true, operation: operation } if numeric_destination?(value: destination)
            return { success: false, reason: :invalid_destination } unless natural_destination?(value: destination)

            target = active_target(destination: destination, task_context: task_context)
            return { success: false, reason: :destination_unavailable } unless target

            resolution = resolution(destination: destination, target: target)
            { success: true, operation: operation.merge(destination: { function_id: target[:function_id] }, destination_resolution: resolution) }
          end

          def active_target(destination:, task_context:, **)
            # Active+unique lookup is an optional rollout API introduced by Data 1.11.30.
            return unless Legion::Data::Model::Function.respond_to?(:active_runner_function)

            options = {}
            options[:tenant_id] = task_context[:tenant_id] if task_context[:tenant_id]
            target = Legion::Data::Model::Function.active_runner_function(
              runner_class: destination[:runner_class], function: destination[:function], **options
            )
            target if target && target[:namespace] == destination[:runner_class]
          end

          def resolution(destination:, target:, **)
            identity = {
              schema: 1, runner_class: destination[:runner_class], function: destination[:function],
              function_id: target[:function_id], runner_id: target[:runner_id], namespace: target[:namespace]
            }
            identity.merge(resolution_digest: digest(bytes: bytes(value: identity)))
          end

          def numeric_destination?(value:, **)
            value.is_a?(Hash) && value.keys == [:function_id] && value[:function_id].is_a?(Integer) && value[:function_id].positive?
          end

          def natural_destination?(value:, **)
            value.is_a?(Hash) && value.keys.sort == %i[function
                                                       runner_class] && runner_class?(value: value[:runner_class]) && function?(value: value[:function])
          end

          def runner_class?(value:, **)
            value.is_a?(String) && value.match?(/\A(?:[A-Z][A-Za-z0-9_]*::)+[A-Z][A-Za-z0-9_]*\z/)
          end

          def function?(value:, **)
            value.is_a?(String) && value.match?(/\A[a-z_][a-z0-9_]*\z/)
          end
        end
      end
    end
  end
end
