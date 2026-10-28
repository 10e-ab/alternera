defmodule AlterneraProxy.Repo.Migrations.RenameOutboundSchemeToConnectionType do
  use Ecto.Migration

  def up do
    rename table(:outbound_connections), :scheme, to: :connection_type
  end

  def down do
    rename table(:outbound_connections), :connection_type, to: :scheme
  end
end
