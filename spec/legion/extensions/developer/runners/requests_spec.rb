# frozen_string_literal: true

RSpec.describe Legion::Extensions::Developer::Runners::Requests do
  describe '.submit' do
    it 'holds an ordinary request until the installed workflow is available' do
      result = described_class.submit(project_ref: 'project-1', request_ref: 'request-1')

      expect(result).to eq(success: false, project_ref: 'project-1', request_ref: 'request-1', status: 'task.skipped',
                           outcome: :unavailable, reason: :workflow_unavailable)
    end

    it 'rejects malformed public references without creating work' do
      result = described_class.submit(project_ref: '', request_ref: 'request-1')

      expect(result).to include(success: false, status: 'task.skipped', outcome: :unavailable, reason: :invalid_reference)
    end
  end

  describe '.status' do
    it 'does not synthesize a status when the workflow is unavailable' do
      result = described_class.status(project_ref: 'project-1', request_ref: 'request-1')

      expect(result).to include(success: false, status: 'unavailable', outcome: :unavailable, reason: :workflow_unavailable)
    end
  end
end
