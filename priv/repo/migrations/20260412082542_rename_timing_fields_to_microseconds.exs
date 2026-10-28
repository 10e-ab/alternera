defmodule AlterneraProxy.Repo.Migrations.RenameTimingFieldsToMicroseconds do
  @moduledoc """
  Rename timing fields from _ms to _us and convert existing values
  from milliseconds to microseconds (multiply by 1000).
  """

  use Ecto.Migration

  def up do
    # test_executions: matching_duration_ms → matching_duration_us, execution_duration_ms → execution_duration_us
    rename table(:test_executions), :matching_duration_ms, to: :matching_duration_us
    rename table(:test_executions), :execution_duration_ms, to: :execution_duration_us

    execute "UPDATE test_executions SET matching_duration_us = matching_duration_us * 1000 WHERE matching_duration_us IS NOT NULL"

    execute "UPDATE test_executions SET execution_duration_us = execution_duration_us * 1000 WHERE execution_duration_us IS NOT NULL"

    # rule_executions: execution_time_ms → execution_time_us (float)
    rename table(:rule_executions), :execution_time_ms, to: :execution_time_us

    execute "UPDATE rule_executions SET execution_time_us = execution_time_us * 1000 WHERE execution_time_us IS NOT NULL"

    # rule_compilation_status: compilation_time_ms → compilation_time_us
    rename table(:rule_compilation_status), :compilation_time_ms, to: :compilation_time_us

    execute "UPDATE rule_compilation_status SET compilation_time_us = compilation_time_us * 1000 WHERE compilation_time_us IS NOT NULL"

    # test_compilation_status: compilation_time_ms → compilation_time_us
    rename table(:test_compilation_status), :compilation_time_ms, to: :compilation_time_us

    execute "UPDATE test_compilation_status SET compilation_time_us = compilation_time_us * 1000 WHERE compilation_time_us IS NOT NULL"

    # scenario_executions: duration_ms → duration_us
    rename table(:scenario_executions), :duration_ms, to: :duration_us

    execute "UPDATE scenario_executions SET duration_us = duration_us * 1000 WHERE duration_us IS NOT NULL"

    # Rename duration_ms → duration_us keys inside step_results jsonb[] array
    # (waited_ms keys inside details maps are user-facing config and stay as-is)
    # Note: step_results is jsonb[] (PG array of jsonb), not a single jsonb value
    execute """
      UPDATE scenario_executions
      SET step_results = (
        SELECT array_agg(
          CASE WHEN step ? 'duration_ms'
            THEN (step - 'duration_ms')
                 || jsonb_build_object('duration_us', (step->>'duration_ms')::bigint * 1000)
            ELSE step
          END
        )
        FROM unnest(step_results) AS step
      )
      WHERE step_results IS NOT NULL
        AND array_length(step_results, 1) > 0
    """

    # observatory_test_results: duration_ms → duration_us
    rename table(:observatory_test_results), :duration_ms, to: :duration_us

    execute "UPDATE observatory_test_results SET duration_us = duration_us * 1000 WHERE duration_us IS NOT NULL"
  end

  def down do
    rename table(:test_executions), :matching_duration_us, to: :matching_duration_ms
    rename table(:test_executions), :execution_duration_us, to: :execution_duration_ms

    execute "UPDATE test_executions SET matching_duration_ms = matching_duration_ms / 1000 WHERE matching_duration_ms IS NOT NULL"

    execute "UPDATE test_executions SET execution_duration_ms = execution_duration_ms / 1000 WHERE execution_duration_ms IS NOT NULL"

    rename table(:rule_executions), :execution_time_us, to: :execution_time_ms

    execute "UPDATE rule_executions SET execution_time_ms = execution_time_ms / 1000 WHERE execution_time_ms IS NOT NULL"

    rename table(:rule_compilation_status), :compilation_time_us, to: :compilation_time_ms

    execute "UPDATE rule_compilation_status SET compilation_time_ms = compilation_time_ms / 1000 WHERE compilation_time_ms IS NOT NULL"

    rename table(:test_compilation_status), :compilation_time_us, to: :compilation_time_ms

    execute "UPDATE test_compilation_status SET compilation_time_ms = compilation_time_ms / 1000 WHERE compilation_time_ms IS NOT NULL"

    # Rename duration_us → duration_ms keys inside step_results jsonb[] before column rename
    execute """
      UPDATE scenario_executions
      SET step_results = (
        SELECT array_agg(
          CASE WHEN step ? 'duration_us'
            THEN (step - 'duration_us')
                 || jsonb_build_object('duration_ms', (step->>'duration_us')::bigint / 1000)
            ELSE step
          END
        )
        FROM unnest(step_results) AS step
      )
      WHERE step_results IS NOT NULL
        AND array_length(step_results, 1) > 0
    """

    rename table(:scenario_executions), :duration_us, to: :duration_ms

    execute "UPDATE scenario_executions SET duration_ms = duration_ms / 1000 WHERE duration_ms IS NOT NULL"

    rename table(:observatory_test_results), :duration_us, to: :duration_ms

    execute "UPDATE observatory_test_results SET duration_ms = duration_ms / 1000 WHERE duration_ms IS NOT NULL"
  end
end
