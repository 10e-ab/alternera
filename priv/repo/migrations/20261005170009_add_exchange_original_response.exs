defmodule AlterneraProxy.Repo.Migrations.AddExchangeOriginalResponse do
  @moduledoc """
  Adds `http_exchanges.original_response`: the response headers as the
  upstream sent them, kept when a pipeline's response step changed them, so
  the pipeline preview and the exchange's pipeline executions see the
  response before the pipelines rather than only as the client got it.
  Added on the partitioned parent, so every partition gets the column;
  nullable, no backfill.

  Generated with `mix ash.codegen add_exchange_original_response`; only this
  moduledoc was added by hand.
  """

  use Ecto.Migration

  def up do
    alter table(:http_exchanges) do
      add :original_response, :map
    end
  end

  def down do
    alter table(:http_exchanges) do
      remove :original_response
    end
  end
end
