defmodule AlterneraProxy.Repo.Migrations.UpdateHttp2ProtocolPreferenceToAuto do
  use Ecto.Migration

  def change do
    # Update any tenants with protocol_preference = 'http2' to 'auto'
    execute(
      "UPDATE tenants SET protocol_preference = 'auto' WHERE protocol_preference = 'http2'",
      "UPDATE tenants SET protocol_preference = 'http2' WHERE protocol_preference = 'auto'"
    )
  end
end
