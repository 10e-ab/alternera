defmodule AlterneraProxy.Pipelines.SectionsMigrationTest do
  @moduledoc """
  The migration that turns a pipeline's flat `steps` into sections
  (`priv/repo/migrations/20261007200000_pipeline_sections.exs`), in the
  pipelines and in their versions: `on_receive` takes every step whose
  direction is not `"response"` (Configuration and a step with no
  direction included), `on_send` the rest, in stored order, each
  without its direction and with `"on_error": "continue"`; `down` puts
  them back with the direction of their section, dropping containers.

  It runs the migration's statements, the ones `up` and `down` execute
  between their column changes. The `steps` column, and the `on_receive`
  and `on_send` columns the later migration
  (`20261017072526_pipeline_before_implementation_after.exs`) dropped,
  are given back to `pipelines` for the test's own transaction (the
  sandbox rolls the DDL back with the rows). The `before`,
  `implementation` and `after` columns the later migration added stay;
  these statements do not touch them.
  """
  # async: false — the statements update every row of `pipelines` and
  # `pipelines_versions`, not only this test's, and the DDL locks the table.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Sections
  alias AlterneraProxy.Repo

  Code.require_file("priv/repo/migrations/20261007200000_pipeline_sections.exs")
  @migration AlterneraProxy.Repo.Migrations.PipelineSections

  defp run(direction), do: Enum.each(@migration.statements(direction), &Repo.query!/1)

  defp header(direction, name),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{
        "direction" => direction,
        "rewrites" => [%{"type" => "headers", "set" => %{name => "1"}}]
      }
    }

  @timeout %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 30_000}}

  @flat [
    %{
      "id" => "rewrite-1",
      "plugin" => "rewrite",
      "settings" => %{
        "direction" => "response",
        "rewrites" => [%{"type" => "headers", "set" => %{"X-R1" => "1"}}]
      }
    },
    %{
      "id" => "rewrite-2",
      "plugin" => "rewrite",
      "settings" => %{
        "direction" => "request",
        "rewrites" => [%{"type" => "headers", "set" => %{"X-Q" => "1"}}]
      }
    },
    Map.put(@timeout, "id", "configuration-1"),
    %{
      "id" => "rewrite-3",
      "plugin" => "rewrite",
      "settings" => %{
        "direction" => "response",
        "rewrites" => [%{"type" => "headers", "set" => %{"X-R2" => "1"}}]
      }
    }
  ]

  # The pipeline as it was stored before sections: the flat list in a
  # `steps` column and in its versions' `changes`, no sections. The section
  # columns come back empty, as the old migration's `up` added them.
  defp store_flat(pipeline_id, steps) do
    Repo.query!("ALTER TABLE pipelines ADD COLUMN steps jsonb NOT NULL DEFAULT '[]'::jsonb")

    for section <- ~w(on_receive on_send) do
      Repo.query!(
        "ALTER TABLE pipelines ADD COLUMN #{section} jsonb NOT NULL DEFAULT '[]'::jsonb"
      )
    end

    id = Ecto.UUID.dump!(pipeline_id)

    # Created without steps, so its sections are empty.
    Repo.query!("UPDATE pipelines SET steps = $1 WHERE id = $2", [steps, id])

    Repo.query!(
      """
      UPDATE pipelines_versions
         SET changes = (changes - 'flow' - 'on_receive' - 'on_send' - 'on_error' - 'deadline_ms')
               || jsonb_build_object('steps', $1::jsonb)
       WHERE version_source_id = $2
      """,
      [steps, id]
    )
  end

  defp row(pipeline_id) do
    %{rows: [[steps, on_receive, on_send, on_error]]} =
      Repo.query!(
        "SELECT steps, on_receive, on_send, on_error FROM pipelines WHERE id = $1",
        [Ecto.UUID.dump!(pipeline_id)]
      )

    %{steps: steps, on_receive: on_receive, on_send: on_send, on_error: on_error}
  end

  defp versions(pipeline_id) do
    %{rows: rows} =
      Repo.query!(
        "SELECT changes FROM pipelines_versions WHERE version_source_id = $1",
        [Ecto.UUID.dump!(pipeline_id)]
      )

    Enum.map(rows, fn [changes] -> changes end)
  end

  test "up splits the flat list by direction, in order, each step continue and without direction" do
    pipeline = insert_pipeline(%{tenant_id: create_tenant().id})
    store_flat(pipeline.id, @flat)

    Repo.query!("UPDATE pipelines SET deadline_ms = 1 WHERE id = $1", [
      Ecto.UUID.dump!(pipeline.id)
    ])

    run(:up)

    %{on_receive: on_receive, on_send: on_send, on_error: on_error} = row(pipeline.id)

    # The pipeline's budget takes the default.
    assert %{rows: [[10_000]]} =
             Repo.query!("SELECT deadline_ms FROM pipelines WHERE id = $1", [
               Ecto.UUID.dump!(pipeline.id)
             ])

    assert Enum.map(on_receive, & &1["id"]) == ["rewrite-2", "configuration-1"]
    assert Enum.map(on_send, & &1["id"]) == ["rewrite-1", "rewrite-3"]
    assert on_error == []

    for step <- on_receive ++ on_send do
      assert step["on_error"] == "continue"
      refute Map.has_key?(step["settings"], "direction")
    end

    # The same rule `Sections.split_flat/2` applies to an older export.
    split = Sections.split_flat(@flat, continue: true)
    assert on_receive == split["on_receive"]
    assert on_send == split["on_send"]

    assert [_ | _] = versions = versions(pipeline.id)

    for changes <- versions do
      refute Map.has_key?(changes, "steps")
      assert changes["on_receive"] == split["on_receive"]
      assert changes["on_send"] == split["on_send"]
      assert changes["on_error"] == []
    end
  end

  test "a step without a direction goes to On receive; an empty list gives empty sections" do
    tenant_id = create_tenant().id
    no_direction = %{"plugin" => "transform", "settings" => %{"actions" => []}}

    with_steps = insert_pipeline(%{tenant_id: tenant_id, name: "steps"})
    store_flat(with_steps.id, [header("response", "X-R"), no_direction])

    # Its `steps` column takes the default, an empty list.
    empty = insert_pipeline(%{tenant_id: tenant_id, name: "empty"})

    run(:up)

    assert %{on_receive: [%{"plugin" => "transform"}], on_send: [%{"plugin" => "rewrite"}]} =
             row(with_steps.id)

    assert %{on_receive: [], on_send: [], on_error: []} = row(empty.id)
  end

  test "down puts the sections back into one flat list, each step with its section's direction" do
    pipeline = insert_pipeline(%{tenant_id: create_tenant().id})
    store_flat(pipeline.id, @flat)
    run(:up)

    # A step the user added after the move, with a timeout, and a container.
    id = Ecto.UUID.dump!(pipeline.id)
    %{on_receive: on_receive} = row(pipeline.id)

    added =
      on_receive ++
        [
          %{
            "id" => "rewrite-4",
            "plugin" => "rewrite",
            "timeout_ms" => 500,
            "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-N" => "1"}}]}
          },
          %{"id" => "choice-1", "type" => "choice", "branches" => []}
        ]

    Repo.query!("UPDATE pipelines SET on_receive = $1 WHERE id = $2", [added, id])

    run(:down)

    %{steps: steps} = row(pipeline.id)

    assert Enum.map(steps, & &1["id"]) ==
             ["rewrite-2", "configuration-1", "rewrite-4", "rewrite-1", "rewrite-3"]

    for step <- steps do
      refute Map.has_key?(step, "on_error")
      refute Map.has_key?(step, "timeout_ms")
    end

    directions = Enum.map(steps, &get_in(&1, ["settings", "direction"]))
    assert directions == ["request", nil, "request", "response", "response"]

    # The original list comes back, but for the step added since.
    assert Enum.reject(steps, &(&1["id"] == "rewrite-4")) ==
             Enum.filter(@flat, &(&1["id"] != "rewrite-1" and &1["id"] != "rewrite-3")) ++
               Enum.filter(@flat, &(&1["id"] in ["rewrite-1", "rewrite-3"]))

    for changes <- versions(pipeline.id) do
      assert Enum.map(changes["steps"], & &1["id"]) ==
               ["rewrite-2", "configuration-1", "rewrite-1", "rewrite-3"]

      refute Map.has_key?(changes, "on_receive")
    end
  end

  test "a step of any plugin in On send comes back to On send after down and up" do
    pipeline = insert_pipeline(%{tenant_id: create_tenant().id})
    store_flat(pipeline.id, @flat)
    run(:up)

    respond = %{
      "id" => "respond-1",
      "plugin" => "respond",
      "settings" => %{"status" => 418, "body" => "short and stout"}
    }

    %{on_send: on_send} = row(pipeline.id)
    id = Ecto.UUID.dump!(pipeline.id)
    Repo.query!("UPDATE pipelines SET on_send = $1 WHERE id = $2", [on_send ++ [respond], id])

    run(:down)
    %{steps: steps} = row(pipeline.id)
    assert %{"settings" => %{"direction" => "response"}} = List.last(steps)

    run(:up)
    %{on_receive: on_receive, on_send: on_send} = row(pipeline.id)
    assert Enum.map(on_send, & &1["id"]) == ["rewrite-1", "rewrite-3", "respond-1"]
    refute Enum.any?(on_receive, &(&1["id"] == "respond-1"))
    refute Map.has_key?(List.last(on_send)["settings"], "direction")
  end
end
