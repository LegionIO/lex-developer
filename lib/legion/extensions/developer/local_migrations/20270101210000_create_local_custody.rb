# frozen_string_literal: true

# LOCAL custody is deliberately separate from the fleet tenant-partitioned
# tables. Its opaque owner key is a verified authenticated-principal boundary,
# never a workload tenant or queue identity.
Sequel.migration do
  up do
    create_table(:developer_local_requests) do
      primary_key :id
      String :owner_key, size: 64, null: false
      %i[project_ref request_ref scope_ref].each { |column| String column, null: false }
      Integer :revision, null: false
      Integer :previous_revision
      File :request_bytes, null: false
      String :request_digest, size: 64, null: false
      DateTime :created_at, null: false
      unique %i[owner_key project_ref request_ref revision], name: :developer_local_request_identity
      index %i[owner_key scope_ref]
    end

    create_table(:developer_local_materials) do
      primary_key :id
      String :owner_key, size: 64, null: false
      foreign_key :request_id, :developer_local_requests, null: false
      %i[scope_ref reference role].each { |column| String column, null: false }
      File :bytes, null: false
      Integer :byte_length, null: false
      String :digest, size: 64, null: false
      DateTime :created_at, null: false
      unique %i[owner_key scope_ref reference], name: :developer_local_material_identity
    end

    create_table(:developer_local_effects) do
      primary_key :id
      String :owner_key, size: 64, null: false
      foreign_key :request_id, :developer_local_requests, null: false
      %i[scope_ref operation_id reference state].each { |column| String column, null: false }
      %i[input_digest payload_digest].each { |column| String column, size: 64, null: false }
      %i[identity_bytes payload_bytes].each { |column| File column, null: false }
      Integer :generation, null: false
      File :evidence_bytes
      String :evidence_digest, size: 64
      DateTime :created_at, null: false
      unique %i[owner_key scope_ref operation_id], name: :developer_local_effect_identity
      unique %i[owner_key scope_ref reference], name: :developer_local_effect_reference
    end
  end

  # Local custody retains immutable owner records; rollback never destroys them.
end
