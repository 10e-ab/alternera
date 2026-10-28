defmodule AlterneraProxy.Repo.Migrations.AddExchangeOriginalRequest do
  @moduledoc """
  Adds `http_exchanges.original_request`: the request head as the client
  sent it (method, url, headers), kept when a pipeline changed it, so an
  exchange is no longer recorded only as forwarded and the pipeline
  editor's preview can start from the request before the pipelines. Added
  on the partitioned parent, so every partition gets the column; nullable,
  no backfill.

  Generated with `mix ash.codegen add_exchange_original_request`; only this
  moduledoc was added by hand.
  """

  use Ecto.Migration

  def up do
    alter table(:http_exchanges) do
      add :original_request, :map
    end
  end

  def down do
    alter table(:http_exchanges) do
      remove :original_request
    end
  end
end
