defmodule AlterneraProxy.Repo.Migrations.CreateTestsTable do
  use Ecto.Migration

  def up do
    create table(:tests, primary_key: false) do
      add :id, :uuid, primary_key: true, default: fragment("gen_random_uuid()")
      add :tenant_id, references(:tenants, type: :uuid, on_delete: :delete_all), null: false

      # Basic fields
      add :name, :string
      add :description, :text
      add :enabled, :boolean, default: true, null: false
      # 'mock' or 'assert'
      add :type, :string, null: false
      add :priority, :integer, default: 100, null: false

      # Matching configuration
      add :conditions, :jsonb, default: "[]", null: false

      # Mock-specific fields (response configuration)
      add :status_code, :integer
      add :response_headers, :jsonb, default: "{}"
      add :response_text_body, :text
      add :response_binary_body, :binary
      add :response_body_file_path, :string, size: 500
      add :response_content_type, :string
      add :response_body_size, :integer, default: 0
      # 'inline_text', 'inline_binary', 'file'
      add :response_storage_type, :string
      add :response_is_truncated, :boolean, default: false
      add :response_delay_ms, :integer, default: 0

      # Assert-specific fields
      add :assertions, :jsonb, default: "[]"
      add :continue_on_match, :boolean, default: false

      # Request matching fields (for mocks created from requests)
      add :method, :string
      add :url, :string
      add :request_headers, :jsonb, default: "{}"
      add :query_params, :jsonb, default: "{}"
      add :request_text_body, :text
      add :request_binary_body, :binary
      add :request_body_file_path, :string, size: 500
      add :request_content_type, :string
      add :request_body_size, :integer, default: 0
      add :request_storage_type, :string
      add :request_is_truncated, :boolean, default: false

      # Metadata
      add :client_ip, :string
      add :user_agent, :string
      add :created_from_request_id, :uuid

      # Tracking
      add :match_count, :integer, default: 0
      add :last_matched_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    # Indexes for performance
    create index(:tests, [:tenant_id])
    create index(:tests, [:enabled, :priority])
    create index(:tests, [:type])
    create index(:tests, [:created_from_request_id])

    # GIN indexes for JSONB fields for efficient querying
    execute "CREATE INDEX tests_conditions_idx ON tests USING GIN (conditions)"
    execute "CREATE INDEX tests_assertions_idx ON tests USING GIN (assertions)"
    execute "CREATE INDEX tests_request_headers_idx ON tests USING GIN (request_headers)"
    execute "CREATE INDEX tests_response_headers_idx ON tests USING GIN (response_headers)"
  end

  def down do
    drop table(:tests)
  end
end
