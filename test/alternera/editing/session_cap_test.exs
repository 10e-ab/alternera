defmodule Alternera.Editing.SessionCapTest do
  @moduledoc """
  The `:collaborative_editing` gate: without it a session takes one
  editing user and any number of watchers.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use Alternera.DataCase, async: true

  import Alternera.EditingSessionHelpers

  alias Alternera.Editing.Participant
  alias Alternera.Editing.Session
  alias Alternera.Licensing
  alias Alternera.SystemActor

  setup do
    setup_session()
  end

  defp gate(on?) do
    Licensing.put_test_override(
      :features,
      Map.new(Licensing.configured_features()) |> Map.put(:collaborative_editing, on?)
    )
  end

  defp remote_row(ctx, attrs) do
    Participant
    |> Ash.Changeset.for_create(
      :upsert,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          kind: :pipeline,
          document_id: ctx.pipeline.id,
          participant_id: "lv:remote",
          instance_id: "another-instance",
          name: "Rita",
          participant_kind: :user,
          mode: :edit,
          last_seen: DateTime.utc_now()
        },
        attrs
      ),
      actor: SystemActor.new(),
      tenant: ctx.tenant.id
    )
    |> Ash.create!()
  end

  test "without the gate a second editing user is refused with who edits, and may watch", ctx do
    gate(false)
    {_pid, _a, _snap} = join_as(ctx.session, ctx.ada, :a)

    log =
      warnings(fn ->
        assert {_pid, {:error, {:editor_cap, ["Ada"]}}} = join_as(ctx.session, ctx.bob, :b)
      end)

    assert log =~ "refused"
    assert {_pid, _b, snap} = join_as(ctx.session, ctx.bob, :b, mode: :watch)
    assert Enum.map(snap.participants, &{&1.name, &1.mode}) == [{"Ada", :edit}, {"Bob", :watch}]
  end

  test "the same user may edit from a second tab", ctx do
    gate(false)
    {_pid, _a, _snap} = join_as(ctx.session, ctx.ada, :a)
    assert {_pid, _a2, _snap} = join_as(ctx.session, ctx.ada, :a2)
  end

  test "once the editor leaves, someone else may edit", ctx do
    gate(false)
    {_pid, a, _snap} = join_as(ctx.session, ctx.ada, :a)
    :ok = Session.leave(ctx.session, a)
    assert {_pid, _b, _snap} = join_as(ctx.session, ctx.bob, :b)
  end

  test "with the gate there is no limit; a lapse throws nobody out", ctx do
    gate(true)
    carl = create_admin(ctx)
    {_pid, _a, _snap} = join_as(ctx.session, ctx.ada, :a)
    {_pid, b, _snap} = join_as(ctx.session, ctx.bob, :b)

    gate(false)
    warnings(fn -> assert {_pid, {:error, {:editor_cap, _}}} = join_as(ctx.session, carl, :c) end)
    assert {:ok, _rev} = Session.apply(ctx.session, b, set_tag("description", "still here"))
  end

  test "an editor of another instance counts, unless its row is older than 90 s", ctx do
    gate(false)
    remote_row(ctx, %{})

    warnings(fn ->
      assert {_pid, {:error, {:editor_cap, ["Rita"]}}} = join_as(ctx.session, ctx.ada, :a)
    end)

    remote_row(ctx, %{last_seen: DateTime.add(DateTime.utc_now(), -91)})
    assert {_pid, _a, _snap} = join_as(ctx.session, ctx.ada, :a)
  end

  defp create_admin(ctx) do
    user = Alternera.TestHelpers.create_user(%{name: "Carl"})
    Alternera.TestHelpers.create_membership(user, ctx.tenant, "tenant_admin")
    user
  end
end
