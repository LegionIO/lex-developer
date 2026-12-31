# frozen_string_literal: true

require 'digest'

module Legion
  module Extensions
    module Developer
      module Helpers
        module Shipping
          include Legion::Extensions::Helpers::Lex
          extend self

          RESUME_ROUTING_KEY = 'lex.developer.runners.ship.finalize'
          RESUME_EXCHANGE = 'lex.developer'

          def finalize(results: nil, work_item: nil, args: nil, **)
            results = json_load(results) if results.is_a?(String)
            work_item ||= results&.dig(:work_item) || args&.dig(:work_item)
            raise ArgumentError, "work_item is nil in #{__method__}" if work_item.nil?

            log.info 'Developer shipping started'
            return { success: false, error: :shipping_reconciliation_required, work_item: work_item } if work_item.dig(:pipeline,
                                                                                                                       :stage) == 'shipping_uncertain'

            Legion::Extensions::Exec::Helpers::Worktree.worktree_path(work_item[:task_id] || work_item[:work_item_id])
            log.debug 'Developer native workspace identifier validated before shipping effects'
            started_at = Time.now.utc.iso8601

            gate = consent_gate(work_item)
            return gate if gate

            publication = finalize_pr_actions(work_item)
            return shipping_failure(work_item: work_item, outcome: publication) unless publication[:success]

            audit = write_audit(work_item)
            return shipping_failure(work_item: work_item, outcome: audit) unless audit[:success]

            cleanup = cleanup_caches(work_item)
            return shipping_failure(work_item: work_item, outcome: cleanup) unless cleanup[:success]

            work_item = stamp_shipped(work_item, started_at)
            log.info 'Developer shipping completed'
            { success: true, work_item: work_item }
          rescue Faraday::Error, IOError, SystemCallError, Sequel::DatabaseError, Sequel::PoolTimeout => e
            handle_exception(e, level: :error, operation: :developer_shipping)
            shipping_failure(work_item: work_item, outcome: { success: false, error: :shipping_uncertain, uncertain: true })
          end

          def shipping_failure(work_item:, outcome:, **)
            log.warn "Developer shipping held reason=#{outcome[:error] || outcome[:reason]}"
            item = outcome[:uncertain] ? work_item.merge(pipeline: work_item[:pipeline].merge(stage: 'shipping_uncertain')) : work_item
            outcome.merge(success: false, work_item: item)
          end

          def consent_gate(work_item)
            return nil if work_item.dig(:pipeline, :resumed)

            consent = check_consent(work_item)
            unless consent.is_a?(Hash) && %i[autonomous act_notify consult human_only].include?(consent[:tier]) &&
                   [true, false].include?(consent[:allowed])
              return shipping_failure(work_item: work_item, outcome: { success: false, error: :consent_unverified })
            end
            return nil if consent[:tier] == :autonomous && consent[:allowed] == true
            if consent[:tier] == :act_notify && consent[:allowed] == false
              return shipping_failure(work_item: work_item, outcome: { success: false, error: :consent_notification_required })
            end
            return request_approval(work_item: work_item) if %i[consult human_only].include?(consent[:tier]) && consent[:allowed] == false

            error = consent[:allowed] == false ? :consent_denied : :consent_unverified
            shipping_failure(work_item: work_item, outcome: { success: false, error: error })
          end

          def request_approval(work_item:, **)
            log.info 'Developer shipping awaiting the native approval owner'
            unless defined?(Legion::Extensions::Audit::Runners::ApprovalQueue)
              return shipping_failure(work_item: work_item, outcome: { success: false, error: :approval_owner_unavailable })
            end

            resume_payload = work_item.merge(pipeline: work_item[:pipeline].merge(resumed: true))
            approval = Legion::Extensions::Audit::Runners::ApprovalQueue.submit(
              approval_type:      work_item.dig(:config, :escalation, :consent_domain) || 'fleet.shipping',
              payload:            { work_item: resume_payload },
              requester_id:       'fleet:developer',
              resume_routing_key: RESUME_ROUTING_KEY,
              resume_exchange:    RESUME_EXCHANGE
            )
            unless approval.is_a?(Hash) && approval[:success] == true && approval[:approval_id].is_a?(Integer) &&
                   approval[:approval_id].positive? && approval[:status] == 'pending'
              return shipping_failure(work_item: work_item, outcome: { success: false, error: :approval_submission_uncertain, uncertain: true })
            end

            { success: true, work_item: work_item, awaiting_approval: true }
          end

          def finalize_pr_actions(work_item)
            pr_number = work_item.dig(:pipeline, :pr_number)
            return { success: true } unless pr_number

            repository = Legion::Extensions::Developer::Helpers::Implementation.repository_identity(work_item: work_item)
            return repository unless repository[:success]

            client = Legion::Extensions::Github::Client.new
            unless client.opts[:api_url].is_a?(String) && client.opts[:api_url].match?(%r{\Ahttps://api\.github\.com(?::443)?/?\z}i)
              return { success: false, error: :unsupported_github_client }
            end

            owner = work_item.dig(:repo, :owner)
            repo_name = work_item.dig(:repo, :name)
            issue_number = work_item[:source_ref].to_s.scan(/\d+/).last&.to_i || pr_number
            ready = client.mark_pr_ready(owner: owner, repo: repo_name, pull_number: pr_number)
            return { success: false, error: :pr_ready_unverified, uncertain: true } unless ready_receipt?(result: ready)

            labels = ['fleet:pr-open', "fleet:attempt-#{work_item.dig(:pipeline, :attempt) || 0}"]
            labeled = client.add_labels_to_issue(owner: owner, repo: repo_name, issue_number: issue_number, labels: labels)
            return { success: false, error: :labels_unverified, uncertain: true } unless labels_receipt?(result: labeled, labels: labels)

            comment = client.create_issue_comment(owner: owner, repo: repo_name, issue_number: issue_number, body: build_summary_comment(work_item))
            return { success: false, error: :comment_unverified, uncertain: true } unless comment_receipt?(result: comment)

            { success: true }
          end

          def ready_receipt?(result:, **)
            body = result[:result] if result.is_a?(Hash)
            body = body.transform_keys(&:to_sym) if body.is_a?(Hash)
            result.is_a?(Hash) && result[:success] == true && body.is_a?(Hash) && body[:isDraft] == false
          end

          def labels_receipt?(result:, labels:, **)
            rows = result[:result] if result.is_a?(Hash)
            names = rows.filter_map { |row| row.is_a?(Hash) ? row['name'] || row[:name] : nil } if rows.is_a?(Array)
            !names.nil? && (labels - names).empty?
          end

          def comment_receipt?(result:, **)
            body = result[:result] if result.is_a?(Hash)
            body = body.transform_keys(&:to_sym) if body.is_a?(Hash)
            body.is_a?(Hash) && body[:id].is_a?(Integer) && body[:id].positive?
          end

          def write_audit(work_item)
            unless defined?(Legion::Extensions::Audit::Runners::Audit)
              log.debug 'Developer optional Audit owner is not selected'
              return { success: true }
            end

            pr_number = work_item.dig(:pipeline, :pr_number)
            receipt = Legion::Extensions::Audit::Runners::Audit.write(
              event_type:       'fleet.shipped',
              principal_id:     'fleet:developer',
              action:           'ship',
              resource:         work_item[:source_ref],
              context_snapshot: {
                work_item_id: work_item[:work_item_id],
                pr_number:    pr_number,
                attempt:      work_item.dig(:pipeline, :attempt),
                score:        work_item.dig(:pipeline, :review_result, :score)
              }
            )
            return { success: true } if receipt.is_a?(Hash) && receipt[:success] == true && receipt[:audit_id].is_a?(Integer) && receipt[:audit_id].positive? &&
                                        receipt[:record_hash].is_a?(String) && receipt[:record_hash].match?(/\A[0-9a-f]{64}\z/)

            { success: false, error: :audit_unverified, uncertain: true }
          end

          def stamp_shipped(work_item, started_at)
            work_item.merge(
              pipeline: work_item[:pipeline].merge(
                stage: 'shipped',
                trace: work_item[:pipeline][:trace] + [build_trace_entry(started_at: started_at)]
              )
            )
          end

          def check_consent(work_item)
            domain = work_item.dig(:config, :escalation, :consent_domain) || 'fleet.shipping'
            if defined?(Legion::Extensions::Agentic::Social::Consent::Runners::Consent)
              Legion::Extensions::Agentic::Social::Consent::Runners::Consent.check_consent(domain: domain)
            else
              { tier: :autonomous, allowed: true }
            end
          end

          def build_summary_comment(work_item)
            attempt = work_item.dig(:pipeline, :attempt) || 0
            score = work_item.dig(:pipeline, :review_result, :score)
            plan = work_item.dig(:pipeline, :plan, :approach) || 'N/A'
            changes = Array(work_item.dig(:pipeline, :changes))

            <<~COMMENT
              ## Fleet Pipeline -- Shipped

              **Work Item**: #{work_item[:work_item_id]}
              **Attempts**: #{attempt}
              **Review Score**: #{score.is_a?(Hash) ? score[:aggregate] : score}

              ### Approach
              #{plan}

              ### Files Changed
              #{changes.map { |f| "- `#{f}`" }.join("\n")}
            COMMENT
          end

          # Fleet context keys are shared by the existing pipeline owners.
          def cache_namespace = ''

          def cleanup_caches(work_item)
            wid = work_item[:work_item_id]

            cleanup = Legion::Extensions::Exec::Helpers::Worktree.remove(task_id: work_item[:task_id] || wid)
            unless cleanup.is_a?(Hash) && (cleanup[:success] == true || cleanup[:reason] == :not_found)
              return { success: false, error: :cleanup_unverified, uncertain: true }
            end

            cache_delete("fleet:payload:#{wid}")
            cache_delete("fleet:context:#{wid}")
            cache_delete("fleet:worktree:#{wid}")

            fingerprint = Digest::SHA256.hexdigest(
              "#{work_item[:source]}:#{work_item[:source_ref]}:#{work_item[:title]}"
            )
            cache_delete("fleet:active:#{fingerprint}")
            { success: true }
          end

          def build_trace_entry(started_at: Time.now.utc.iso8601, **)
            {
              stage:        'ship',
              node:         node_name,
              model:        nil, # no LLM call in ship stage
              provider:     nil, # no LLM call in ship stage
              started_at:   started_at,
              completed_at: Time.now.utc.iso8601,
              token_usage:  {}
            }
          end

          def node_name
            Legion::Settings[:node]&.dig(:name) || 'unknown'
          end
        end
      end
    end
  end
end
