# frozen_string_literal: true

Sequel.migration do
  up do
    alter_table(:developer_local_requests) do
      add_column :original_recording_context, File
    end
  end

  # Prior requests retain unknown recording provenance; no backfill or destructive rollback.
end
