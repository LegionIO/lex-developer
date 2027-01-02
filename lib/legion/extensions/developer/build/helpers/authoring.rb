# frozen_string_literal: true

require 'digest/sha2'

module Legion
  module Extensions
    module Developer
      module Build
        module Helpers
          module Authoring
            include Legion::Extensions::Helpers::Lex
            extend self

            def generate(work_item:, context:, policy:, consumption: nil, **)
              offered = Legion::Extensions::Developer::Helpers::PromptBuilder.construction_prompt_document(
                work_item: work_item, context: context, legal_edits: policy.fetch(:legal_edits), strategy: policy.fetch(:strategy)
              )
              return offered unless offered[:success]

              # Published 0.16.41's stateful helper cannot forward this native request; public chat is required.
              # rubocop:disable-next Legion/HelperMigration/DirectLlm
              response = Legion::LLM.chat(message: offered[:prompt],
                                          tools: policy[:tools],
                                          intent: policy.fetch(:intent, { capability: :moderate }),
                                          agent: { id: 'developer-construction', name: 'Developer Construction', type: :autonomous,
                                                   goal: work_item[:title] || 'construct artifact' },
                                          tracing: policy.fetch(:tracing, {}), thinking: policy.fetch(:thinking, {}))
              {
                success: true, content: response.message[:content], model: response.routing[:model], provider: response.routing[:provider],
                offered_prompt: offered[:offered], consumed_context: effective_context_consumption(
                  audit: response.audit, request_id: response.request_id, offered: offered, source: consumption
                )
              }
            end

            def effective_context_consumption(audit:, request_id:, offered:, source:, **)
              baseline = source || { state: :omitted, reason: :context_not_supplied }
              return baseline if offered[:offered][:ranges].empty?
              return unknown_consumption(baseline: baseline, offered: offered, reason: :effective_input_unavailable) unless audit.is_a?(Hash)

              attempt = Array(audit[:effective_input]).last
              return unknown_consumption(baseline: baseline, offered: offered, reason: :effective_input_unavailable) unless attempt.is_a?(Hash)

              case attempt[:outcome].to_s
              when 'cache_replay'
                baseline.merge(state: :replayed, reason: :cache_replay, offered: offered[:offered],
                               effective_input: attempt.slice(:request_id, :execution_id, :attempt, :tool_round, :outcome))
              when 'unsubmitted'
                baseline.merge(state: :omitted, reason: :unsubmitted, offered: offered[:offered],
                               effective_input: attempt.slice(:request_id, :execution_id, :attempt, :tool_round, :outcome))
              when 'callable_completed'
                matched = match_effective_input(attempt: attempt, offered: offered)
                if matched
                  baseline.merge(state: :unknown, reason: :submission_conformance_unavailable, request_id: request_id,
                                 offered: offered[:offered], effective_input: matched,
                                 transport_submission: attempt[:transport_submission], provider_consumption: attempt[:provider_consumption])
                else
                  unknown_consumption(baseline: baseline, offered: offered, reason: :offered_context_not_located)
                end
              else
                unknown_consumption(baseline: baseline, offered: offered, reason: :effective_input_unknown)
              end
            end

            def match_effective_input(attempt:, offered:, **)
              material = attempt[:material]
              fields = attempt[:text_fields]
              return unless material.is_a?(Hash) && fields.is_a?(Array)

              fields.each do |field|
                matched = match_effective_field(attempt: attempt, material: material, field: field, offered: offered)
                return matched if matched
              end
              nil
            end

            def match_effective_field(attempt:, material:, field:, offered:, **)
              return unless field.is_a?(Hash) && field[:path].is_a?(Array)

              text = value_at_path(value: material, path: field[:path])
              return unless valid_effective_field?(field: field, text: text)

              prompt_offset = text.b.index(offered[:prompt].b)
              return unless prompt_offset

              ranges = final_ranges(text: text, prompt_offset: prompt_offset, offered: offered)
              return unless ranges

              attempt.slice(:request_id, :execution_id, :attempt, :tool_round, :outcome).merge(
                field: field.slice(:path, :bytes, :sha256, :encoding), prompt_offset: prompt_offset, ranges: ranges
              )
            end

            def valid_effective_field?(field:, text:, **)
              text.is_a?(String) && text.valid_encoding? && text.encoding == Encoding::UTF_8 &&
                field[:encoding] == text.encoding.name && field[:bytes] == text.bytesize &&
                field[:sha256] == Digest::SHA256.hexdigest(text)
            end

            def final_ranges(text:, prompt_offset:, offered:, **)
              ranges = offered[:offered][:ranges].map do |range|
                bytes = text.byteslice(prompt_offset + range[:start], range[:length])
                next unless bytes && bytes.bytesize == range[:length] && Digest::SHA256.hexdigest(bytes) == range[:sha256]

                range.merge(final_start: prompt_offset + range[:start])
              end
              ranges if ranges.size == offered[:offered][:ranges].size && ranges.all?
            end

            def value_at_path(value:, path:, **)
              path.reduce(value) do |current, segment|
                break nil unless (current.is_a?(Hash) && current.key?(segment)) || (current.is_a?(Array) && segment.is_a?(Integer))

                current[segment]
              end
            end

            def unknown_consumption(baseline:, offered:, reason:, **)
              baseline.merge(state: :unknown, reason: reason, offered: offered[:offered])
            end
          end
        end
      end
    end
  end
end
