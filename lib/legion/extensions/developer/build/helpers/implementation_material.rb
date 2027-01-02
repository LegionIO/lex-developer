# frozen_string_literal: true

require 'legion/extensions/exec/helpers/source_manifest'
require 'legion/extensions/exec/helpers/isolated_process'

module Legion
  module Extensions
    module Developer
      module Build
        module Helpers
          # A static adapter over the actual candidate bytes; it launches nothing.
          module ImplementationMaterial
            include Legion::Extensions::Helpers::Lex
            include Legion::Extensions::Developer::Helpers::ProjectSchema
            extend self

            def build(request:, request_digest:, assignment:, sources:, runtime:, limits:, adapter:, **)
              template = assignment[:exec_manifest]
              valid = template.is_a?(Hash) && template[:entries].is_a?(Array) && template[:dependencies].is_a?(Array) &&
                      runtime.is_a?(Hash) && runtime[:adapter] == adapter && limits.is_a?(Hash)
              reject!(reason: :implementation_contract_unavailable) unless valid
              reject!(reason: :implementation_contract_unavailable) unless template[:entries].map { |item| item[:path] }.sort == sources.keys.sort
              entries = template[:entries].map do |entry|
                parent = request.fetch(:source_manifest).fetch(:entries).find { |item| item[:path] == entry[:path] }
                validate_entry(entry: entry, parent: parent, request: request)
                source = sources.fetch(entry[:path])
                entry.slice(:path, :role, :mode).merge(bytes: source, byte_length: source.bytesize, sha256: Digest::SHA256.hexdigest(source))
              end
              manifest = template.slice(:entry, :receiver, :method, :calling_convention).merge(schema_version: 1, entries: entries, dependencies: [])
              manifest[:dependencies] = dependencies(declarations: template[:dependencies], entries: entries)
              source = Legion::Extensions::Exec::Helpers::SourceManifest.new(document: manifest)
              manifest[:source_set_digest] = source.source_set_digest
              reject!(reason: :unsupported_manifest) unless source.valid?(limits: limits, adapter: adapter)
              {
                schema_version: 1, scope_ref: request[:scope_ref], parent_ref: assignment[:parent_ref], source_set_digest: source.source_set_digest,
                implementation_digest: source.implementation_digest(runtime: runtime), manifest: manifest, runtime: runtime, limits: limits,
                execution_limits: { timeout_seconds: limits[:timeout_seconds], output_bytes: limits[:output_bytes],
                                    stderr_bytes: Legion::Extensions::Exec::Helpers::IsolatedProcess::STDERR_LIMIT,
                                    cpu_seconds: limits[:timeout_seconds].ceil, file_bytes: 1_048_576 },
                original_request: request.slice(:project_ref, :request_ref, :request_revision).merge(request_digest: request_digest),
                parent_source_manifest: request[:source_manifest]
              }
            end

            def validate_entry(entry:, parent:, request:, **)
              if parent
                mode = Integer(parent[:mode], 8) & 0o777
                reject!(reason: :unsupported_manifest) unless entry[:role] == parent[:role] && entry[:mode] == mode
              else
                permitted = request.fetch(:permitted_edits).find { |item| item[:path] == entry[:path] }
                reject!(reason: :unsupported_manifest) unless permitted && permitted[:action] == 'create' && permitted[:expected_absence] == true
              end
            end

            def dependencies(declarations:, entries:, **)
              declarations.map do |dependency|
                identifier(value: dependency[:name])
                identifier(value: dependency[:version])
                metadata = entries.select { |item| item[:role] == dependency[:name] }.sort_by { |item| item[:path].b }
                                  .map { |item| item.slice(:path, :role, :mode, :byte_length, :sha256) }
                reject!(reason: :unsupported_manifest) if metadata.empty?
                dependency.slice(:name, :version).merge(sha256: Legion::Extensions::Exec::Helpers::SourceManifest.digest(value: metadata))
              end
            end
          end
        end
      end
    end
  end
end
