defmodule Alternera.Repo.Migrations.WasmPortDefaultProfiles do
  @moduledoc """
  The WebAssembly language steps' default runtime became the port
  runtime, and the load harness's guest profiles were renamed with it: a
  guest profile as named ran on wasmex and runs on the port runtime now,
  and `<profile>@port` became the plain name, while wasmex is
  `<profile>@wasmex`. The Observatory's run history and saved schedules
  name profiles the old way; this renames them so each row keeps naming
  the runtime it measured, and a schedule keeps running the runtime it
  ran: the plain guest names become `@wasmex`, and `@port` becomes plain.
  The run's own `pipeline_profile`, and the `pipeline_profiles` list in a
  run's `config` and a schedule's `options`, where they have one.

  Written by hand: it changes data, not the schema.
  """

  use Ecto.Migration

  @guest ~w(javascript:trivial javascript:full lua54:trivial lua54:full wasm:full)

  def up, do: rename(&to_new/1)

  def down, do: rename(&to_old/1)

  defp rename(map) do
    execute "UPDATE observatory_test_runs SET pipeline_profile = #{map.("pipeline_profile")} " <>
              "WHERE pipeline_profile IS NOT NULL"

    execute list_update("observatory_test_runs", "config", map)
    execute list_update("observatory_schedules", "options", map)
  end

  # A list under `pipeline_profiles`, renamed element by element in its
  # order; a value that is not a list is left as it is.
  defp list_update(table, column, map) do
    """
    UPDATE #{table}
       SET #{column} = jsonb_set(#{column}, '{pipeline_profiles}',
             (SELECT coalesce(jsonb_agg(to_jsonb(#{map.("p")}) ORDER BY position), '[]'::jsonb)
                FROM jsonb_array_elements_text(#{column}->'pipeline_profiles')
                     WITH ORDINALITY AS each(p, position)))
     WHERE jsonb_typeof(#{column}->'pipeline_profiles') = 'array'
    """
  end

  # The plain guest names become `@wasmex`, and `@port` becomes plain.
  defp to_new(value) do
    """
    CASE WHEN #{value} IN (#{guest()}) THEN #{value} || '@wasmex'
         WHEN #{value} IN (#{guest("@port")}) THEN left(#{value}, -5)
         ELSE #{value} END
    """
  end

  defp to_old(value) do
    """
    CASE WHEN #{value} IN (#{guest()}) THEN #{value} || '@port'
         WHEN #{value} IN (#{guest("@wasmex")}) THEN left(#{value}, -7)
         ELSE #{value} END
    """
  end

  defp guest(suffix \\ ""), do: Enum.map_join(@guest, ", ", &"'#{&1}#{suffix}'")
end
