# frozen_string_literal: true

require 'digest/sha2'

module Legion
  module Extensions
    module Developer
      module Helpers
        module PromptBuilder
          include Legion::Extensions::Helpers::Lex
          extend self

          class ContextError < StandardError
            attr_reader :reason

            def initialize(reason)
              @reason = reason
              super(reason.to_s)
            end
          end

          def build_implementation_prompt(work_item:, context: nil, **)
            plan = work_item.dig(:pipeline, :plan) || {}
            repo = work_item[:repo] || {}

            <<~PROMPT
              You are a senior software developer implementing a code change.

              ## Task
              Title: #{work_item[:title]}
              Description: #{work_item[:description]}
              Repository: #{repo[:owner]}/#{repo[:name]}
              Language: #{repo[:language] || 'unknown'}

              ## Plan
              Approach: #{plan[:approach]}
              Test strategy: #{plan[:test_strategy]}

              ## Files to Modify
              #{format_files_to_modify(plan[:files_to_modify] || [])}

              #{format_context(context)}

              ## Instructions
              Implement the changes described above. For each file you modify or create,
              output the complete file content in a fenced code block with a `# file: path/to/file`
              comment as the first line inside the block.

              Example format:
              ```ruby
              # file: lib/example.rb
              # frozen_string_literal: true

              class Example
                # implementation here
              end
              ```
            PROMPT
          end

          def build_feedback_prompt(work_item:, context: nil, **)
            feedback = work_item.dig(:pipeline, :feedback_history) || []
            attempt = work_item.dig(:pipeline, :attempt) || 0

            <<~PROMPT
              You are a senior software developer revising a code change based on review feedback.

              ## Task
              Title: #{work_item[:title]}
              Description: #{work_item[:description]}

              ## Current Attempt
              This is attempt #{attempt} (previous attempts were rejected).

              ## Review Feedback
              #{format_feedback(feedback)}

              ## Plan
              #{format_plan(work_item.dig(:pipeline, :plan))}

              #{format_context(context)}

              ## Instructions
              Address ALL feedback issues listed above. Output complete file contents using the
              `# file: path/to/file` format inside fenced code blocks.
            PROMPT
          end

          def build_construction_prompt(work_item:, context:, legal_edits:, strategy:, **)
            document = construction_prompt_document(work_item: work_item, context: context, legal_edits: legal_edits, strategy: strategy)
            raise ContextError, document[:reason] unless document[:success]

            document[:prompt]
          end

          def construction_prompt_document(work_item:, context:, legal_edits:, strategy:, **)
            rendered = context_document(context: context)
            return rendered unless rendered[:success]

            prefix = <<~PROMPT
              Construct the requested application artifact from declared source bytes only.

              ## Task
              #{format_plan(work_item[:plan])}

              ## Declared Context
            PROMPT
            suffix = <<~PROMPT

              ## Allowed Edits
              #{legal_edits.map { |edit| "- #{edit[:path]}: #{edit[:action]}" }.join("\n")}

              ## Strategy
              #{json_dump(strategy)}

              Return one JSON object with exactly `format` and `edits`. Set `format` to `whole_file`.
              Each edit must contain exactly `path`, `before`, and `after`; `before` must be the complete declared prior file bytes.
            PROMPT
            prompt = prefix + rendered[:text] + suffix

            {
              success: true, prompt: prompt,
              offered: {
                sha256: Digest::SHA256.hexdigest(prompt), byte_length: prompt.bytesize,
                ranges: rendered[:ranges].map { |range| range.merge(start: range[:start] + prefix.bytesize) }
              }
            }
          end

          def thinking_budget(attempt:, **)
            budget = base_thinking_budget * (2**attempt)
            [budget, max_thinking_budget].min
          end

          def max_thinking_budget
            Legion::Settings[:fleet][:llm][:thinking_budget_max_tokens]
          end

          def base_thinking_budget
            Legion::Settings[:fleet][:llm][:thinking_budget_base_tokens]
          end

          def format_files_to_modify(files)
            return 'No specific files listed.' if files.empty?

            files.map { |f| "- #{f[:path]} (#{f[:action]}): #{f[:reason]}" }.join("\n")
          end

          def format_context(context)
            rendered = context_document(context: context)
            raise ContextError, rendered[:reason] unless rendered[:success]

            rendered[:text]
          end

          def context_document(context:, **)
            return { success: true, text: '', ranges: [] } if context.nil? || context == {}
            return { success: false, reason: :invalid_context } unless context.is_a?(Hash)

            parts = []
            parts << "## Repository Documentation\n#{context[:docs]}" if context[:docs]
            parts << "## File Tree\n#{Array(context[:file_tree]).join("\n")}" if context[:file_tree]
            baseline = parts.join("\n\n")
            return { success: true, text: baseline, ranges: [] } unless context.key?(:relevant_files)
            return { success: true, text: baseline, ranges: [] } if context[:relevant_files].nil?
            return { success: false, reason: :invalid_context } unless context[:relevant_files].is_a?(Array)
            return { success: true, text: baseline, ranges: [] } if context[:relevant_files].empty?

            relevant_files_document(baseline: baseline, files: context[:relevant_files])
          end

          def relevant_files_document(baseline:, files:, **)
            return { success: false, reason: :invalid_context } unless files.all? { |file| valid_relevant_file?(file: file) }

            paths = files.map { |file| file[:path] }
            return { success: false, reason: :invalid_context } unless paths.uniq.size == paths.size

            section = +'## Relevant Files'
            ranges = []
            files.each do |file|
              header = "\n\n### #{file[:path]}\n--- BEGIN SOURCE ---\n"
              section << header
              start = section.bytesize
              section << file[:source]
              ranges << { path: file[:path], sha256: file[:sha256], start: start, length: file[:source].bytesize }
              section << "\n--- END SOURCE ---"
            end
            separator = baseline.empty? ? '' : "\n\n"
            {
              success: true, text: baseline + separator + section,
              ranges: ranges.map { |range| range.merge(start: range[:start] + baseline.bytesize + separator.bytesize) }
            }
          end

          def valid_relevant_file?(file:, **)
            file.is_a?(Hash) && file.keys.sort == %i[path sha256 source] && valid_context_label?(value: file[:path]) &&
              file[:source].is_a?(String) && file[:source].valid_encoding? && file[:sha256].is_a?(String) &&
              file[:sha256].match?(/\A[0-9a-f]{64}\z/) && Digest::SHA256.hexdigest(file[:source]) == file[:sha256]
          end

          def valid_context_label?(value:, **)
            value.is_a?(String) && value.valid_encoding? && value.bytesize.between?(1, 255) && !value.include?("\0")
          end

          def format_feedback(feedback_history)
            return 'No prior feedback.' if feedback_history.empty?

            feedback_history.map.with_index do |entry, idx|
              issues_list = Array(entry[:issues])
              issues_text = issues_list.empty? ? '  (none listed)' : "  - #{issues_list.join("\n  - ")}"
              "### Round #{entry[:round] || idx}\nVerdict: #{entry[:verdict]}\nIssues:\n#{issues_text}"
            end.join("\n\n")
          end

          def format_plan(plan)
            return '' if plan.nil?

            "Approach: #{plan[:approach]}\nTest strategy: #{plan[:test_strategy]}"
          end
        end
      end
    end
  end
end
