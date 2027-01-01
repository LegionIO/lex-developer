# frozen_string_literal: true

module Legion
  module Extensions
    module Developer
      module Build
        module Helpers
          module Authoring
            include Legion::Extensions::Helpers::Lex
            extend self

            def generate(work_item:, context:, policy:, **)
              prompt = Legion::Extensions::Developer::Helpers::PromptBuilder.build_construction_prompt(
                work_item: work_item, context: context, legal_edits: policy.fetch(:legal_edits), strategy: policy.fetch(:strategy)
              )
              response = Legion::LLM::Prompt.dispatch(
                prompt,
                tools: [],
                intent: policy.fetch(:intent, { capability: :moderate }),
                agent: { id: 'developer-construction', name: 'Developer Construction', type: :autonomous, goal: work_item[:title] || 'construct artifact' },
                tracing: policy.fetch(:tracing, {}), thinking: policy.fetch(:thinking, {})
              )
              { success: true, content: response.message[:content], model: response.routing[:model], provider: response.routing[:provider] }
            end
          end
        end
      end
    end
  end
end
