# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/developer/build/helpers/python_adapter'
require 'legion/extensions/developer/build/helpers/ruby_adapter'

module Legion
  module Extensions
    module Developer
      module Build
        module Helpers
          module Assignment
            include Legion::Extensions::Helpers::Lex
            extend self

            def resolve(scope_ref:, operation_id:, input_ref:, input_digest:, action:, task_context: nil, **)
              return { success: false, reason: :invalid_reference } unless references?(scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref)
              return { success: false, reason: :invalid_digest } unless digest?(value: input_digest)

              context = task_context || Thread.current[:legion_context] || {}
              owner = custody_owner(task_context: context)
              result = owner.resolve_assignment(
                scope_ref: scope_ref, operation_id: operation_id, input_ref: input_ref, input_digest: input_digest,
                action: action, task_context: context
              )
              return result unless result[:success]

              adapter = select_adapter(assignment: result[:assignment])
              return result.merge(success: false, reason: adapter[:reason]) unless adapter[:success]

              ordinary_context = resolve_context(
                owner: owner, assignment: result[:assignment], scope_ref: scope_ref, operation_id: operation_id, task_context: context
              )
              return result.merge(success: false, reason: ordinary_context[:reason]) unless ordinary_context[:success]

              result.merge(owner: owner, task_context: context, adapter: adapter[:adapter], adapter_name: adapter[:name],
                           adapter_contract: adapter[:contract], ordinary_context: ordinary_context)
            end

            def select_adapter(assignment:, **)
              unless assignment.is_a?(Hash) && adapter_declared?(assignment: assignment)
                return { success: true, adapter: Legion::Extensions::Developer::Build::Helpers::RubyAdapter, name: 'ruby',
                         contract: { legacy: true, name: 'ruby' } }
              end

              contract = assignment[:adapter]
              return { success: false, reason: :invalid_adapter } unless explicit_adapter?(assignment: assignment)
              return { success: false, reason: :invalid_adapter } unless contract.is_a?(Hash) && assignment[:adapter_ref] == contract[:ref] &&
                                                                         assignment[:adapter_revision] == contract[:revision]

              case contract[:name]
              when 'ruby'
                { success: true, adapter: Legion::Extensions::Developer::Build::Helpers::RubyAdapter, name: 'ruby', contract: contract }
              when 'python'
                { success: true, adapter: Legion::Extensions::Developer::Build::Helpers::PythonAdapter, name: 'python', contract: contract }
              else
                { success: false, reason: :adapter_unavailable }
              end
            end

            def resolve_context(owner:, assignment:, scope_ref:, operation_id:, task_context:, **)
              return omitted_context unless assignment.key?(:context)

              document = assignment[:context]
              return { success: false, reason: :invalid_context } unless valid_context_document?(document: document)
              return { success: false, reason: :context_limit } if document[:items].sum { |item| item[:byte_length] } > document[:max_bytes]
              return { success: false, reason: :context_unavailable } if document[:required] == true && document[:items].empty?

              items = document[:items].map do |item|
                material = owner.read_material(
                  scope_ref: scope_ref, operation_id: operation_id, reference: item[:reference], digest: item[:digest],
                  role: item[:role], task_context: task_context
                )
                return material unless material[:success]
                return { success: false, reason: :digest_mismatch } unless material[:material].bytesize == item[:byte_length] &&
                                                                           Digest::SHA256.hexdigest(material[:material]) == item[:digest]

                item.merge(source: material[:material])
              end
              return { success: false, reason: :context_limit } if items.sum { |item| item[:source].bytesize } > document[:max_bytes]

              {
                success:        true,
                relevant_files: items.map { |item| { path: item[:label], source: item[:source], sha256: item[:digest] } },
                consumption:    {
                  schema: 1, state: :offered, required: document[:required], max_bytes: document[:max_bytes],
                  items: items.map { |item| item.slice(:label, :reference, :digest, :byte_length, :role, :lineage).compact }
                }
              }
            end

            def adapter_declared?(assignment:, **)
              %i[adapter adapter_ref adapter_revision].any? { |key| assignment.key?(key) }
            end

            def explicit_adapter?(assignment:, **)
              %i[adapter adapter_ref adapter_revision].all? { |key| assignment.key?(key) }
            end

            def valid_context_document?(document:, **)
              return false unless document.is_a?(Hash) && document.keys.sort == %i[items max_bytes required schema] && document[:schema] == 1 &&
                                  [true, false].include?(document[:required]) && document[:max_bytes].is_a?(Integer) && document[:max_bytes].positive? &&
                                  document[:items].is_a?(Array)

              labels = document[:items].map { |item| item.is_a?(Hash) ? item[:label] : nil }
              labels.uniq.size == labels.size && document[:items].all? { |item| valid_context_item?(item: item) }
            end

            def valid_context_item?(item:, **)
              allowed = %i[byte_length digest label lineage reference role]
              return false unless item.is_a?(Hash) && item.keys.all? { |key| allowed.include?(key) } &&
                                  %i[byte_length digest label reference role].all? { |key| item.key?(key) }
              return false unless identifier?(value: item[:label]) && identifier?(value: item[:reference]) && identifier?(value: item[:role]) &&
                                  digest?(value: item[:digest]) && item[:byte_length].is_a?(Integer) && item[:byte_length] >= 0

              !item.key?(:lineage) || valid_lineage?(value: item[:lineage])
            end

            def valid_lineage?(value:, **)
              allowed = %i[input_digest input_ref observation_digest observation_ref output_digest output_ref producer task_id
                           raw_string_sha256 serialized_output_digest source_set_digest implementation_digest execution_ref]
              return false unless value.is_a?(Hash) && value.keys.all? { |key| allowed.include?(key) }
              return false unless !value.key?(:producer) || identifier?(value: value[:producer])
              return false unless !value.key?(:task_id) || (value[:task_id].is_a?(Integer) && value[:task_id].positive?)

              return false unless valid_lineage_metadata?(value: value)

              %i[input output observation].all? do |name|
                reference = value[:"#{name}_ref"]
                digest = value[:"#{name}_digest"]
                (reference.nil? && digest.nil?) || (identifier?(value: reference) && digest?(value: digest))
              end
            end

            def valid_lineage_metadata?(value:, **)
              checksums = %i[raw_string_sha256 serialized_output_digest source_set_digest implementation_digest]
              checksums.all? { |key| !value.key?(key) || digest?(value: value[key]) } &&
                (!value.key?(:execution_ref) || identifier?(value: value[:execution_ref]))
            end

            def omitted_context(**)
              { success: true, relevant_files: [], consumption: { state: :omitted, reason: :context_not_supplied } }
            end

            def custody_owner(task_context:, **)
              if Legion::Extensions::Developer::Helpers::LocalProjectRequest.local_candidate?(task_context: task_context)
                Legion::Extensions::Developer::Helpers::LocalProjectRequest
              else
                Legion::Extensions::Developer::Helpers::ProjectRequest
              end
            end

            def references?(scope_ref:, operation_id:, input_ref:, **)
              [scope_ref, operation_id, input_ref].all? do |value|
                value.is_a?(String) && value.valid_encoding? && value.bytesize.between?(1, 255) && !value.include?("\0")
              end
            end

            def digest?(value:, **)
              value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
            end

            def identifier?(value:, **)
              value.is_a?(String) && value.valid_encoding? && value.bytesize.between?(1, 255) && !value.include?("\0")
            end
          end
        end
      end
    end
  end
end
