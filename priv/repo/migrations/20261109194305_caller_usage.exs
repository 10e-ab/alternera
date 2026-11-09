defmodule AlterneraProxy.Repo.Migrations.CallerUsage do
  @moduledoc """
  Records who each exchange's caller was, for per-caller usage
  (`Proxy.RecordedCaller`): `caller_key` (the key usage plans count by),
  `caller_name` (the name at request time) and `usage_plan_id` (the plan
  the request was counted against). Added on the partitioned parent, so
  every partition gets them: nullable, no default, a catalogue-only change
  with no table rewrite; rows recorded before read NULL. No index: Search
  reads them inside a tenant and time range, which the existing indexes
  narrow.

  Written by `mix ash.codegen caller_usage` for `Proxy.HttpExchange`.
  """

  use Ecto.Migration

  def up do
    alter table(:http_exchanges) do
      add :caller_key, :text
      add :caller_name, :text
      add :usage_plan_id, :uuid
    end
  end

  def down do
    alter table(:http_exchanges) do
      remove :usage_plan_id
      remove :caller_name
      remove :caller_key
    end
  end
end
