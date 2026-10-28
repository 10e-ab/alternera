defmodule AlterneraProxy.Repo.Migrations.AddExchangeForwardedUrl do
  @moduledoc """
  Adds `http_exchanges.forwarded_url` and `http_exchanges.forwarded_host`:
  where a request was sent and the Host it was sent with, when a pipeline's
  request steps moved it away from the client's URL or Host. The exchange's
  `url` and recorded Host stay the client's (recording and mock matching use
  the address the client asked for), so without these the exchange did not
  say where it went. Added on the partitioned parent, so every partition
  gets the columns; nullable text, no default, no backfill, no index (a
  metadata-only change on PostgreSQL 11+).

  Generated with `mix ash.codegen add_exchange_forwarded_url` (renamed from
  20261006080838 so it sorts after the migrations already run on dev); only
  this moduledoc was added by hand.
  """

  use Ecto.Migration

  def up do
    alter table(:http_exchanges) do
      add :forwarded_url, :text
      add :forwarded_host, :text
    end
  end

  def down do
    alter table(:http_exchanges) do
      remove :forwarded_host
      remove :forwarded_url
    end
  end
end
