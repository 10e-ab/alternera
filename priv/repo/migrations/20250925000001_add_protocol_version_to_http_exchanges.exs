defmodule AlterneraProxy.Repo.Migrations.AddProtocolVersionToHttpExchanges do
  use Ecto.Migration

  def change do
    alter table(:http_exchanges) do
      add :protocol_version, :string, default: "HTTP/1.1"
      add :protocol_negotiated, :boolean, default: false
      add :alpn_protocol, :string
      add :upgrade_method, :string
      add :http2_stream_id, :integer
      add :http2_multiplexed, :boolean, default: false
      add :http2_streams_active, :integer
      add :connection_reused, :boolean, default: false
    end

    # Add indexes for protocol statistics queries
    create index(:http_exchanges, [:protocol_version])
    create index(:http_exchanges, [:protocol_version, :requested_at])
    create index(:http_exchanges, [:http2_multiplexed], where: "http2_multiplexed = true")
  end
end
