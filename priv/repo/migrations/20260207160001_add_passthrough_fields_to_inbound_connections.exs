defmodule AlterneraProxy.Repo.Migrations.AddPassthroughFieldsToInboundConnections do
  @moduledoc """
  Adds server certificate fields to inbound_connections for passthrough TLS connections.

  These fields store upstream server certificate info extracted from the TLS handshake
  when the proxy operates in passthrough mode (no TLS termination).
  """

  use Ecto.Migration

  def up do
    # The inbound_connections table is partitioned - ALTER on parent propagates to all partitions
    alter table(:inbound_connections) do
      add_if_not_exists :server_cert_fingerprint, :text
      add_if_not_exists :server_cert_subject, :text
      add_if_not_exists :server_cert_issuer, :text
    end
  end

  def down do
    alter table(:inbound_connections) do
      remove_if_exists :server_cert_fingerprint, :text
      remove_if_exists :server_cert_subject, :text
      remove_if_exists :server_cert_issuer, :text
    end
  end
end
