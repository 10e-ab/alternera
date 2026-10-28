defmodule AlterneraProxy.Repo.Migrations.AddExchangeAnsweredBy do
  @moduledoc """
  Adds `http_exchanges.answered_by`: `"pipeline"` when a pipeline answered
  the exchange itself (a Respond step, or its On error answering a
  failure) instead of the upstream, or replaced the upstream's response;
  nil otherwise. The monitor lists and filters those exchanges on it
  without joining the executions; mock-served rows keep their own flag
  and test id. Added on the partitioned parent, so every partition gets
  the column; nullable text, no default, no backfill, no index (a
  metadata-only change on PostgreSQL 11+).

  The column change is what `mix ash.codegen exchange_answered_by` writes
  for `Proxy.HttpExchange`.
  """

  use Ecto.Migration

  def up do
    alter table(:http_exchanges) do
      add :answered_by, :text
    end
  end

  def down do
    alter table(:http_exchanges) do
      remove :answered_by
    end
  end
end
