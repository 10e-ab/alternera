defmodule AlterneraProxy.Search.SavedSearchPipelineFieldsMigrationTest do
  @moduledoc """
  Routing rules became pipelines and the advanced search field
  `rules_applied` became `pipelines_applied`. A saved search still naming the
  old field would match every exchange (the builder skips a field it does
  not know), so the migration renames the field in every stored condition,
  nested groups included; down renames it back.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Repo.Migrations.RenameSavedSearchPipelineFields, as: Migration

  # `mix test` migrates in this VM first, so a pending migration is already in
  # memory; requiring it again would redefine the module and warn.
  unless Code.ensure_loaded?(Migration) do
    Code.require_file(
      "priv/repo/migrations/20261006090000_rename_saved_search_pipeline_fields.exs"
    )
  end

  defp condition(field, value), do: %{"field" => field, "operator" => "equals", "value" => value}

  test "renames the field in conditions at every depth and leaves others alone" do
    structure = %{
      "combinator" => "and",
      "conditions" => [condition("rules_applied", "true"), condition("status_code", "500")],
      "groups" => [
        %{
          "combinator" => "or",
          "conditions" => [condition("rule_evaluation_mode", "compiled")],
          "groups" => [%{"conditions" => [condition("applied_rule_ids", "x")]}]
        }
      ]
    }

    up = Migration.convert_structure(structure, :up)

    assert %{
             "conditions" => [
               %{"field" => "pipelines_applied", "value" => "true"},
               %{"field" => "status_code"}
             ],
             "groups" => [
               %{
                 "conditions" => [%{"field" => "pipeline_evaluation_mode"}],
                 "groups" => [%{"conditions" => [%{"field" => "applied_pipeline_ids"}]}]
               }
             ]
           } = up

    assert Migration.convert_structure(up, :down) == structure
  end

  test "a structure without the old names is returned as it was" do
    structure = %{"conditions" => [condition("url", "x")], "groups" => []}
    assert Migration.convert_structure(structure, :up) == structure
    assert Migration.convert_structure("not a map", :up) == "not a map"
  end
end
