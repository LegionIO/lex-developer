# frozen_string_literal: true

module Legion
  module Extensions
    module Developer
      module Helpers
        module ChangeParser
          include Legion::Extensions::Helpers::Lex
          extend self

          FILE_COMMENT_PATTERN = /\A#\s*file:\s*(.+)\z/
          CODE_BLOCK_PATTERN = /```\w*\n(.*?)```/m

          def parse(content:, **)
            return [] if content.nil? || content.strip.empty?

            blocks = content.scan(CODE_BLOCK_PATTERN).flatten
            blocks.filter_map { |block| extract_file_change(block) }
          end

          def file_paths_only(changes:, **)
            changes.map { |c| c[:path] }
          end

          def parse_proposal(content:, format:, **)
            proposal = json_load(content)
            return { success: false, reason: :invalid_proposal } unless proposal.is_a?(Hash) && proposal.keys.sort == %i[edits format]
            return { success: false, reason: :unsupported_format } unless supported_proposal_format?(format: format) && proposal[:format] == format
            return { success: false, reason: :invalid_proposal } unless proposal[:edits].is_a?(Array) && proposal[:edits].any?

            paths = proposal[:edits].map do |edit|
              return { success: false, reason: :invalid_proposal } unless valid_proposal_edit?(edit: edit, format: format)

              edit[:path]
            end
            return { success: false, reason: :duplicate_path } unless paths.uniq.size == paths.size

            { success: true, proposal: proposal }
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :parse_construction_proposal)
            { success: false, reason: :invalid_proposal }
          end

          def supported_proposal_format?(format:, **)
            %w[whole_file create remove method_body statement].include?(format)
          end

          def valid_proposal_edit?(edit:, format:, **)
            return false unless edit.is_a?(Hash) && valid_text?(value: edit[:path])

            fields = {
              'whole_file'  => %i[after before path],
              'create'      => %i[content path],
              'remove'      => %i[before path],
              'method_body' => %i[edit method_body path source_sha256],
              'statement'   => %i[code operation path region statement_id]
            }
            return false unless edit.keys.sort == fields.fetch(format).sort

            case format
            when 'whole_file' then %i[before after].all? { |key| valid_text?(value: edit[key]) }
            when 'create' then valid_text?(value: edit[:content])
            when 'remove' then valid_text?(value: edit[:before])
            when 'method_body' then edit[:source_sha256].is_a?(String) && edit[:method_body].is_a?(Hash) && edit[:edit].is_a?(Hash)
            when 'statement' then edit[:region].is_a?(Hash) && valid_text?(value: edit[:statement_id]) && valid_text?(value: edit[:operation]) &&
              valid_text?(value: edit[:code])
            end
          end

          def valid_text?(value:, **)
            value.is_a?(String) && value.valid_encoding?
          end

          def extract_file_change(block)
            lines = block.lines
            first_line = lines.first&.strip

            match = first_line&.match(FILE_COMMENT_PATTERN)
            return nil unless match

            path = match[1].strip
            content = lines.drop(1).join

            { path: path, content: content }
          end
        end
      end
    end
  end
end
