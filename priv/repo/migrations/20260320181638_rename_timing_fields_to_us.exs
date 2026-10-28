defmodule AlterneraProxy.Repo.Migrations.RenameTimingFieldsToUs do
  @moduledoc """
  Renames response_time_ms columns to response_time_us across all tables
  and adds outbound_time_us to http_exchanges.

  Uses rename to preserve existing data, then converts existing
  millisecond values to microseconds (* 1000).
  """

  use Ecto.Migration

  def up do
    # Rename response_time_ms -> response_time_us (preserves data)
    rename table(:http_exchanges), :response_time_ms, to: :response_time_us
    rename table(:test_executions), :response_time_ms, to: :response_time_us
    rename table(:tests), :response_time_ms, to: :response_time_us
    rename table(:passthrough_stats), :total_response_time_ms, to: :total_response_time_us
    rename table(:passthrough_stats), :min_response_time_ms, to: :min_response_time_us
    rename table(:passthrough_stats), :max_response_time_ms, to: :max_response_time_us
    rename table(:passthrough_stats), :avg_response_time_ms, to: :avg_response_time_us

    # Add new column
    alter table(:http_exchanges) do
      add :outbound_time_us, :bigint
    end

    # Convert existing millisecond values to microseconds
    execute "UPDATE http_exchanges SET response_time_us = response_time_us * 1000 WHERE response_time_us IS NOT NULL"

    execute "UPDATE test_executions SET response_time_us = response_time_us * 1000 WHERE response_time_us IS NOT NULL"

    execute "UPDATE tests SET response_time_us = response_time_us * 1000 WHERE response_time_us IS NOT NULL"

    execute "UPDATE passthrough_stats SET total_response_time_us = total_response_time_us * 1000, min_response_time_us = min_response_time_us * 1000, max_response_time_us = max_response_time_us * 1000, avg_response_time_us = avg_response_time_us * 1000 WHERE total_response_time_us IS NOT NULL"
  end

  def down do
    # Convert microsecond values back to milliseconds before renaming
    execute "UPDATE http_exchanges SET response_time_us = response_time_us / 1000 WHERE response_time_us IS NOT NULL"

    execute "UPDATE test_executions SET response_time_us = response_time_us / 1000 WHERE response_time_us IS NOT NULL"

    execute "UPDATE tests SET response_time_us = response_time_us / 1000 WHERE response_time_us IS NOT NULL"

    execute "UPDATE passthrough_stats SET total_response_time_us = total_response_time_us / 1000, min_response_time_us = min_response_time_us / 1000, max_response_time_us = max_response_time_us / 1000, avg_response_time_us = avg_response_time_us / 1000 WHERE total_response_time_us IS NOT NULL"

    alter table(:http_exchanges) do
      remove :outbound_time_us
    end

    rename table(:passthrough_stats), :avg_response_time_us, to: :avg_response_time_ms
    rename table(:passthrough_stats), :max_response_time_us, to: :max_response_time_ms
    rename table(:passthrough_stats), :min_response_time_us, to: :min_response_time_ms
    rename table(:passthrough_stats), :total_response_time_us, to: :total_response_time_ms
    rename table(:tests), :response_time_us, to: :response_time_ms
    rename table(:test_executions), :response_time_us, to: :response_time_ms
    rename table(:http_exchanges), :response_time_us, to: :response_time_ms
  end
end
