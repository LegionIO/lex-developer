# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe Legion::Extensions::Developer::Helpers::ProjectRequest do
  it 'reopens two tenant namesakes with distinct binary bytes, revisions and exact native invocation references' do
    run_native_custody_scenario(description: 'reopens two tenant namesakes with distinct binary bytes, revisions and exact native invocation references')
  end

  it 'retains intent, uncertainty and terminal evidence across interruption without performing an external effect' do
    run_native_custody_scenario(description: 'retains intent, uncertainty and terminal evidence across interruption without performing an external effect')
  end

  it 'rejects missing tenants, invalid schemas, paths, digests and changed immutable bytes' do
    run_native_custody_scenario(description: 'rejects missing tenants, invalid schemas, paths, digests and changed immutable bytes')
  end

  it 'retains one native identity for racing identical records' do
    run_native_custody_scenario(description: 'retains one native identity for racing identical records')
  end

  it 'keeps pre-default loading optional and rejects changes to an active native request binding' do
    run_native_custody_scenario(description: 'keeps pre-default loading optional and rejects changes to an active native request binding')
  end

  it 'validates declared source bytes, finite strategy and edits while retaining explicit dependency changes' do
    run_native_custody_scenario(description: 'validates declared source bytes, finite strategy and edits while retaining explicit dependency changes')
  end

  it 'reproduces both shared vectors using the loaded native Legion JSON adapter' do
    run_native_custody_scenario(description: 'reproduces both shared vectors using the loaded native Legion JSON adapter')
  end

  it 'commits one declared initial assignment after immutable request custody without an effect or child' do
    run_native_custody_scenario(description: 'commits one declared initial assignment after immutable request custody without an effect or child')
  end

  it 'recovers the identical winner after losing an effect compare-and-swap' do
    run_native_custody_scenario(description: 'recovers the identical winner after losing an effect compare-and-swap')
  end

  it 'rejects the contradictory winner after losing an effect compare-and-swap' do
    run_native_custody_scenario(description: 'rejects the contradictory winner after losing an effect compare-and-swap')
  end

  it 'preserves earlier native writes when a later material conflicts without an application transaction' do
    run_native_custody_scenario(description: 'preserves earlier native writes when a later material conflicts without an application transaction')
  end

  it 'stores a genuine supported pending approval without returning an approval or starting external effects' do
    run_native_custody_scenario(description: 'stores a genuine supported pending approval without returning an approval or starting external effects')
  end

  it 'recovers exact admitted and uncertain assessment output after a lost acknowledgement and native owner reconnect' do
    Dir.mktmpdir('developer-material-recovery-') do |directory|
      run_native_custody_scenario(description: 'commits assessment material before a lost acknowledgement', directory: directory)
      run_native_custody_scenario(description: 'recovers assessment material after owner reconnect', directory: directory, mode: 'agent')
    end
  end

  it 'rejects ineligible or stale material recovery intents without changing their effect' do
    run_native_custody_scenario(description: 'rejects ineligible or stale material recovery intents')
  end

  it 'persists one exact native origin association across owner resolution' do
    run_native_custody_scenario(description: 'persists one exact native origin association across owner resolution')
  end

  def run_native_custody_scenario(description:, directory: nil, mode: 'infra', **)
    return execute_native_custody_scenario(description: description, directory: directory, mode: mode) if directory

    Dir.mktmpdir('developer-custody-') { |owned| execute_native_custody_scenario(description: description, directory: owned, mode: mode) }
  end

  def execute_native_custody_scenario(description:, directory:, mode:, **)
    fixture = File.expand_path('../../../../fixtures/native_custody.rb', __dir__)
    env = { 'LEGION_MODE' => mode, 'LEGION_DNS_BOOTSTRAP' => 'false', 'LEGION_SETTINGS_DIRS' => directory }
    out, error, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', fixture, description, directory, chdir: directory)
    expect(status).to be_success, "#{error}\n#{out}"
    expect(out.lines.last&.strip).to eq('native-custody-scenario-passed')
  end
end
