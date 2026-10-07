defmodule ReactiveProxy.Pipelines.BindScriptBodyGlobalsMigrationTest do
  @moduledoc """
  The migration that gives every stored script naming the old `body` or
  `content_type` global a first line binding them from its side
  (`priv/repo/migrations/20261007120000_bind_script_body_globals.exs`),
  in the pipelines and in their versions, and takes it off on `down`.
  """
  # async: false — the migration's statements update every row of
  # `pipelines` and `pipelines_versions`, not only this test's.
  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.PipelineFactory, only: [insert_pipeline: 1]
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Repo

  Code.require_file("priv/repo/migrations/20261007120000_bind_script_body_globals.exs")
  @migration ReactiveProxy.Repo.Migrations.BindScriptBodyGlobals

  defp script(direction, source),
    do: %{
      "plugin" => "script",
      "settings" => %{"direction" => direction, "language" => "lua", "source" => source}
    }

  defp run(direction), do: Enum.each(@migration.statements(direction), &Repo.query!/1)

  defp sources(pipeline_id) do
    %{rows: [[steps]]} =
      Repo.query!("SELECT steps FROM pipelines WHERE id = $1", [Ecto.UUID.dump!(pipeline_id)])

    Enum.map(steps, &get_in(&1, ["settings", "source"]))
  end

  defp version_sources(pipeline_id) do
    %{rows: rows} =
      Repo.query!(
        "SELECT changes -> 'steps' FROM pipelines_versions WHERE version_source_id = $1",
        [Ecto.UUID.dump!(pipeline_id)]
      )

    for [steps] <- rows, is_list(steps), do: Enum.map(steps, &get_in(&1, ["settings", "source"]))
  end

  test "binds the old globals from each script's side, leaves the others, and undoes it" do
    tenant = create_tenant()

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        host_pattern: "api.example.com",
        steps: [
          script("request", "return string.upper(body) .. '|' .. content_type"),
          script("response", "return json.encode(json.decode(body))"),
          script("response", "return res.body"),
          script("response", "local t = { body = 1 } return t.body"),
          %{"plugin" => "transform", "settings" => %{"direction" => "request", "actions" => []}}
        ]
      })

    run(:up)

    assert [
             "local body, content_type = req.body, req.content_type\nreturn string.upper(body)" <>
               _,
             "local body, content_type = res.body, res.content_type\nreturn json.encode" <> _,
             "return res.body",
             # `body` as a table key reads as the bare name: binding it is harmless.
             "local body, content_type = res.body, res.content_type\nlocal t" <> _,
             nil
           ] = sources(pipeline.id)

    for steps <- version_sources(pipeline.id) do
      assert "local body, content_type = req.body" <> _ = hd(steps)
    end

    # Running it again changes nothing: the line is there.
    before = sources(pipeline.id)
    run(:up)
    assert sources(pipeline.id) == before

    run(:down)

    assert sources(pipeline.id) == [
             "return string.upper(body) .. '|' .. content_type",
             "return json.encode(json.decode(body))",
             "return res.body",
             "local t = { body = 1 } return t.body",
             nil
           ]
  end
end
