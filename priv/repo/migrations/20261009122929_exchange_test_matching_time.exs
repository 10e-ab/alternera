defmodule AlterneraProxy.Repo.Migrations.ExchangeTestMatchingTime do
  @moduledoc """
  Adds `http_exchanges.test_matching_time_us` (the request's test decision
  window in microseconds, both body-match passes summed) and
  `http_exchanges.test_matching_mode` (`compiled`, `interpreted`,
  `no_host_tests` or `skipped`). Added on the partitioned parent, so every
  partition gets the columns; nullable, no default, no backfill, no index (a
  metadata-only change on PostgreSQL 11+).

  The column change is what `mix ash.codegen exchange_test_matching_time`
  writes for `Proxy.HttpExchange`.
  """

  use Ecto.Migration

  def up do
    alter table(:http_exchanges) do
      add :test_matching_time_us, :bigint
      add :test_matching_mode, :text
    end
  end

  def down do
    alter table(:http_exchanges) do
      remove :test_matching_mode
      remove :test_matching_time_us
    end
  end
end
