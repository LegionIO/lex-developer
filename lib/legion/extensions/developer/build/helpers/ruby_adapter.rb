# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/codegen/helpers/method_body_editor'
require 'legion/extensions/codegen/helpers/proposal'
require 'legion/extensions/codegen/helpers/statement_editor'

module Legion
  module Extensions
    module Developer
      module Build
        module Helpers
          module RubyAdapter
            include Legion::Extensions::Codegen::Helpers::MethodBodyEditor
            include Legion::Extensions::Codegen::Helpers::Proposal
            include Legion::Extensions::Codegen::Helpers::StatementEditor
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

            def context(assignment:, sources:, ordinary_context: nil, **)
              inspected = inspect_project(assignment: assignment, sources: sources)
              return inspected unless inspected[:success]

              ordinary = ordinary_context || omitted_context
              return ordinary unless ordinary[:success]

              {
                success:     true,
                context:     {
                  docs: inspected[:docs], file_tree: inspected[:file_tree], relevant_files: ordinary[:relevant_files]
                },
                consumption: ordinary[:consumption]
              }
            end

            def apply(assignment:, sources:, proposal:, **)
              return { success: false, reason: :unsupported_project } unless valid_assignment?(assignment: assignment) && valid_sources?(sources: sources)
              unless valid_proposal?(proposal: proposal)
                return { success: false,
                         reason:  :invalid_proposal }
              end

              result = apply_format(sources: sources, proposal: proposal)
              return result unless result[:success]

              affected = proposal[:edits].map { |edit| edit[:path] }.sort
              { success: true, sources: result[:sources].freeze, manifest: manifest(sources: result[:sources]), diff: proposal[:edits],
affected_paths: affected }
            end

            def valid_proposal?(proposal:, **)
              proposal.is_a?(Hash) && proposal[:format].is_a?(String) && proposal[:edits].is_a?(Array) && proposal[:edits].any?
            end

            def apply_format(sources:, proposal:, **)
              case proposal[:format]
              when 'whole_file' then apply_whole_file(sources: sources, edits: proposal[:edits])
              when 'create' then apply_creates(sources: sources, edits: proposal[:edits])
              when 'remove' then apply_removals(sources: sources, edits: proposal[:edits])
              when 'method_body' then apply_method_bodies(sources: sources, edits: proposal[:edits])
              when 'statement' then apply_statements(sources: sources, edits: proposal[:edits])
              else { success: false, reason: :unsupported_edit }
              end
            end

            def apply_whole_file(sources:, edits:, **)
              ruby_sources = sources.select { |path, _| ruby_path?(path: path) }
              result = apply_proposal(sources: ruby_sources, edits: edits)
              result[:success] ? { success: true, sources: sources.merge(result[:sources]) } : result
            end

            def apply_creates(sources:, edits:, **)
              valid = edits.all? { |edit| ruby_path?(path: edit[:path]) && valid_text?(value: edit[:content]) && !sources.key?(edit[:path]) }
              return { success: false, reason: :invalid_proposal } unless valid

              { success: true, sources: sources.merge(edits.to_h { |edit| [edit[:path], edit[:content]] }) }
            end

            def apply_removals(sources:, edits:, **)
              return { success: false, reason: :invalid_proposal } unless edits.all? { |edit| sources[edit[:path]] == edit[:before] }

              { success: true, sources: sources.except(*edits.map { |edit| edit[:path] }) }
            end

            def apply_method_bodies(sources:, edits:, **)
              apply_editor_edits(sources: sources, edits: edits) do |working, edit|
                edit_method_body(sources: working, path: edit[:path], source_sha256: edit[:source_sha256], method_body: edit[:method_body], edit: edit[:edit])
              end
            end

            def apply_statements(sources:, edits:, **)
              apply_editor_edits(sources: sources, edits: edits) do |working, edit|
                edit_statement(sources: working, region: edit[:region], statement_id: edit[:statement_id], operation: edit[:operation], code: edit[:code])
              end
            end

            def apply_editor_edits(sources:, edits:, **)
              working = sources
              edits.each do |edit|
                outcome = yield(working, edit)
                return outcome unless outcome[:success]

                applied = apply_proposal(sources: working.select { |path, _| ruby_path?(path: path) }, edits: [outcome[:edit]])
                return applied unless applied[:success]

                working = working.merge(applied[:sources])
              end
              { success: true, sources: working }
            end

            def valid_assignment?(assignment:, **)
              assignment.is_a?(Hash) && assignment[:construction_policy].is_a?(String)
            end

            def valid_sources?(sources:, **)
              sources.is_a?(Hash) && sources.any? && sources.all? do |path, bytes|
                path.is_a?(String) && path.match?(%r{\A(?:[\w.-]+/)*[\w.-]+\z}) && bytes.is_a?(String) && bytes.valid_encoding?
              end
            end

            def ruby_path?(path:, **)
              path.is_a?(String) && path.match?(%r{\A(?:[\w.-]+/)*[\w.-]+\.rb\z})
            end

            def valid_text?(value:, **)
              value.is_a?(String) && value.valid_encoding?
            end

            def manifest(sources:, **)
              sources.sort.to_h do |path, bytes|
                [path, { byte_length: bytes.bytesize, sha256: Digest::SHA256.hexdigest(bytes) }]
              end
            end

            def omitted_context(**)
              { success: true, relevant_files: [], consumption: { state: :omitted, reason: :context_not_supplied } }
            end
          end
        end
      end
    end
  end
end
