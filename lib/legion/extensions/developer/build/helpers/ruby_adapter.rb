# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/codegen/helpers/proposal'

module Legion
  module Extensions
    module Developer
      module Build
        module Helpers
          module RubyAdapter
            include Legion::Extensions::Codegen::Helpers::Proposal
            extend self

            def inspect_project(assignment:, sources:, **)
              return { success: false, reason: :unsupported_project } unless valid_assignment?(assignment: assignment) && valid_sources?(sources: sources)

              ruby_sources = sources.select { |path, _| path.end_with?('.rb') }
              return { success: false, reason: :unsupported_project } if ruby_sources.empty?

              {
                success: true, adapter: 'ruby', file_tree: sources.keys.sort,
                docs: sources.select { |path, _| ::File.basename(path).match?(/\A(?:README|CHANGELOG)/i) },
                sources: sources, manifest: manifest(sources: sources)
              }
            end

            def context(assignment:, sources:, **)
              inspected = inspect_project(assignment: assignment, sources: sources)
              return inspected unless inspected[:success]

              inspected.slice(:success, :docs, :file_tree, :sources, :manifest)
            end

            def apply(assignment:, sources:, proposal:, **)
              return { success: false, reason: :unsupported_project } unless valid_assignment?(assignment: assignment) && valid_sources?(sources: sources)
              unless proposal.is_a?(Hash) && proposal[:format] == 'whole_file' && proposal[:edits].is_a?(Array)
                return { success: false,
                         reason:  :invalid_proposal }
              end

              ruby_sources = sources.select { |path, _| path.end_with?('.rb') }
              result = apply_proposal(sources: ruby_sources, edits: proposal[:edits])
              return result unless result[:success]

              revised = sources.merge(result[:sources])
              affected = proposal[:edits].map { |edit| edit[:path] }.sort
              { success: true, sources: revised.freeze, manifest: manifest(sources: revised), diff: proposal[:edits], affected_paths: affected }
            end

            def valid_assignment?(assignment:, **)
              assignment.is_a?(Hash) && assignment[:construction_policy].is_a?(String)
            end

            def valid_sources?(sources:, **)
              sources.is_a?(Hash) && sources.any? && sources.all? do |path, bytes|
                path.is_a?(String) && path.match?(%r{\A(?:[\w.-]+/)*[\w.-]+\z}) && bytes.is_a?(String) && bytes.valid_encoding?
              end
            end

            def manifest(sources:, **)
              sources.sort.to_h do |path, bytes|
                [path, { byte_length: bytes.bytesize, sha256: Digest::SHA256.hexdigest(bytes) }]
              end
            end
          end
        end
      end
    end
  end
end
