# frozen_string_literal: true

require 'digest'
require 'faraday'
require 'legion/extensions/exec'
require 'legion/extensions/github/client'
require 'legion/extensions/developer/helpers/verification_binding'

module Legion
  module Extensions
    module Developer
      module Helpers
        module Implementation
          include Legion::Extensions::Helpers::Lex
          include Legion::Logging::Helper
          extend self

          def implement(results: nil, work_item: nil, args: nil, **)
            results = json_load(results) if results.is_a?(String)
            work_item ||= results&.dig(:work_item) || args&.dig(:work_item)
            raise ArgumentError, "work_item is nil in #{__method__}" if work_item.nil?

            log.info 'Developer implementation started'
            started_at = Time.now.utc.iso8601
            context = prepare_implementation(work_item: work_item)
            return context.merge(work_item: work_item) unless context[:success]

            changes = generate_changes(work_item: work_item, attempt: work_item[:pipeline][:attempt].to_i)
            file_paths = Legion::Extensions::Developer::Helpers::ChangeParser.file_paths_only(changes: changes)
            pr_result = apply_implementation(work_item: work_item, context: context, changes: changes, file_paths: file_paths)
            implementation_result(work_item: work_item, context: context, changes: changes, file_paths: file_paths,
                                  outcome: pr_result, started_at: started_at)
          rescue Legion::Extensions::Developer::Helpers::VerificationBinding::Invalid => e
            handle_exception(e, level: :warn, operation: :developer_verification_binding)
            { success: false, error: e.message.to_sym, work_item: work_item }
          end

          def incorporate_feedback(results: nil, work_item: nil, args: nil, **)
            results = json_load(results) if results.is_a?(String)
            work_item ||= results&.dig(:work_item) || args&.dig(:work_item)
            raise ArgumentError, "work_item is nil in #{__method__}" if work_item.nil?

            max = work_item.dig(:config, :implementation, :max_iterations) ||
                  Legion::Settings.dig(:fleet, :implementation, :max_iterations) || 5

            current_attempt = work_item[:pipeline][:attempt] || 0
            escalating = current_attempt >= max - 1
            log.info "[fleet:developer] action=incorporate_feedback_start work_item_id=#{work_item[:work_item_id]} " \
                     "attempt=#{current_attempt} escalating=#{escalating}"

            if escalating
              return {
                success:   true,
                work_item: work_item.merge(pipeline: work_item[:pipeline].merge(stage: 'escalated')),
                escalate:  true
              }
            end

            feedback_history = Array(work_item.dig(:pipeline, :feedback_history))
            summarize_after = work_item.dig(:config, :feedback, :summarize_after) || 2

            if Legion::Extensions::Developer::Helpers::FeedbackSummarizer.needs_summarization?(
              feedback_history: feedback_history, threshold: summarize_after
            )
              feedback_history = Legion::Extensions::Developer::Helpers::FeedbackSummarizer.summarize(feedback_history: feedback_history)
            end

            new_attempt = current_attempt + 1

            work_item = work_item.merge(
              pipeline: work_item[:pipeline].merge(
                attempt:          new_attempt,
                feedback_history: feedback_history
              )
            )

            log.info "[fleet:developer] action=incorporate_feedback_complete work_item_id=#{work_item[:work_item_id]} " \
                     "new_attempt=#{new_attempt}"
            implement(work_item: work_item)
          end

          def prepare_implementation(work_item:, **)
            if %w[implementation_uncertain implementation_partial].include?(work_item.dig(:pipeline, :stage))
              return { success: false, error: :implementation_reconciliation_required }
            end
            return { success: false, error: :exec_disabled } if Legion::Extensions::Exec.settings[:enabled] == false

            if work_item.key?(:verification_binding)
              binding = Legion::Extensions::Developer::Helpers::VerificationBinding.new(binding: work_item[:verification_binding])
            end
            repository = repository_identity(work_item: work_item)
            return repository unless repository[:success]

            client = Legion::Extensions::Github::Client.new
            endpoint = client.opts[:api_url]
            unless endpoint.is_a?(String) && endpoint.match?(%r{\Ahttps://api\.github\.com(?::443)?/?\z}i)
              return { success: false, error: :unsupported_github_client }
            end

            materialization = work_item[:pipeline][:branch_name] ? reuse_worktree(work_item: work_item) : materialize(work_item: work_item)
            unless materialization[:success]
              log.error "[fleet:developer] action=materialization_failed work_item_id=#{work_item[:work_item_id]} reason=#{materialization[:reason]}"
              return { success: false, error: :materialization_failed, message: materialization[:reason].to_s }
            end

            context = implementation_context(work_item: work_item, materialization: materialization, binding: binding, repository: repository)
            context[:success] ? context.merge(github_client: client) : context
          end

          def implementation_result(work_item:, context:, changes:, file_paths:, outcome:, started_at:, **)
            work_item = work_item.merge(verification_binding: outcome[:verification_binding]) if outcome[:verification_binding]
            work_item = work_item.merge(base_ref: context[:base_ref]) if context[:binding]
            unless outcome[:success]
              stage = outcome[:uncertain] ? 'implementation_uncertain' : 'implementation_partial'
              work_item = work_item.merge(pipeline: work_item[:pipeline].merge(stage: stage))
              return outcome.except(:verification_binding).merge(work_item: work_item)
            end

            work_item = work_item.merge(pipeline: work_item[:pipeline].merge(
              stage: 'implemented', changes: file_paths, branch_name: context[:branch], pr_number: outcome[:number],
              trace: work_item[:pipeline][:trace] + [build_trace_entry(started_at: started_at)]
            ))
            log.info "[fleet:developer] action=implement_complete work_item_id=#{work_item[:work_item_id]} stage=implemented"
            { success: true, work_item: work_item, changes: changes }
          end

          def generate_changes(work_item:, attempt:, **)
            context = load_context(work_item: work_item)
            prompt = if attempt.positive?
                       Legion::Extensions::Developer::Helpers::PromptBuilder.build_feedback_prompt(work_item: work_item, context: context)
                     else
                       Legion::Extensions::Developer::Helpers::PromptBuilder.build_implementation_prompt(work_item: work_item, context: context)
                     end
            log.info "[fleet:developer] action=llm_call_start work_item_id=#{work_item[:work_item_id]}"
            response = call_llm(work_item: work_item, prompt: prompt)
            changes = Legion::Extensions::Developer::Helpers::ChangeParser.parse(content: response[:content])
            log.info "[fleet:developer] action=changes_parsed work_item_id=#{work_item[:work_item_id]} file_count=#{changes.size}"
            changes
          end

          def apply_implementation(work_item:, context:, changes:, file_paths:, **)
            Legion::Extensions::Developer::Helpers::VerificationBinding.validate_changes!(changes: changes)
            worktree_path = context[:workspace_path]
            log.debug "Developer applying verified changes count=#{changes.size}"
            unchanged = current_checkout(context: context, head: context[:head])
            return unchanged unless unchanged[:success]

            context[:binding]&.verify_material!(workspace_path: worktree_path)
            context[:binding]&.derive!(changes: changes)
            written = write_changes(changes: changes, worktree_path: worktree_path, binding: context[:binding])
            return written unless written[:success]

            context[:binding]&.verify_material!(workspace_path: worktree_path, candidate: true)
            added = Legion::Extensions::Exec::Runners::Git.add(path: worktree_path, files: file_paths)
            return git_failure(operation: :add, result: added) unless git_succeeded?(result: added)

            committed = Legion::Extensions::Exec::Runners::Git.commit(path: worktree_path, message: "fleet: #{work_item[:title]}")
            return git_failure(operation: :commit, result: committed) unless git_succeeded?(result: committed)

            publication = publish_implementation(work_item: work_item, context: context, file_paths: file_paths, changes: changes)
            if publication[:success]
              log.info "[fleet:developer] action=publication_observed work_item_id=#{work_item[:work_item_id]} pr_number=#{publication[:number]}"
            end
            publication
          rescue Legion::Extensions::Developer::Helpers::VerificationBinding::Invalid => e
            handle_exception(e, level: :warn, operation: :developer_implementation_material)
            { success: false, error: e.message.to_sym }
          end

          def git_succeeded?(result:, **)
            result.is_a?(Hash) && result[:success] == true && result[:exit_code].is_a?(Integer) && result[:exit_code].zero? && result[:truncated] == false
          end

          def git_failure(operation:, result:, **)
            uncertain = operation == :push || !result.is_a?(Hash) || !result[:exit_code].is_a?(Integer) || result[:truncated] != false
            uncertain ||= result[:success] != result[:exit_code].zero? if result.is_a?(Hash) && result[:exit_code].is_a?(Integer)
            log.warn "Developer Git operation held operation=#{operation} uncertain=#{uncertain}"
            { success: false, error: uncertain ? :implementation_uncertain : :git_operation_failed, operation: operation,
              exit_code: result.is_a?(Hash) ? result[:exit_code] : nil, uncertain: uncertain }
          end

          def publish_implementation(work_item:, context:, file_paths:, changes:, **)
            current = current_checkout(context: context)
            return current unless current[:success]
            return { success: false, error: :commit_unverified } unless current[:head] != context[:head] && current[:base_ancestor]
            return { success: false, error: :committed_material_mismatch } unless committed_material?(context: context, head: current[:head], changes: changes)

            expected = context[:binding]&.result(implementation_ref: current[:head])
            remote = Legion::Extensions::Exec::Helpers::CheckoutIdentity.push_remote(
              workspace_path: context[:workspace_path], expected_head: current[:head], destinations: context[:destinations], remote: context[:remote],
              path_case_sensitive: false
            )
            return remote.merge(verification_binding: expected) unless remote[:success]

            pushed = Legion::Extensions::Exec::Runners::Git.push(path: context[:workspace_path], remote: remote[:remote], branch: context[:branch])
            return git_failure(operation: :push, result: pushed).merge(verification_binding: expected) unless git_succeeded?(result: pushed)

            published = pull_request_result(work_item: work_item, branch: context[:branch], file_paths: file_paths, head: current[:head],
                                            client: context[:github_client])
            published.merge(verification_binding: expected)
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :developer_publication)
            { success: false, error: :publication_uncertain, uncertain: true, verification_binding: expected }
          end

          def pull_request_result(work_item:, branch:, file_paths:, head:, client:, **)
            existing = work_item.dig(:pipeline, :pr_number)
            return observed_pull_request(work_item: work_item, number: existing, head: head, client: client) if existing.is_a?(Integer) && existing.positive?

            response = create_pull_request(work_item: work_item, branch: branch, file_paths: file_paths, client: client)
            body = response[:result] if response.is_a?(Hash)
            if body.is_a?(Hash)
              body = body.transform_keys(&:to_sym)
              number = body[:number]
              head_body = body[:head]
              actual_head = head_body.transform_keys(&:to_sym)[:sha] if head_body.is_a?(Hash)
              return { success: true, number: number } if number.is_a?(Integer) && number.positive? && actual_head == head
            end

            { success: false, error: :publication_uncertain, operation: :create_pull_request, uncertain: true }
          rescue Faraday::Error => e
            handle_exception(e, level: :warn, operation: :developer_pull_request)
            { success: false, error: :publication_uncertain, operation: :create_pull_request, uncertain: true }
          end

          def observed_pull_request(work_item:, number:, head:, client:, **)
            evidence = client.pull_request_evidence(
              owner: work_item.dig(:repo, :owner), repo: work_item.dig(:repo, :name), pull_number: number, expected_head_sha: head
            )
            target = evidence[:target]
            if evidence[:success] == true && evidence[:complete] == true && evidence[:head_sha] == head && evidence[:state] == 'OPEN' &&
               target.is_a?(Hash) && target[:ref] == (work_item.dig(:repo, :default_branch) || 'main')
              return { success: true, number: number }
            end

            { success: false, error: :publication_uncertain, operation: :observe_pull_request, uncertain: true }
          end

          def implementation_context(work_item:, materialization:, binding:, repository:, **)
            path = materialization[:workspace_path]
            base = work_item[:base_ref]
            unless base.is_a?(String) && base.match?(/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/)
              base = binding ? binding.baseline[:implementation_ref] : base || 'HEAD'
            end
            identity = Legion::Extensions::Exec::Helpers::CheckoutIdentity.capture(workspace_path: path, base: base,
                                                                                   expected_head: binding&.baseline&.fetch(:implementation_ref))
            return identity unless identity[:success]
            return { success: false, error: :unsupported_publication_identity } unless identity[:head].length == 40
            unless identity[:clean] && identity[:base_ancestor] && identity[:branch] == materialization[:branch] && !identity[:branch].empty?
              return { success: false, error: :workspace_changed }
            end

            binding&.verify_material!(workspace_path: path)
            destinations = [repository.merge(transport: 'https', port: 443, ssh_user: nil),
                            repository.merge(transport: 'ssh', port: 22, ssh_user: 'git')]
            remote = Legion::Extensions::Exec::Helpers::CheckoutIdentity.push_remote(
              workspace_path: path, expected_head: identity[:head], destinations: destinations, path_case_sensitive: false
            )
            return remote unless remote[:success]

            identity.merge(binding: binding, destinations: destinations, remote: remote[:remote], base_ref: identity[:base_commit])
          end

          def current_checkout(context:, head: nil, **)
            observed = Legion::Extensions::Exec::Helpers::CheckoutIdentity.capture(workspace_path: context[:workspace_path], base: context[:base_ref],
                                                                                   expected_head: head)
            return observed unless observed[:success]
            return { success: false, error: :workspace_changed } unless observed[:clean] && observed.values_at(:workspace_path, :git_dir,
                                                                                                               :branch) == context.values_at(:workspace_path,
                                                                                                                                             :git_dir, :branch)

            observed
          end

          def committed_material?(context:, head:, changes:, **)
            entries = if context[:binding]
                        context[:binding].candidate[:manifest][:entries]
                      else
                        changes.map do |change|
                          { path: change[:path], bytes: change[:content], byte_length: change[:content].bytesize, sha256: Digest::SHA256.hexdigest(change[:content]) }
                        end
                      end
            entries.all? do |entry|
              result = Legion::Extensions::Exec::Runners::Git.show(path: context[:workspace_path], ref: "#{head}:#{entry[:path]}")
              git_succeeded?(result: result) && result[:stdout].is_a?(String) && result[:stdout].bytesize == entry[:byte_length] &&
                Digest::SHA256.hexdigest(result[:stdout]) == entry[:sha256]
            end
          end

          def repository_identity(work_item:, **)
            identity = Legion::Extensions::Exec::Helpers::CheckoutIdentity.repository_identity(url: work_item[:repo_url], path_case_sensitive: false)
            expected = [work_item.dig(:repo, :owner), work_item.dig(:repo, :name)]
            unless identity[:success] && expected.all? { |part| part.is_a?(String) && part.match?(/\A[\w.-]+\z/) } &&
                   identity[:repository_path].downcase(:fold) == expected.join('/').downcase(:fold)
              return { success: false, error: :repository_identity_unavailable }
            end
            return { success: false, error: :unsupported_github_source } unless public_github_source?(identity: identity, url: work_item[:repo_url])

            identity
          end

          # These existing runner calls use the native client's public endpoint.
          # Repository payloads cannot select a credential-bearing API endpoint.
          def public_github_source?(identity:, url:, **)
            return false unless identity[:host] == 'github.com'

            if identity[:transport] == 'https'
              identity[:port] == 443 && !url.include?('@')
            else
              identity[:transport] == 'ssh' && identity[:port] == 22 && identity[:ssh_user] == 'git'
            end
          end

          def materialize(work_item:, **)
            credential = Legion::Settings.dig(:fleet, :github, :token)
            return { success: false, reason: :invalid_credential_provider } if credential.is_a?(String)

            native = work_item.merge(task_id: work_item[:task_id] || work_item[:work_item_id],
                                     branch:  work_item[:branch] || work_item.dig(:pipeline, :branch_name))
            Legion::Extensions::Exec::Helpers::RepoMaterializer.materialize(work_item: native, credential_provider: credential)
          end

          # Planner's existing context and worktree keys are shared fleet keys.
          def cache_namespace = ''

          def reuse_worktree(work_item:, **)
            {
              success:        true,
              branch:         work_item[:pipeline][:branch_name],
              workspace_path: Legion::Extensions::Exec::Helpers::Worktree.worktree_path(work_item[:task_id] || work_item[:work_item_id])
            }
          end

          def write_changes(changes:, worktree_path:, binding: nil, **)
            return { success: false, error: :no_changes } unless changes.is_a?(Array) && changes.any?

            changes.each do |change|
              expected = binding ? binding.expected_sha256(path: change[:path]) : original_sha256(workspace_path: worktree_path, path: change[:path])
              result = Legion::Extensions::Exec::Helpers::VerifiedWrite.write(workspace_path: worktree_path, path: change[:path], content: change[:content],
                                                                              expected_sha256: expected)
              unless result.is_a?(Hash) && result[:success] == true && result[:path] == change[:path] && result[:byte_length] == change[:content].bytesize &&
                     result[:sha256] == Digest::SHA256.hexdigest(change[:content])
                return { success: false, error: :write_unverified, operation: :write, reason: result.is_a?(Hash) ? result[:error] : :invalid_receipt,
                         uncertain: !result.is_a?(Hash) || result[:changed] != false }
              end
            end
            { success: true }
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: :developer_write_changes)
            { success: false, error: :write_unverified, operation: :write, uncertain: true }
          end

          def original_sha256(workspace_path:, path:, **)
            target = File.join(workspace_path, path)
            return unless File.exist?(target) || File.symlink?(target)
            unless File.file?(target) && !File.symlink?(target) && File.realpath(target) == target && File.size(target) <= Legion::Extensions::Exec.settings[:isolation][:source_bytes]
              raise Legion::Extensions::Developer::Helpers::VerificationBinding::Invalid, 'unsafe_source'
            end

            Digest::SHA256.hexdigest(File.binread(target, Legion::Extensions::Exec.settings[:isolation][:source_bytes] + 1))
          end

          def create_pull_request(work_item:, branch:, file_paths:, client:, **)
            owner = work_item.dig(:repo, :owner)
            repo_name = work_item.dig(:repo, :name)
            default_branch = work_item.dig(:repo, :default_branch) || 'main'

            client.create_pull_request(
              owner: owner,
              repo:  repo_name,
              base:  default_branch,
              head:  branch,
              title: "fleet: #{work_item[:title]}",
              body:  build_pr_body(work_item, file_paths),
              draft: true
            )
          end

          def call_llm(work_item:, prompt:, **)
            attempt = work_item.dig(:pipeline, :attempt) || 0
            scaled_budget = Legion::Extensions::Developer::Helpers::PromptBuilder.thinking_budget(attempt: attempt)
            exclude = build_model_exclusions(work_item)

            response = Legion::LLM::Prompt.dispatch(
              prompt,
              tools:    [],
              exclude:  exclude,
              intent:   { capability: difficulty_to_capability(work_item) },
              agent:    { id: 'fleet:developer', name: 'Fleet Developer',
                       type: :autonomous, goal: work_item[:title] },
              tracing:  { trace_id:       work_item[:work_item_id],
                          correlation_id: work_item[:source_ref] },
              escalate: true,
              thinking: { budget_tokens: scaled_budget }
            )

            { content: response.message[:content], model: response.routing[:model],
              provider: response.routing[:provider] }
          end

          def build_model_exclusions(work_item)
            exclude = {}
            work_item[:pipeline][:trace].each do |t|
              next unless t[:model]

              (exclude[t[:provider]&.to_sym] ||= []) << t[:model]
            end
            exclude.transform_values(&:uniq)
          end

          def difficulty_to_capability(work_item)
            difficulty = work_item.dig(:config, :estimated_difficulty) || 0.5
            case difficulty
            when 0.0...0.3 then :basic
            when 0.3...0.6 then :moderate
            else :reasoning
            end
          end

          def build_trace_entry(started_at: Time.now.utc.iso8601, **)
            {
              stage:        'developer',
              node:         node_name,
              model:        nil,
              provider:     nil,
              started_at:   started_at,
              completed_at: Time.now.utc.iso8601,
              token_usage:  {}
            }
          end

          def build_pr_body(work_item, file_paths)
            plan = work_item.dig(:pipeline, :plan, :approach) || 'N/A'
            files_list = file_paths.map { |f| "- `#{f}`" }.join("\n")
            <<~BODY
              ## Fleet Pipeline -- Draft PR

              **Work Item**: #{work_item[:work_item_id]}
              **Source**: #{work_item[:source_ref]}

              ### Approach
              #{plan}

              ### Files Changed
              #{files_list}
            BODY
          end

          def node_name
            Legion::Settings[:node]&.dig(:name) || 'unknown'
          end

          def load_context(work_item:, **)
            context_ref = work_item.dig(:pipeline, :context_ref)
            return nil unless context_ref

            raw = cache_get(context_ref)
            return nil unless raw

            json_load(raw)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :load_context, work_item_id: work_item[:work_item_id])
            nil
          end
        end
      end
    end
  end
end
