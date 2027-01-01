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
            return { success: false, reason: :unsupported_format } unless format == 'whole_file' && proposal[:format] == format
            return { success: false, reason: :invalid_proposal } unless proposal[:edits].is_a?(Array) && proposal[:edits].any?

            paths = proposal[:edits].map do |edit|
              return { success: false, reason: :invalid_proposal } unless edit.is_a?(Hash) && edit.keys.sort == %i[after before path] &&
                                                                          edit.values.all? { |value| value.is_a?(String) && value.valid_encoding? }

              edit[:path]
            end
            return { success: false, reason: :duplicate_path } unless paths.uniq.size == paths.size

            { success: true, proposal: proposal }
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :parse_construction_proposal)
            { success: false, reason: :invalid_proposal }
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
