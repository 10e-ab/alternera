defmodule AlterneraProxy.Pipelines.FlowMigrationTest do
  @moduledoc """
  The migration that turns a pipeline's `on_receive`, `on_send` and
  `continue` into the sections `before`, `implementation` and `after`
  (spec 056 S1, contract case 16;
  `priv/repo/migrations/*_pipeline_before_implementation_after.exs`), on every row:

    * `continue: true` → Before `on_receive`, Implementation
      `[Continue]`, After `on_send`
    * `continue: false`, a site with an upstream (or no reverse site at
      all: the forward proxy always has one) → the same with `[Upstream]`
    * `continue: false`, an answer-only site → Implementation
      `on_receive`, After `on_send`

  It runs the migration's data step on rows stored in the old shape: the
  three old columns are given back to `pipelines` for the test's own
  transaction (the sandbox rolls the DDL back with the rows), and the
  result is compared with `Flow.from_legacy/3`, which import and the
  version reader share. A stored version keeps its old shape and reads
  through the same conversion.

  The migration writes the node forms of its day (a pivot as
  `"plugin" => "continue"`); a later one (`*_pipeline_node_types.exs`)
  rewrites them, so the rows are read through that one's node conversion,
  as a database migrated from then reads today.
  """
  # async: false — the data step updates every row of `pipelines`, not
  # only this test's, and the DDL locks the table.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Repo

  @migration_file Path.wildcard("priv/repo/migrations/*_pipeline_before_implementation_after.exs")
                  |> List.first()

  if @migration_file, do: Code.require_file(@migration_file)

  @migration AlterneraProxy.Repo.Migrations.PipelineBeforeImplementationAfter

  @node_types_file Path.wildcard("priv/repo/migrations/*_pipeline_node_types.exs")
                   |> List.first()

  Code.require_file(@node_types_file)

  @node_types AlterneraProxy.Repo.Migrations.PipelineNodeTypes

  @recv [
    %{
      "id" => "rewrite-1",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Q" => "1"}}]}
    }
  ]

  @send [
    %{
      "id" => "rewrite-2",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-R" => "1"}}]}
    }
  ]

  @empty_sections ~s("before" = '[]'::jsonb, "implementation" = '[]'::jsonb, "after" = '[]'::jsonb)

  setup do
    assert @migration_file, "the pipeline_before_implementation_after migration is missing"

    Repo.query!("""
    ALTER TABLE pipelines
      ADD COLUMN on_receive jsonb NOT NULL DEFAULT '[]'::jsonb,
      ADD COLUMN on_send jsonb NOT NULL DEFAULT '[]'::jsonb,
      ADD COLUMN continue boolean NOT NULL DEFAULT false
    """)

    :ok
  end

  defp store_legacy(pipeline_id, continue?) do
    Repo.query!(
      "UPDATE pipelines SET on_receive = $1, on_send = $2, continue = $3, #{@empty_sections} WHERE id = $4",
      [@recv, @send, continue?, Ecto.UUID.dump!(pipeline_id)]
    )
  end

  # The stored sections, string-keyed, without On error.
  defp stored(pipeline_id) do
    %{rows: [[before, implementation, after_nodes]]} =
      Repo.query!(
        ~s(SELECT "before", "implementation", "after" FROM pipelines WHERE id = $1),
        [Ecto.UUID.dump!(pipeline_id)]
      )

    %{"before" => before, "implementation" => implementation, "after" => after_nodes}
    |> Map.new(fn {section, nodes} -> {section, @node_types.nodes(nodes, :up, :stored)} end)
  end

  defp expected(legacy, upstream?),
    do: legacy |> Flow.from_legacy(upstream?) |> Map.delete("on_error")

  defp ids(nodes), do: Enum.map(nodes, & &1["id"])

  defp legacy(continue?),
    do: %{"on_receive" => @recv, "on_send" => @send, "continue" => continue?}

  defp answer_only_site(tenant, hostname) do
    site_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO reverse_sites (id, tenant_id, name, enabled, host_header_policy, forward_headers,
                                 inserted_at, updated_at)
      VALUES ($1, $2, $3, true, 'preserve', true, now(), now())
      """,
      [Ecto.UUID.dump!(site_id), Ecto.UUID.dump!(tenant.id), "site-#{hostname}"]
    )

    Repo.query!(
      """
      INSERT INTO reverse_site_hostnames (id, reverse_site_id, tenant_id, hostname, inserted_at, updated_at)
      VALUES ($1, $2, $3, $4, now(), now())
      """,
      [
        Ecto.UUID.dump!(Ecto.UUID.generate()),
        Ecto.UUID.dump!(site_id),
        Ecto.UUID.dump!(tenant.id),
        hostname
      ]
    )
  end

  test "continue: true gets a Continue as Implementation" do
    tenant = create_tenant()
    pipeline = insert_pipeline(%{tenant_id: tenant.id, host_pattern: "api.example.com"})
    store_legacy(pipeline.id, true)

    @migration.convert_pipelines(Repo)

    assert stored(pipeline.id) == expected(legacy(true), true)

    assert %{
             "before" => [%{"id" => "rewrite-1"}],
             "implementation" => [%{"id" => "continue"}],
             "after" => [%{"id" => "rewrite-2"}]
           } =
             stored(pipeline.id)
  end

  test "a step of a plugin this installation does not have is carried over as stored" do
    tenant = create_tenant()
    pipeline = insert_pipeline(%{tenant_id: tenant.id, host_pattern: "api.example.com"})

    retired = %{
      "id" => "retired-1",
      "plugin" => "retired_plugin",
      "settings" => %{"anything" => ["kept", 1]},
      "on_error" => "continue"
    }

    Repo.query!(
      "UPDATE pipelines SET on_receive = $1, on_send = $2, continue = $3, #{@empty_sections} WHERE id = $4",
      [[retired | @recv], @send, true, Ecto.UUID.dump!(pipeline.id)]
    )

    @migration.convert_pipelines(Repo)

    # The conversion moves nodes between sections and reads no plugin, so
    # an unknown one is kept exactly as stored, for the editor to show as
    # unavailable.
    assert %{"before" => [^retired | _rest], "implementation" => [%{"type" => "continue"}]} =
             stored(pipeline.id)
  end

  test "continue: false with an upstream (no reverse site: the forward proxy) gets an Upstream" do
    tenant = create_tenant()
    pipeline = insert_pipeline(%{tenant_id: tenant.id, host_pattern: "api.example.com"})
    store_legacy(pipeline.id, false)

    @migration.convert_pipelines(Repo)

    assert stored(pipeline.id) == expected(legacy(false), true)
    assert %{"implementation" => [%{"type" => "upstream"}]} = stored(pipeline.id)
  end

  test "continue: false on an answer-only site: on_receive is the implementation" do
    tenant = create_tenant()
    answer_only_site(tenant, "alternera-api.example.test")

    pipeline =
      insert_pipeline(%{tenant_id: tenant.id, host_pattern: "alternera-api.example.test"})

    store_legacy(pipeline.id, false)

    @migration.convert_pipelines(Repo)

    assert stored(pipeline.id) == expected(legacy(false), false)

    assert %{"before" => [], "implementation" => impl, "after" => after_nodes} =
             stored(pipeline.id)

    assert ids(impl) == ["rewrite-1"]
    assert ids(after_nodes) == ["rewrite-2"]
  end

  test "a called pipeline converts like any other: a call skips its pivot" do
    tenant = create_tenant()
    callee = insert_pipeline(%{tenant_id: tenant.id, host_pattern: "api.example.com"})
    caller = insert_pipeline(%{tenant_id: tenant.id, host_pattern: "api.example.com"})
    store_legacy(callee.id, true)

    call = %{"id" => "call-1", "plugin" => "call", "settings" => %{"pipeline_id" => callee.id}}

    Repo.query!(
      "UPDATE pipelines SET on_receive = $1, continue = true, #{@empty_sections} WHERE id = $2",
      [[call], Ecto.UUID.dump!(caller.id)]
    )

    @migration.convert_pipelines(Repo)

    assert stored(callee.id) == expected(legacy(true), true)

    assert %{"before" => [%{"id" => "call-1"}], "implementation" => [%{"id" => "continue"}]} =
             stored(caller.id)
  end

  test "an answer-only site of another tenant does not count" do
    tenant = create_tenant()
    other = create_tenant()
    answer_only_site(other, "shared.example.test")

    pipeline = insert_pipeline(%{tenant_id: tenant.id, host_pattern: "shared.example.test"})
    store_legacy(pipeline.id, false)

    @migration.convert_pipelines(Repo)

    assert %{"implementation" => [%{"type" => "upstream"}]} = stored(pipeline.id)
  end

  test "a pipeline that already has sections is left as it is" do
    tenant = create_tenant()
    pipeline = insert_pipeline(%{tenant_id: tenant.id, host_pattern: "api.example.com"})

    Repo.query!(
      ~s(UPDATE pipelines SET "implementation" = $1, on_receive = $2 WHERE id = $3),
      [[%{"id" => "next", "type" => "continue"}], @recv, Ecto.UUID.dump!(pipeline.id)]
    )

    @migration.convert_pipelines(Repo)

    assert %{"before" => [], "implementation" => [%{"id" => "next"}]} = stored(pipeline.id)
  end

  test "down joins the sections back into the old columns" do
    tenant = create_tenant()
    pipeline = insert_pipeline(%{tenant_id: tenant.id, host_pattern: "api.example.com"})
    store_legacy(pipeline.id, true)
    @migration.convert_pipelines(Repo)

    @migration.join_pipelines(Repo)

    %{rows: [[on_receive, on_send, continue?]]} =
      Repo.query!("SELECT on_receive, on_send, continue FROM pipelines WHERE id = $1", [
        Ecto.UUID.dump!(pipeline.id)
      ])

    assert {on_receive, on_send, continue?} == {@recv, @send, true}
  end

  test "a stored version in the old shape reads through the conversion" do
    changes = %{"on_receive" => @recv, "on_send" => @send, "continue" => true, "name" => "v1"}
    converted = Flow.version_changes(changes, true)

    assert Map.take(converted, ~w(before implementation after)) == expected(legacy(true), true)
    refute Map.has_key?(converted, "on_receive")
  end
end
