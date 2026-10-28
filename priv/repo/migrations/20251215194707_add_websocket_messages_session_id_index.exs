defmodule AlterneraProxy.Repo.Migrations.AddWebsocketMessagesSessionIdIndex do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create index(:websocket_messages, [:session_id], concurrently: true)
  end
end
