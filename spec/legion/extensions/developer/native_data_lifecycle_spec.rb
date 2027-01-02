# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe 'native Developer data-owner lifecycle' do
  it 'reopens the same synthetic native records after process restart with default custody and explicit-false holds' do
    fixture = File.expand_path('../../../fixtures/native_data_lifecycle.rb', __dir__)
    Dir.mktmpdir('developer-native-owner-') do |directory|
      database = File.join(directory, 'owner.sqlite3')
      identities = File.join(directory, 'committed-identities.json')
      [%w[write synthetic-records-committed], %w[read native-owner-reopened]].each do |phase, expected|
        env = { 'LEGION_MODE' => phase == 'write' ? 'infra' : 'agent', 'LEGION_DNS_BOOTSTRAP' => 'false', 'LEGION_SETTINGS_DIRS' => directory }
        out, error, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', fixture, phase, database, identities, chdir: directory)
        expect(status).to be_success, "#{phase}: #{error}\n#{out}"
        expect(out.lines.last&.strip).to eq(expected)
      end
    end
  end
end
