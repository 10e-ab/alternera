defmodule AlterneraProxy.Repo.Migrations.RenameResponseTimeoutToReadTimeout do
  use Ecto.Migration

  def change do
    rename table(:tenants), :response_timeout_ms, to: :read_timeout_ms
  end
end
