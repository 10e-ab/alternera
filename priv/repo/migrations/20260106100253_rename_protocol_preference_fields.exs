defmodule AlterneraProxy.Repo.Migrations.RenameProtocolPreferenceFields do
  use Ecto.Migration

  def change do
    # Rename protocol_preference to outbound_protocol_preference
    rename table(:tenants), :protocol_preference, to: :outbound_protocol_preference

    # Rename client_protocol_preference to inbound_protocol_preference
    rename table(:tenants), :client_protocol_preference, to: :inbound_protocol_preference
  end
end
