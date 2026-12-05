defmodule Alternera.Editing.SessionApiDefinitionKindTest do
  @moduledoc """
  The editing session of an API definition (`Editing.Kinds.ApiDefinition`):
  the YAML text and the settings in a shared draft, a save through the
  definition's own `:update` with `expected_updated_at`, outside writes
  heard on `ApiDefinitions.change_topic/1`, and who may edit.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.SystemActor

  @source """
  openapi: 3.1.0
  info: {title: Shop, version: "1"}
  paths: {}
  """

  setup do
    tenant = create_tenant(%{name: "API editing #{System.unique_integer([:positive])}"})
    admin = create_user(%{name: "Ada"})
    create_membership(admin, tenant, "tenant_admin")
    viewer = create_user(%{name: "Vic"})
    create_membership(viewer, tenant, "log_viewer")

    {:ok, rec} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: ["shop.example.com"],
          source: @source
        },
        actor: admin,
        tenant: tenant.id
      )

    key = Sessions.key(tenant.id, :api_definition, rec.id)
    {:ok, session} = Sessions.open(key, idle_ms: 60_000)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    %{tenant: tenant, admin: admin, viewer: viewer, rec: rec, session: session}
  end

  defp stored(ctx),
    do: Ash.get!(ApiDefinition, ctx.rec.id, actor: SystemActor.new(), tenant: ctx.tenant.id)

  test "the text and a label in the draft; a save writes them with the stale guard", ctx do
    {:ok, a, snap} = Session.join(ctx.session, ctx.admin)
    assert snap.document["source"] == @source
    assert snap.document["hosts"] == ["shop.example.com"]

    text = String.replace(@source, "paths: {}", "# kept\npaths: {}")

    {:ok, _rev} =
      Session.apply(ctx.session, a, %{"type" => "set_field", "field" => "source", "value" => text})

    {:ok, _rev} =
      Session.apply(ctx.session, a, %{"type" => "set_label", "key" => "team", "value" => "shop"})

    changes = Session.snapshot(ctx.session).changes
    assert Enum.any?(changes, &(&1.node == "meta" and &1.field == "source" and &1.by == ["Ada"]))
    assert Enum.any?(changes, &(&1.node == "labels" and &1.field == "team"))

    assert {:ok, %{api_definition_id: id, created: false}} = Session.commit(ctx.session, a)
    assert id == ctx.rec.id

    saved = stored(ctx)
    assert saved.source == text
    assert saved.labels == %{"team" => "shop"}
    assert saved.revision == ctx.rec.revision + 1
  end

  test "text that is not YAML is marked as it is typed", ctx do
    {:ok, a, _snap} = Session.join(ctx.session, ctx.admin)

    {:ok, _rev} =
      Session.apply(ctx.session, a, %{
        "type" => "set_field",
        "field" => "source",
        "value" => "openapi: [3.1.0\n"
      })

    _ = :sys.get_state(ctx.session)
    assert %{"source" => [message]} = Session.snapshot(ctx.session).errors
    assert message =~ "not YAML"
  end

  test "a save elsewhere diverges a dirty draft; a clean one follows it", ctx do
    {:ok, a, _snap} = Session.join(ctx.session, ctx.admin)

    {:ok, _rev} =
      Session.apply(ctx.session, a, %{
        "type" => "set_field",
        "field" => "description",
        "value" => "Mine"
      })

    {:ok, _theirs} =
      ApiDefinition.update(ctx.rec, %{description: "Theirs"},
        actor: ctx.admin,
        tenant: ctx.tenant.id
      )

    _ = :sys.get_state(ctx.session)
    assert %{diverged: %{}} = Session.snapshot(ctx.session)
    assert {:error, {:base_moved, _info}} = Session.commit(ctx.session, a)

    {:ok, snap} = Session.resolve_divergence(ctx.session, a, :take_theirs)
    assert snap.document["description"] == "Theirs"

    {:ok, _again} =
      ApiDefinition.update(stored(ctx), %{description: "Again"},
        actor: ctx.admin,
        tenant: ctx.tenant.id
      )

    _ = :sys.get_state(ctx.session)
    assert Session.snapshot(ctx.session).document["description"] == "Again"
  end

  test "deleting the definition ends the session", ctx do
    {:ok, _a, _snap} = Session.join(ctx.session, ctx.admin)
    ref = Process.monitor(ctx.session)
    Ash.destroy!(ctx.rec, actor: ctx.admin, tenant: ctx.tenant.id)
    assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 2_000
  end

  test "a log viewer may watch but not edit", ctx do
    assert {:error, :denied} = Session.join(ctx.session, ctx.viewer, mode: :edit)
    assert {:ok, _id, _snap} = Session.join(ctx.session, ctx.viewer, mode: :watch)
  end
end
