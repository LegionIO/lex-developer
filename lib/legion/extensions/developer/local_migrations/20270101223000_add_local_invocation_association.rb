# frozen_string_literal: true

Sequel.migration do
  up do
    alter_table(:developer_local_requests) do
      add_column :invocation_association, File
    end
  end

  # LOCAL owner records are immutable once admitted; rollback never removes
  # their association evidence.
end
