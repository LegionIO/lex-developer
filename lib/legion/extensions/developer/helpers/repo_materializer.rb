# frozen_string_literal: true

module Legion
  module Extensions
    module Developer
      module Helpers
        module RepoMaterializer
          include Legion::Extensions::Helpers::Lex
          extend self

          WORKTREE_CACHE_PREFIX = 'fleet:worktree:'
          DEFAULT_TTL = 86_400

          # Historical scalar callers remain accepted. An actual materialization
          # additionally needs the existing native work-item destination/custody.
          def materialize(owner:, name:, default_branch:, source_ref:, work_item_id:, work_item: nil, credential_provider: nil, **)
            unless work_item.is_a?(Hash) && work_item.dig(:repo, :owner) == owner && work_item.dig(:repo, :name) == name &&
                   (work_item[:task_id] || work_item[:work_item_id]) == work_item_id
              log.warn 'Developer materialization requires the native work-item context'
              return { success: false, reason: :materialization_context_required }
            end

            repository = Legion::Extensions::Developer::Helpers::Implementation.repository_identity(work_item: work_item)
            return repository unless repository[:success]

            native = work_item.merge(task_id: work_item_id, branch: work_item[:branch] || branch_name(repo_name: name, source_ref: source_ref))
            result = Legion::Extensions::Exec::Helpers::RepoMaterializer.materialize(work_item: native, credential_provider: credential_provider)
            unless result.is_a?(Hash) && result[:success] == true && result[:workspace_path].is_a?(String) && result[:branch].is_a?(String)
              log.warn 'Developer native materialization did not return a verified workspace'
              return result if result.is_a?(Hash) && result[:success] == false

              return { success: false, reason: :materialization_unverified }
            end

            cache_set("#{WORKTREE_CACHE_PREFIX}#{work_item_id}", result[:branch], ttl: DEFAULT_TTL)
            log.info 'Developer native materialization completed'
            result.merge(worktree_path: result[:workspace_path], default_branch: default_branch, work_item_id: work_item_id)
          end

          # These existing shared fleet keys are read by the other job owners.
          def cache_namespace = ''

          def repo_cache_path(owner:, name:, **)
            base = Legion::Settings[:fleet]&.dig(:workspace, :repo_base) || File.join(Dir.home, '.legionio', 'fleet', 'repos')
            File.join(base, owner, name)
          end

          def branch_name(repo_name:, source_ref:, **)
            issue_num = source_ref.to_s.scan(/\d+/).last || 'unknown'
            sanitized = repo_name.to_s.gsub(/[^a-zA-Z0-9_-]/, '-')
            "fleet/fix-#{sanitized}-#{issue_num}"
          end
        end
      end
    end
  end
end
