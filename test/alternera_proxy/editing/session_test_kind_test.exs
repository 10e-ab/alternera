defmodule AlterneraProxy.Editing.SessionTestKindTest do
  @moduledoc """
  The editing session of a test (feature 055, phase 4): the same process
  as a pipeline's, with `Editing.Kinds.Test` for reading, checking and
  saving. Two clients, the draft row, a save through the test's own
  `:update` with `expected_updated_at`, outside writes heard on
  `"tests:<tenant>"`, a new test created, and who may edit.
  """

  # async: false — sessions are registered in the application-wide
  # registry and started under its supervisor, and a session hears test
  # writes on the tenant's PubSub topic.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Draft
  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.Testing.Test

  setup do
    tenant = create_tenant(%{name: "Test editing #{System.unique_integer([:positive])}"})
    admin = create_user(%{name: "Ada"})
    create_membership(admin, tenant, "tenant_admin")
    tester = create_user(%{name: "Tess"})
    create_membership(tester, tenant, "test_admin")
    viewer = create_user(%{name: "Vic"})
    create_membership(viewer, tenant, "log_viewer")

    rec =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Orders mock",
        type: :mock,
        enabled: true,
        priority: 100,
        status_code: 200,
        response_text_body: "{}",
        response_headers: %{"content-type" => "application/json"},
        conditions: %{"item_0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
      })
      |> Ash.create!(actor: admin, tenant: tenant.id)

    key = Sessions.key(tenant.id, :test, rec.id)
    {:ok, session} = Sessions.open(key, idle_ms: 60_000)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    %{
      tenant: tenant,
      admin: admin,
      tester: tester,
      viewer: viewer,
      rec: rec,
      key: key,
      session: session
    }
  end

  defp stored(ctx),
    do: Ash.get!(Test, ctx.rec.id, actor: SystemActor.new(), tenant: ctx.tenant.id)

  defp draft(ctx) do
    Draft
    |> Ash.Query.for_read(:by_key, %{kind: :test, document_id: ctx.rec.id})
    |> Ash.read_one!(actor: SystemActor.new(), tenant: ctx.tenant.id)
  end

  defp join_elsewhere(ctx, actor, opts \\ []) do
    parent = self()

    task =
      Task.async(fn ->
        result = Session.join(ctx.session, actor, opts)
        send(parent, {:joined, self(), result})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:joined, pid, result}, 2_000
    on_exit(fn -> send(task.pid, :stop) end)
    {pid, result}
  end

  test "two clients: an op reaches the draft, a save writes the test with its stale guard", ctx do
    {:ok, a, snap} = Session.join(ctx.session, ctx.admin)
    assert snap.document["name"] == "Orders mock"
    [row] = snap.document["response_headers"]

    {_b, {:ok, _b_id, _snap}} = join_elsewhere(ctx, ctx.tester)

    {:ok, _rev} =
      Session.apply(ctx.session, a, %{
        "type" => "set_field",
        "field" => "status_code",
        "value" => 404
      })

    {:ok, _rev} =
      Session.apply(ctx.session, a, %{
        "type" => "set_header",
        "id" => row["id"],
        "field" => "value",
        "value" => "text/plain"
      })

    assert draft(ctx).document["status_code"] == 404
    assert %{changes: changes} = Session.snapshot(ctx.session)

    assert Enum.any?(
             changes,
             &(&1.node == "meta" and &1.field == "status_code" and &1.by == ["Ada"])
           )

    assert {:ok, %{test_id: id, document_id: id, created: false}} = Session.commit(ctx.session, a)
    assert id == ctx.rec.id
    saved = stored(ctx)
    assert saved.status_code == 404
    assert saved.response_headers == %{"content-type" => "text/plain"}
    # The stored shape of the conditions is kept.
    assert saved.conditions == %{
             "item_0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}
           }

    refute draft(ctx).dirty
  end

  test "a write outside the session diverges a dirty draft; Take theirs follows it", ctx do
    {:ok, a, _snap} = Session.join(ctx.session, ctx.admin)

    {:ok, _} =
      Session.apply(ctx.session, a, %{"type" => "set_field", "field" => "name", "value" => "Mine"})

    ctx.rec
    |> Ash.Changeset.for_update(:update, %{name: "Theirs"},
      actor: ctx.admin,
      tenant: ctx.tenant.id
    )
    |> Ash.update!()

    _ = :sys.get_state(ctx.session)
    assert %{diverged: %{}} = Session.snapshot(ctx.session)
    assert {:error, {:base_moved, _info}} = Session.commit(ctx.session, a)

    {:ok, snap} = Session.resolve_divergence(ctx.session, a, :take_theirs)
    assert snap.document["name"] == "Theirs"
    assert snap.diverged == nil
  end

  test "a clean draft follows an outside write quietly", ctx do
    {:ok, _a, _snap} = Session.join(ctx.session, ctx.admin)

    ctx.rec
    |> Ash.Changeset.for_update(:update, %{name: "Renamed elsewhere"},
      actor: ctx.admin,
      tenant: ctx.tenant.id
    )
    |> Ash.update!()

    _ = :sys.get_state(ctx.session)
    assert Session.snapshot(ctx.session).document["name"] == "Renamed elsewhere"
  end

  test "destroying the test ends the session", ctx do
    {:ok, _a, _snap} = Session.join(ctx.session, ctx.admin)
    ref = Process.monitor(ctx.session)
    Ash.destroy!(ctx.rec, actor: ctx.admin, tenant: ctx.tenant.id)
    assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 2_000
  end

  test "a new test is created on commit, and the session ends", ctx do
    key = Sessions.new_key(ctx.tenant.id, :test)

    {:ok, session} =
      Sessions.open(key,
        idle_ms: 60_000,
        seed: %{name: "New one", type: :mock, status_code: 201, enabled: true, priority: 100}
      )

    {:ok, a, snap} = Session.join(session, ctx.admin)
    assert snap.document["status_code"] == 201

    {:ok, _} =
      Session.apply(session, a, %{
        "type" => "add_header",
        "row" => %{"name" => "x-new", "value" => "1"}
      })

    assert {:ok, %{created: true, test_id: id}} = Session.commit(session, a)
    created = Ash.get!(Test, id, actor: SystemActor.new(), tenant: ctx.tenant.id)
    assert created.name == "New one"
    assert created.response_headers == %{"x-new" => "1"}
  end

  test "an invalid header name refuses the save and shows in the live check", ctx do
    {:ok, a, _snap} = Session.join(ctx.session, ctx.admin)

    {:ok, _} =
      Session.apply(ctx.session, a, %{
        "type" => "add_header",
        "row" => %{"name" => "bad name", "value" => "1"}
      })

    assert %{errors: errors} = Session.snapshot(ctx.session)
    assert [message] = errors |> Map.values() |> List.flatten()
    assert message =~ "bad name"

    assert {:error, %Ash.Error.Invalid{}} = Session.commit(ctx.session, a)
  end

  test "who may edit: a test admin may, a log viewer watches", ctx do
    {_pid, result} = join_elsewhere(ctx, ctx.tester)
    assert {:ok, _id, _snap} = result

    {_pid, result} = join_elsewhere(ctx, ctx.viewer)
    assert {:error, :denied} = result

    {_pid, result} = join_elsewhere(ctx, ctx.viewer, mode: :watch)
    assert {:ok, _id, _snap} = result
  end

  test "typing on a response header row shows on the client", ctx do
    {:ok, a, snap} = Session.join(ctx.session, ctx.admin)
    [row] = snap.document["response_headers"]

    {:ok, _} =
      Session.apply(ctx.session, a, %{
        "type" => "set_header",
        "id" => row["id"],
        "field" => "value",
        "value" => "x"
      })

    client = Enum.find(Session.snapshot(ctx.session).clients, &(&1.id == a))
    assert client.typing == %{node: row["id"], field: "header"}
  end
end
