defmodule AlterneraProxy.Repo.Migrations.RetireByteFaithfulPoolType do
  @moduledoc """
  Backfills the retired `byte_faithful` value of `outbound_connections.pool_type`
  to its successor `streaming_h1_pool`.

  The legacy `ByteFaithfulForward` (BFF) H1 path was deleted in feature 024
  (T107); the H1 NimblePool became the sole H1 path. The `:byte_faithful` value
  has now been removed from the `OutboundConnection` `pool_type` `one_of`
  constraint, so without this backfill Ash would fail to cast historical rows
  on load (e.g. in the connections monitor).

  All historical `byte_faithful` rows are HTTP/1.1 (connection_type `http` /
  `https1`, no ALPN), so `streaming_h1_pool` is the exact successor.
  """

  use Ecto.Migration

  def up do
    execute("""
    UPDATE outbound_connections
    SET pool_type = 'streaming_h1_pool'
    WHERE pool_type = 'byte_faithful'
    """)
  end

  def down do
    # Irreversible: the original byte_faithful rows are indistinguishable from
    # genuine streaming_h1_pool rows after the backfill. Raise (Ecto's
    # convention for an irreversible migration) so `mix ecto.rollback` fails
    # loudly rather than silently reporting success while doing nothing.
    raise Ecto.MigrationError,
      message:
        "Irreversible: byte_faithful rows are indistinguishable from " <>
          "streaming_h1_pool rows after backfill."
  end
end
