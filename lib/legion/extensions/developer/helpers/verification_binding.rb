# frozen_string_literal: true

require 'digest'
require 'legion/extensions/exec/helpers/source_manifest'
require 'legion/extensions/exec/helpers/strict_json'

module Legion
  module Extensions
    module Developer
      module Helpers
        # The project supplies the pinned input and its independent check context.
        # Authoring derives a new value; it never rewrites that input commitment.
        class VerificationBinding
          include Legion::Extensions::Helpers::Lex

          FIELDS = %i[project_ref scope_ref operation_id implementation_ref source_set_digest manifest check_contract_ref
                      check_contract_digest check_contract].freeze
          REPOSITORY_METADATA = %w[.git .hg .svn].freeze

          class Invalid < StandardError; end

          attr_reader :baseline, :candidate

          def initialize(binding:, **)
            @baseline = json_load(json_dump(binding))
            validate!(binding: @baseline)
          end

          def verify_material!(workspace_path:, candidate: false, **)
            binding = candidate ? @candidate : @baseline
            manifest = Legion::Extensions::Exec::Helpers::SourceManifest.new(document: binding.fetch(:manifest))
            raise Legion::Extensions::Developer::Helpers::VerificationBinding::Invalid, 'source_changed' unless manifest.unchanged?(directory: workspace_path)

            true
          end

          def expected_sha256(path:, **)
            @baseline[:manifest][:entries].find { |entry| entry[:path] == path }&.fetch(:sha256)
          end

          def self.validate_changes!(changes:, **)
            unless changes.is_a?(Array) && changes.any? && changes.all? { |row| row.is_a?(Hash) && row[:path].is_a?(String) && row[:content].is_a?(String) }
              raise Legion::Extensions::Developer::Helpers::VerificationBinding::Invalid, 'invalid_changes'
            end

            entries = changes.map do |row|
              { path: row[:path], role: 'source', mode: 0o644, byte_length: row[:content].bytesize,
                sha256: Digest::SHA256.hexdigest(row[:content]), bytes: row[:content] }
            end
            document = { schema_version: 1, entries: entries, dependencies: [] }
            native = Legion::Extensions::Exec::Helpers::SourceManifest.new(document: document)
            document[:source_set_digest] = native.source_set_digest
            safe_paths = entries.none? do |entry|
              entry[:path].split('/').any? do |part|
                Legion::Extensions::Developer::Helpers::VerificationBinding::REPOSITORY_METADATA.include?(part.downcase(:fold))
              end
            end
            unless safe_paths && native.valid_project?(limits: Legion::Extensions::Exec.settings[:isolation])
              raise Legion::Extensions::Developer::Helpers::VerificationBinding::Invalid, 'invalid_changes'
            end

            true
          end

          def derive!(changes:, **)
            Legion::Extensions::Developer::Helpers::VerificationBinding.validate_changes!(changes: changes)

            document = json_load(json_dump(@baseline[:manifest]))
            changes.each { |change| replace_entry!(document: document, change: change) }
            native = Legion::Extensions::Exec::Helpers::SourceManifest.new(document: document)
            metadata = native.metadata
            document[:dependencies] = document[:dependencies].map do |dependency|
              dependency.merge(sha256: Legion::Extensions::Exec::Helpers::SourceManifest.digest(
                value: metadata.select { |entry| entry[:role] == dependency[:name] }
              ))
            end
            document[:source_set_digest] = native.source_set_digest
            @candidate = @baseline.merge(manifest: document, source_set_digest: document[:source_set_digest])
            validate!(binding: @candidate)
            @candidate
          end

          def result(implementation_ref:, **)
            unless implementation_ref.is_a?(String) && implementation_ref.match?(/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/)
              raise Legion::Extensions::Developer::Helpers::VerificationBinding::Invalid, 'invalid_implementation_ref'
            end

            @candidate.merge(implementation_ref: implementation_ref)
          end

          private

          def validate!(binding:)
            unless binding.is_a?(Hash) && binding.keys.sort == Legion::Extensions::Developer::Helpers::VerificationBinding::FIELDS.sort &&
                   (binding.keys - %i[manifest check_contract]).all? { |key| binding[key].is_a?(String) && !binding[key].empty? }
              raise Legion::Extensions::Developer::Helpers::VerificationBinding::Invalid, 'invalid_binding'
            end

            validate_contract!(binding: binding)
            native = Legion::Extensions::Exec::Helpers::SourceManifest.new(document: binding[:manifest])
            unless native.valid_project?(limits: Legion::Extensions::Exec.settings[:isolation]) && binding[:source_set_digest] == native.source_set_digest &&
                   binding[:implementation_ref].match?(/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/)
              raise Legion::Extensions::Developer::Helpers::VerificationBinding::Invalid, 'invalid_manifest'
            end
          end

          def validate_contract!(binding:)
            bytes = binding[:check_contract]
            unless bytes.is_a?(String) && Digest::SHA256.hexdigest(bytes) == binding[:check_contract_digest]
              raise Legion::Extensions::Developer::Helpers::VerificationBinding::Invalid, 'invalid_check_contract'
            end

            contract = Legion::Extensions::Exec::Helpers::StrictJson.new(bytes: bytes).call
            valid = contract.is_a?(Hash) && contract.keys.sort == %i[checks rspec_example_ids rubocop_paths schema_version] &&
                    contract[:schema_version] == 1 && contract[:checks] == %w[rspec rubocop] &&
                    %i[rspec_example_ids rubocop_paths].all? do |key|
                      rows = contract[key]
                      rows.is_a?(Array) && rows.any? && rows.all? { |row| row.is_a?(String) && !row.empty? } && rows.uniq == rows
                    end
            raise Legion::Extensions::Developer::Helpers::VerificationBinding::Invalid, 'invalid_check_contract' unless valid
          rescue Legion::Extensions::Exec::Helpers::StrictJson::Invalid, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :developer_check_contract)
            raise Legion::Extensions::Developer::Helpers::VerificationBinding::Invalid, 'invalid_check_contract'
          end

          def replace_entry!(document:, change:)
            unless change[:path].is_a?(String) && change[:content].is_a?(String)
              raise Legion::Extensions::Developer::Helpers::VerificationBinding::Invalid, 'invalid_changes'
            end

            entries = document[:entries]
            existing = entries.find { |entry| entry[:path] == change[:path] }
            entry = { path: change[:path], role: existing ? existing[:role] : 'source', mode: existing ? existing[:mode] : 0o644,
                      byte_length: change[:content].bytesize, sha256: Digest::SHA256.hexdigest(change[:content]), bytes: change[:content] }
            existing ? entries[entries.index(existing)] = entry : entries.push(entry)
          end
        end
      end
    end
  end
end
