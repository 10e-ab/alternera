defmodule AlterneraProxy.Repo.Migrations.ExchangeMetadata do
  @moduledoc """
  Adds `http_exchanges.metadata`.

  `metadata` records what happened to the exchange, by fact, and only the
  facts that were set (`Proxy.ExchangeMetadata` is the vocabulary):
  `"secrets"` (the parts a pipeline step left a secret reference in),
  `"body"` (how its bodies went through the pipelines) and `"test_kind"`
  (`"mock"` or `"spy"`).

  It is added on the partitioned parent, so every partition gets it: jsonb,
  NOT NULL, default `{}`. A constant default is a catalogue-only change on
  PostgreSQL 11+ (no table rewrite, no backfill), and rows recorded before
  this migration read `{}`. No index: a partial index per key is added only
  when a filter needs one.

  The column change is what `mix ash.codegen exchange_metadata` writes for
  `Proxy.HttpExchange`.
  """

  use Ecto.Migration

  def up do
    alter table(:http_exchanges) do
      add :metadata, :map, null: false, default: %{}
    end
  end

  def down do
    alter table(:http_exchanges) do
      remove :metadata
    end
  end
end
