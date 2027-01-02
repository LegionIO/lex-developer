# frozen_string_literal: true

require 'digest'
require 'legion/json'
require 'legion/json/helper'

module Legion
  module Extensions
    module Developer
      module Helpers
        module ProjectSchema
          include Legion::JSON::Helper
          extend self

          class Invalid < StandardError
            attr_reader :reason

            def initialize(reason)
              @reason = reason
              super(reason.to_s)
            end
          end

          def reject!(reason: :invalid_manifest, **)
            raise Legion::Extensions::Developer::Helpers::ProjectSchema::Invalid, reason
          end

          def bytes(value:, **)
            json_dump(canonical(value: value))
          end

          def digest(bytes:, **)
            Digest::SHA256.hexdigest(bytes)
          end

          def canonical(value:, **)
            case value
            when Hash
              pairs = value.map do |key, item|
                reject! unless key.is_a?(String) || key.is_a?(Symbol)
                [text(value: key.to_s), canonical(value: item)]
              end
              reject! unless pairs.map(&:first).uniq.size == pairs.size
              pairs.sort_by { |key, _| key.b }.to_h
            when Array then value.map { |item| canonical(value: item) }
            when String then text(value: value)
            when Integer, true, false, nil then value
            else reject!
            end
          end

          def text(value:, **)
            reject! unless value.is_a?(String)
            result = value.dup.force_encoding(Encoding::UTF_8)
            reject! unless result.valid_encoding?
            result
          end

          def identifier(value:, **)
            result = text(value: value)
            reject! if result.empty? || result.bytesize > 255 || result.include?("\0")
            result
          end

          def tenant(task_context: nil, **)
            value = operation_context(task_context: task_context)[:tenant_id]
            reject!(reason: :tenant_scope_unavailable) unless value.is_a?(String) && !value.empty? && value.bytesize <= 100
            value
          end

          def operation_context(task_context: nil, **)
            native = Thread.current[:legion_context] || {}
            supplied = task_context || {}
            reject!(reason: :tenant_scope_unavailable) unless native.is_a?(Hash) && supplied.is_a?(Hash)
            %i[tenant_id task_id parent_id master_id function_id chain_id relationship_id entry_binding principal_id principal_type
               originating_principal_id originating_principal_type principal_source principal_authenticated operation_owner
               local_operation].each do |key|
              next unless native.key?(key) && supplied.key?(key) && native[key] != supplied[key]

              reject!(reason: if key == :tenant_id
                                :tenant_scope_unavailable
                              elsif %i[principal_id principal_type principal_source principal_authenticated operation_owner].include?(key)
                                :owner_scope_unavailable
                              else
                                :effect_conflict
                              end)
            end
            native.merge(supplied)
          end

          def schema(value:, **)
            reject!(reason: :unsupported_schema) unless value.is_a?(Hash) && value[:schema] == 1
          end

          def request_revision(value:, expected:, **)
            reject! unless value.is_a?(Integer) && value.positive?
            reject! unless expected.nil? || (expected.is_a?(Integer) && expected.positive?)
          end

          def request(value:, project_ref:, request_ref:, revision:, max_entries:, **)
            schema(value: value)
            expected = { project_ref: project_ref, request_ref: request_ref, request_revision: revision }
            reject! unless expected.all? { |key, item| value[key] == item }
            identifier(value: value[:scope_ref])
            reject! unless %w[construct consume consequence].include?(value[:request_kind])
            reject! if (value[:request_kind] == 'construct') && !%w[artifact_only independently_assessed].include?(value[:construction_policy])
            operations(value: value[:operations], max_entries: max_entries)
            if value.key?(:initial_assignment)
              Legion::Extensions::Developer::Helpers::ProjectSchema.initial_assignment(value:      value[:initial_assignment],
                                                                                       operations: value[:operations])
            end
            material_declarations(value: value.fetch(:materials, []), max_entries: max_entries)
            initial_outputs_absent(request: value)
            manifest(value: value[:source_manifest], max_entries: max_entries) if value.key?(:source_manifest)
            edits(value: value[:permitted_edits], max_entries: max_entries) if value.key?(:permitted_edits)
            source_contract(value: value) if value.key?(:source_manifest) || value.key?(:permitted_edits)
            strategy(value: value[:strategy], max_entries: max_entries) if value.key?(:strategy)
            bytes(value: value)
          end

          def initial_outputs_absent(request:, **)
            initial_refs = request.fetch(:materials, []).map { |item| item[:reference] }
            reserved = request[:operations].values.flat_map do |operation|
              [operation[:effect_receipt_ref], *operation[:outputs].values.map { |item| item[:reference] }]
            end
            reject! if initial_refs.intersect?(reserved)
          end

          def operations(value:, max_entries:, **)
            reject! unless value.is_a?(Hash) && value.size.between?(1, max_entries)
            inputs = []
            receipts = []
            outputs = []
            value.each do |operation_id, operation|
              identifier(value: operation_id.to_s)
              reject! unless operation.is_a?(Hash)
              identifier(value: operation[:action])
              destination(value: operation[:destination])
              destination_resolution(value: operation[:destination_resolution]) if operation.key?(:destination_resolution)
              inputs << identifier(value: operation[:input_ref])
              receipts << identifier(value: operation[:effect_receipt_ref])
              outputs(value: operation[:outputs], max_entries: max_entries)
              if operation.key?(:materials)
                reject! unless operation[:materials].is_a?(Array) && operation[:materials].size <= max_entries
                operation[:materials].each { |reference| identifier(value: reference) }
              end
              outputs.concat(operation[:outputs].values.map { |output| output[:reference] })
            end
            reject! unless [inputs, receipts, outputs].all? { |references| references.uniq.size == references.size }
            reject! if receipts.intersect?(inputs + outputs)
          end

          def initial_assignment(value:, operations:, **)
            reject! unless value.is_a?(Hash) && value.keys.sort == %i[max_bytes operation_id].sort
            identifier(value: value[:operation_id])
            reject! unless value[:max_bytes].is_a?(Integer) && value[:max_bytes].positive?
            operation = operations[value[:operation_id].to_sym]
            reject! unless operation.is_a?(Hash) && operation[:input_ref].is_a?(String)
          end

          def material_declarations(value:, max_entries:, **)
            reject! unless value.is_a?(Array) && value.size <= max_entries
            value.each do |material|
              reject! unless material.is_a?(Hash)
              identifier(value: material[:reference])
              identifier(value: material[:role])
              reject! unless material[:byte_length].is_a?(Integer) && material[:byte_length] >= 0 && digest?(value: material[:sha256])
            end
          end

          def destination(value:, **)
            reject! unless value.is_a?(Hash) && value.keys == [:function_id] && value[:function_id].is_a?(Integer) && value[:function_id].positive?
          end

          def destination_resolution(value:, **)
            required = %i[function function_id namespace resolution_digest runner_class runner_id schema]
            reject! unless value.is_a?(Hash) && value.keys.sort == required.sort && value[:schema] == 1 &&
                           value[:runner_class].is_a?(String) && value[:function].is_a?(String) &&
                           value[:namespace] == value[:runner_class] && value[:function_id].is_a?(Integer) && value[:function_id].positive? &&
                           value[:runner_id].is_a?(Integer) && value[:runner_id].positive? && digest?(value: value[:resolution_digest])
            identity = value.except(:resolution_digest)
            reject! unless value[:resolution_digest] == digest(bytes: bytes(value: identity))
          end

          def outputs(value:, max_entries:, **)
            reject! unless value.is_a?(Hash) && value.size <= max_entries
            value.each_value do |output|
              reject! unless output.is_a?(Hash)
              identifier(value: output[:reference])
              identifier(value: output[:role])
              reject! unless output[:max_bytes].is_a?(Integer) && output[:max_bytes].positive? && output[:expected_absence] == true
            end
          end

          def path(value:, **)
            identifier(value: value)
            reject! if value.include?('\\') || value.start_with?('/') || value.split('/', -1).intersect?(['', '.', '..'])
            value
          end

          def original_recording_context(request:, **)
            context = Legion::Context.current_task_context || {}
            task_id, function_id = context.values_at(:task_id, :function_id)
            native = [task_id, function_id].all? { |value| value.is_a?(Integer) && value.positive? }
            declarations = request.fetch(:materials, [])
            claimed = declarations.any? { |material| material.key?(:source) }
            reject!(reason: :source_provenance_unavailable) if claimed && !native
            return unless native

            declarations.each { |material| validate_material_source(request: request, material: material, context: context) if material.key?(:source) }
            bytes(value: {
                    schema: 1, native_task_ref: task_id, function_id: function_id, request_digest: digest(bytes: bytes(value: request)),
              materials: declarations.map { |item| item.slice(:reference, :role, :byte_length, :sha256) }
                  })
          end

          def validate_material_source(request:, material:, context:, **)
            source = material[:source]
            keys = %i[function_id input_digest input_ref native_task_ref scope_ref source_operation]
            valid = source.is_a?(Hash) && source.keys.sort == keys &&
                    source[:native_task_ref] == context[:task_id] && source[:function_id] == context[:function_id] &&
                    source[:scope_ref] == request[:scope_ref] && digest?(value: source[:input_digest])
            reject!(reason: :source_provenance_conflict) unless valid
            identifier(value: source[:source_operation])
            input = request.fetch(:materials).find { |item| item[:reference] == source[:input_ref] }
            reject!(reason: :source_provenance_conflict) unless input && input[:sha256] == source[:input_digest]
            source
          end

          def initial_material_source(row:, reference:, role:, material_digest:, byte_length:, **)
            declaration = row[:request].fetch(:materials, []).find { |item| item[:reference] == reference && item[:role] == role }
            return {} unless declaration&.key?(:source)

            encoded = row[:original_recording_context]
            reject!(reason: :source_provenance_unavailable) unless encoded.is_a?(String)
            context = json_load(encoded.to_s)
            valid = context.is_a?(Hash) && context[:schema] == 1 && context[:request_digest] == row[:request_digest] &&
                    declaration[:sha256] == material_digest && declaration[:byte_length] == byte_length &&
                    [context[:native_task_ref], context[:function_id]].all? { |value| value.is_a?(Integer) && value.positive? }
            reject!(reason: :source_provenance_conflict) unless valid
            source = validate_material_source(request: row[:request], material: declaration,
                                              context: { task_id: context[:native_task_ref], function_id: context[:function_id] })
            source.merge(source: source)
          end

          def manifest(value:, max_entries:, **)
            schema(value: value)
            reject! unless value[:revision].is_a?(Integer) && value[:revision].positive?
            entries = value[:entries]
            reject! unless entries.is_a?(Array) && entries.size <= max_entries
            paths = manifest_entries(entries: entries)
            manifest_interface(value: value, max_entries: max_entries, paths: paths)
          end

          def manifest_entries(entries:, **)
            modes = %w[100644 100755]
            paths = entries.map do |entry|
              reject! unless entry.is_a?(Hash) && modes.include?(entry[:mode])
              identifier(value: entry[:role])
              identifier(value: entry[:material_ref])
              reject! unless entry[:byte_length].is_a?(Integer) && entry[:byte_length] >= 0 && digest?(value: entry[:sha256])
              path(value: entry[:path])
            end
            reject! unless paths.uniq.size == paths.size
            reject! if paths.any? { |entry| paths.any? { |other| other.start_with?("#{entry}/") } }
            paths
          end

          def manifest_interface(value:, max_entries:, paths:, **)
            if value.key?(:dependencies)
              reject! unless value[:dependencies].is_a?(Array) && value[:dependencies].size <= max_entries
              value[:dependencies].each do |dependency|
                reject! unless dependency.is_a?(Hash)
                identifier(value: dependency[:name])
                identifier(value: dependency[:revision])
              end
            end
            return unless value.key?(:calling_convention)

            convention = value[:calling_convention]
            reject! unless convention.is_a?(Hash)
            path(value: convention[:entry_path])
            reject! unless paths.include?(convention[:entry_path])
            identifier(value: convention[:function])
          end

          def edits(value:, max_entries:, **)
            reject! unless value.is_a?(Array) && value.size <= max_entries
            actions = %w[create replace remove body statement unchanged]
            paths = value.map do |edit|
              reject! unless edit.is_a?(Hash) && actions.include?(edit[:action])
              if edit[:action] == 'create'
                reject! unless edit[:expected_absence] == true
              else
                reject! unless digest?(value: edit[:prior_digest])
              end
              path(value: edit[:path])
            end
            reject! unless paths.uniq.size == paths.size
            reject! if paths.any? { |entry| paths.any? { |other| other.start_with?("#{entry}/") } }
          end

          def digest?(value:, **)
            value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
          end

          def source_contract(value:, **)
            source = value[:source_manifest]
            reject! unless source.is_a?(Hash)
            materials = value.fetch(:materials, [])
            reject! unless materials.is_a?(Array)
            entries = source.fetch(:entries)
            entries.each do |entry|
              material = materials.find { |item| item[:reference] == entry[:material_ref] }
              reject! unless material && material[:role] == entry[:role] && material[:sha256] == entry[:sha256] && material[:byte_length] == entry[:byte_length]
            end
            value.fetch(:permitted_edits, []).each do |edit|
              entry = entries.find { |item| item[:path] == edit[:path] }
              if edit[:action] == 'create'
                reject! if entry
              else
                reject! unless entry && entry[:sha256] == edit[:prior_digest]
              end
            end
          end

          def strategy(value:, max_entries:, **)
            reject! unless value.is_a?(Hash)
            %i[max_model_requests max_tool_calls max_revisions].each do |key|
              reject! unless value[key].is_a?(Integer) && value[key] >= 0
            end
            previous = value[:prior_requests]
            reject! unless previous.is_a?(Array) && previous.size <= max_entries
            previous.each do |item|
              reject! unless item.is_a?(Hash)
              identifier(value: item[:reference])
              reject! unless digest?(value: item[:digest])
            end
          end

          def evidence(value:, terminal:, **)
            schema(value: value)
            reject! unless value.keys.sort == %i[action destination effect input observed_result request schema].sort
            identifier(value: value[:action])
            destination(value: value[:destination])
            evidence_request(value: value[:request])
            input = value[:input]
            reject! unless input.is_a?(Hash) && input.keys.sort == %i[reference digest].sort && digest?(value: input[:digest])
            identifier(value: input[:reference])
            reject! unless value[:observed_result].is_a?(Hash)
            bytes(value: value)
            evidence_effect(value: value[:effect], terminal: terminal)
          end

          def evidence_request(value:, **)
            request = value
            reject! unless request.is_a?(Hash) && request.keys.sort == %i[tenant_id project_ref request_ref request_revision request_digest].sort
            reject! unless request[:request_revision].is_a?(Integer) && request[:request_revision].positive? && digest?(value: request[:request_digest])
            %i[tenant_id project_ref request_ref].each { |key| identifier(value: request[key]) }
          end

          def evidence_effect(value:, terminal:, **)
            effect = value
            reject! unless effect.is_a?(Hash) && effect.keys.sort == %i[kind identity task_id root_task_id].sort
            identifier(value: effect[:kind])
            reject! unless %i[task_id root_task_id].all? { |key| effect[key].is_a?(Integer) && effect[key].positive? }
            return false if effect[:identity].nil? && !terminal

            identifier(value: effect[:identity])
            true
          end
        end
      end
    end
  end
end
