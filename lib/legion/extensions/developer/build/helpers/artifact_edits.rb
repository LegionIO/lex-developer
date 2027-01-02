# frozen_string_literal: true

module Legion
  module Extensions
    module Developer
      module Build
        module Helpers
          module ArtifactEdits
            include Legion::Extensions::Helpers::Lex
            include Legion::Extensions::Developer::Helpers::ProjectSchema
            extend self

            def validate(original:, result:, permitted:, **)
              reject!(reason: :invalid_proposal) unless result.is_a?(Hash) && result[:sources].is_a?(Hash) && permitted.is_a?(Array)
              sources = result[:sources]
              changed = (original.keys | sources.keys).reject { |path| original[path] == sources[path] }.sort
              required = permitted.reject { |item| item[:action] == 'unchanged' }.map { |item| item[:path] }.sort
              reject!(reason: :unintended_edits) unless changed.any? && changed == required && changed == result[:affected_paths].sort
              permitted.each { |edit| reject!(reason: :unintended_edits) unless valid_edit?(edit: edit, original: original, sources: sources) }
              true
            end

            def valid_edit?(edit:, original:, sources:, **)
              path = edit[:path]
              before = original[path]
              after = sources[path]
              return !original.key?(path) && edit[:expected_absence] == true && after.is_a?(String) if edit[:action] == 'create'
              return false unless before.is_a?(String) && Digest::SHA256.hexdigest(before) == edit[:prior_digest]

              case edit[:action]
              when 'remove' then !sources.key?(path)
              when 'replace', 'body', 'statement' then after.is_a?(String) && before != after
              when 'unchanged' then before == after
              end
            end
          end
        end
      end
    end
  end
end
