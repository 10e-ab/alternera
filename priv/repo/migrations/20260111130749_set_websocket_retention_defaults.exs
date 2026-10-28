defmodule AlterneraProxy.Repo.Migrations.SetWebsocketRetentionDefaults do
  @moduledoc """
  Sets default values for websocket_sessions_retention_weeks column
  and makes it NOT NULL.
  """

  use Ecto.Migration

  def up do
    # Set default value for existing rows (use same as http_exchanges_retention_weeks if set, else 4)
    execute """
    UPDATE tenants
    SET websocket_sessions_retention_weeks = COALESCE(http_exchanges_retention_weeks, 4)
    WHERE websocket_sessions_retention_weeks IS NULL
    """

    # Add NOT NULL constraint with default
    alter table(:tenants) do
      modify :websocket_sessions_retention_weeks, :bigint, null: false, default: 4
    end
  end

  def down do
    # Remove NOT NULL constraint
    alter table(:tenants) do
      modify :websocket_sessions_retention_weeks, :bigint, null: true, default: nil
    end
  end
end
