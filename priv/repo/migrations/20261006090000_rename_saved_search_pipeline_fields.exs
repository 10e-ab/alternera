defmodule AlterneraProxy.Repo.Migrations.RenameSavedSearchPipelineFields do
  @moduledoc """
  Renames the search fields of the routing-rules era in saved searches.

  `20261005113233_replace_routing_rules_with_pipelines` renamed the
  `http_exchanges` columns, and the advanced search field `rules_applied`
  became `pipelines_applied` with them. A saved search is stored with its
  field names (`saved_searches.query_structure`, a jsonb tree of
  `conditions` and nested `groups`), and the query builder skips a
  condition on a field it does not know, so a saved "rules_applied = true"
  would match every exchange. Every stored condition naming an old field is
  renamed, at any depth:

    * `rules_applied` → `pipelines_applied`
    * `applied_rule_ids` → `applied_pipeline_ids`
    * `compiled_rules_version` → `compiled_pipelines_version`
    * `rule_evaluation_time_us` → `pipeline_evaluation_time_us`
    * `rule_evaluation_mode` → `pipeline_evaluation_mode`

  Only `rules_applied` was a search field; the other four columns were not,
  but a structure written through the API may name them, and they are
  renamed for the same reason. `down/0` renames them back.

  Self-contained on purpose: a migration must not depend on application
  modules that can change after it ships.
  """

  use Ecto.Migration

  import Ecto.Query

  @renames %{
    "rules_applied" => "pipelines_applied",
    "applied_rule_ids" => "applied_pipeline_ids",
    "compiled_rules_version" => "compiled_pipelines_version",
    "rule_evaluation_time_us" => "pipeline_evaluation_time_us",
    "rule_evaluation_mode" => "pipeline_evaluation_mode"
  }

  def up, do: rewrite(:up)
  def down, do: rewrite(:down)

  defp rewrite(direction) do
    names = Map.keys(names(direction))

    # A cheap text match narrows the rows; the tree walk decides.
    rows =
      repo().all(
        from(s in "saved_searches",
          where:
            fragment(
              "?::text ~ ?",
              s.query_structure,
              ^Enum.join(names, "|")
            ),
          select: {type(s.id, :binary_id), s.query_structure}
        )
      )

    for {id, structure} <- rows,
        converted = convert_structure(structure, direction),
        converted != structure do
      repo().update_all(
        from(s in "saved_searches", where: s.id == type(^id, :binary_id)),
        set: [query_structure: converted, updated_at: DateTime.utc_now()]
      )
    end

    :ok
  end

  @doc false
  # Public so the conversion can be tested without a database.
  def convert_structure(structure, direction) when is_map(structure) do
    structure
    |> update_present("conditions", fn
      conditions when is_list(conditions) ->
        Enum.map(conditions, &convert_condition(&1, direction))

      other ->
        other
    end)
    |> update_present("groups", fn
      groups when is_list(groups) -> Enum.map(groups, &convert_structure(&1, direction))
      other -> other
    end)
  end

  def convert_structure(other, _direction), do: other

  defp update_present(map, key, fun) do
    case Map.fetch(map, key) do
      {:ok, value} -> Map.put(map, key, fun.(value))
      :error -> map
    end
  end

  defp convert_condition(%{"field" => field} = condition, direction) when is_binary(field) do
    case Map.fetch(names(direction), field) do
      {:ok, renamed} -> Map.put(condition, "field", renamed)
      :error -> condition
    end
  end

  defp convert_condition(condition, _direction), do: condition

  defp names(:up), do: @renames
  defp names(:down), do: Map.new(@renames, fn {old, new} -> {new, old} end)
end
