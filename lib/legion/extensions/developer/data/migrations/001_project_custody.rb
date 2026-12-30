# frozen_string_literal: true

Sequel.migration do
  up do
    create_table(:developer_requests) do
      primary_key :id
      String :tenant_id, size: 100, null: false
      %i[project_ref request_ref scope_ref].each { |column| String column, null: false }
      Integer :revision, null: false
      Integer :previous_revision
      File :request_bytes, null: false
      String :request_digest, size: 64, null: false
      File :invocation_association
      DateTime :created_at, null: false
      unique %i[tenant_id project_ref request_ref revision], name: :developer_request_identity
      index %i[tenant_id scope_ref]
    end

    create_table(:developer_materials) do
      primary_key :id
      String :tenant_id, size: 100, null: false
      foreign_key :request_id, :developer_requests, null: false
      %i[scope_ref reference role].each { |column| String column, null: false }
      File :bytes, null: false
      Integer :byte_length, null: false
      String :digest, size: 64, null: false
      DateTime :created_at, null: false
      unique %i[tenant_id scope_ref reference], name: :developer_material_identity
    end

    create_table(:developer_effects) do
      primary_key :id
      String :tenant_id, size: 100, null: false
      foreign_key :request_id, :developer_requests, null: false
      %i[scope_ref operation_id reference state].each { |column| String column, null: false }
      %i[input_digest payload_digest].each { |column| String column, size: 64, null: false }
      %i[identity_bytes payload_bytes].each { |column| File column, null: false }
      Integer :generation, null: false
      File :evidence_bytes
      String :evidence_digest, size: 64
      DateTime :created_at, null: false
      unique %i[tenant_id scope_ref operation_id], name: :developer_effect_identity
      unique %i[tenant_id scope_ref reference], name: :developer_effect_reference
    end
  end

  # Package rollback retains these additive records; no destructive down path.
end
