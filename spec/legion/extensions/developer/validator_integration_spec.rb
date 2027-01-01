# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/validator'

RSpec.describe 'Native Developer and Validator handoff' do
  include_context 'an owned candidate project'

  it 'measures the actual produced commit and refuses a different clean commit with unchanged declared bytes' do
    work_item = {
      work_item_id: 'candidate-1', repo_url: fixture_url, source: 'github', source_ref: 'example/ruby#42', title: 'Update timeout',
      description: 'Set the default timeout to 60 seconds', repo: { owner: 'example', name: 'ruby', default_branch: 'main', language: 'ruby' },
      config: { validation: { enabled: true, run_tests: true, run_lint: true, security_scan: false, adversarial_review: false } },
      pipeline: { stage: 'planned', attempt: 0, trace: [], branch_name: fixture_branch }, verification_binding: project_binding
    }
    producing = Legion::Extensions::Developer::Runners::Developer.implement(work_item: work_item)
    expect(producing[:success]).to be(true)
    expect(producing.dig(:work_item, :pipeline, :pr_number)).to eq(99)

    checks = []
    fake_pid = 999_991
    status = instance_double(Process::Status, success?: true, exited?: true, exitstatus: 0, termsig: nil)
    waiter = double('controlled project check', join: true, value: status)
    allow(Process).to receive(:detach).and_call_original
    allow(Process).to receive(:detach).with(fake_pid).and_return(waiter)
    allow(Process).to receive(:spawn).and_wrap_original do |original, *arguments, **options|
      unless arguments[0].is_a?(Hash) && arguments[1] == RbConfig.ruby && arguments[2] == Gem.bin_path('bundler', 'bundle')
        next original.call(*arguments, **options)
      end

      expect(options).to include(chdir: project, pgroup: true, unsetenv_others: true, close_others: true)
      expect(arguments[0]).to include('BUNDLE_GEMFILE' => File.join(project, 'Gemfile'), 'BUNDLE_FROZEN' => 'true', 'BUNDLE_AUTO_INSTALL' => 'false')
      argv = arguments.drop(3)
      checks << argv[1]
      data = if argv[1] == 'rspec'
               { summary:  { example_count: 1, failure_count: 0, pending_count: 0, errors_outside_of_examples_count: 0 },
                 examples: [{ id: './spec/sandbox_spec.rb[1:1]', status: 'passed' }] }
             else
               paths = %w[Gemfile lib/sandbox.rb spec/sandbox_spec.rb]
               { summary: { target_file_count: 3, inspected_file_count: 3, offense_count: 0 }, files: paths.map { |path| { path: path, offenses: [] } } }
             end
      File.binwrite(argv[argv.index('--out') + 1], Legion::JSON.dump(data))
      fake_pid
    end

    Legion::Settings.with_overlay(extensions: { validator: { projects: { 'example/ruby' => project } } }) do
      measured = Legion::Extensions::Validator::Runners::Validator.validate(results: Legion::JSON.dump(producing))
      review = measured.dig(:work_item, :pipeline, :review_result)
      expect(review).to include(success: true, status: :passed)
      expect(review.dig(:verification, :implementation_ref)).to eq(producing.dig(:work_item, :verification_binding, :implementation_ref))
      expect(measured.dig(:work_item, :pipeline, :stage)).to eq('shipping')
      expect(checks).to eq(%w[rspec rubocop])

      File.write(File.join(project, 'other-revision.txt'), 'different fixture history')
      git = Legion::Extensions::Exec::Runners::Git
      expect(git.add(path: project, files: ['other-revision.txt'])[:success]).to be(true)
      expect(git.commit(path: project, message: 'Different fixture revision')[:success]).to be(true)
      refused = Legion::Extensions::Validator::Runners::Validator.validate(results: Legion::JSON.dump(producing))
      expect(refused).to include(status: 'task.skipped')
      expect(refused.dig(:work_item, :pipeline, :review_result)).to include(success: false, status: :unassessed)
      expect(checks).to eq(%w[rspec rubocop])
    end
  end
end
