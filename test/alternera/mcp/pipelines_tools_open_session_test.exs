defmodule Alternera.Mcp.PipelinesToolsOpenSessionTest do
  @moduledoc """
  `update_pipeline` while the pipeline's draft has people in it: refused
  with `editing_session_open` naming them, unless `force: true`, which
  saves and shows the open drafts the pipeline changed.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use Alternera.DataCase, async: true

  import Alternera.EditingSessionHelpers

  alias Alternera.Editing.Participant
  alias Alternera.Editing.Session
  alias Alternera.Mcp.PipelinesTools
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SystemActor

  defp save(ctx, extra \\ %{}) do
    actor = Alternera.TestHelpers.with_api_key(ctx.bob, :tenant_admin)

    PipelinesTools
    |> Ash.ActionInput.for_action(
      :update_pipeline,
      Map.merge(%{pipeline_id: ctx.pipeline.id, name: "Renamed"}, extra),
      actor: actor,
      tenant: ctx.tenant.id
    )
    |> Ash.run_action()
  end

  defp stored_name(ctx),
    do:
      Pipeline
      |> Ash.get!(ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)
      |> Map.fetch!(:name)

  test "refused while a participant is in the draft, naming who, and nothing is written" do
    ctx = setup_session()
    {_pid, _a, _snap} = join_as(ctx.session, ctx.ada, :a)

    warnings(fn ->
      assert {:error, error} = save(ctx)
      message = Exception.message(error)
      assert message =~ "editing_session_open"
      assert message =~ "Ada"
      assert message =~ "join_editing_session"
    end)

    assert stored_name(ctx) == ctx.pipeline.name
  end

  test "refused for a live row of another instance" do
    ctx = setup_session()
    # No local session participants: the session is running but empty.
    Participant
    |> Ash.Changeset.for_create(:upsert, %{
      tenant_id: ctx.tenant.id,
      kind: :pipeline,
      document_id: ctx.pipeline.id,
      participant_id: "lv:remote-1",
      instance_id: "other-instance",
      name: "Remote Rita",
      participant_kind: :user,
      mode: :edit,
      last_seen: DateTime.utc_now()
    })
    |> Ash.create!(actor: SystemActor.new(), tenant: ctx.tenant.id)

    assert {:error, error} = save(ctx)
    assert Exception.message(error) =~ "Remote Rita"
    assert stored_name(ctx) == ctx.pipeline.name
  end

  test "force saves, and the open draft shows the pipeline changed" do
    ctx = setup_session()
    {_pid, a, _snap} = join_as(ctx.session, ctx.ada, :a)

    {:ok, 1} =
      Session.apply(ctx.session, a, set_tag("description", "unsaved"))

    assert {:ok, %{name: "Renamed"}} = save(ctx, %{force: true})
    assert stored_name(ctx) == "Renamed"
    assert_receive {:a, {:editing, _, {:diverged, _}}}, 2_000
  end

  test "saves as before with no session, or a session nobody is in" do
    ctx = setup_session()
    assert {:ok, %{name: "Renamed"}} = save(ctx)

    ctx = setup_session()
    {_pid, a, _snap} = join_as(ctx.session, ctx.ada, :a)
    :ok = Session.leave(ctx.session, a)
    assert {:ok, %{name: "Renamed"}} = save(ctx)
  end

  describe "a draft only the saving user is in" do
    test "with no unsaved changes, the save goes through and the draft takes it" do
      ctx = setup_session()
      {_pid, _b, _snap} = join_as(ctx.session, ctx.bob, :b)

      assert {:ok, %{name: "Renamed"}} = save(ctx)
      assert stored_name(ctx) == "Renamed"
      assert_receive {:b, {:editing, _, {:resync, %{document: %{"name" => "Renamed"}}}}}, 2_000
    end

    test "with unsaved changes, it is refused" do
      ctx = setup_session()
      {_pid, b, _snap} = join_as(ctx.session, ctx.bob, :b)
      {:ok, 1} = Session.apply(ctx.session, b, set_tag("description", "unsaved"))

      warnings(fn ->
        assert {:error, error} = save(ctx)
        assert Exception.message(error) =~ "editing_session_open"
      end)

      assert stored_name(ctx) == ctx.pipeline.name
    end

    test "with its edits undone, the save goes through and the draft takes it" do
      ctx = setup_session()
      {_pid, b, _snap} = join_as(ctx.session, ctx.bob, :b)
      {:ok, 1} = Session.apply(ctx.session, b, set_tag("description", "unsaved"))
      {:ok, 2} = Session.apply(ctx.session, b, set_tag("description", ctx.pipeline.description))

      assert {:ok, %{name: "Renamed"}} = save(ctx)
      assert stored_name(ctx) == "Renamed"
      assert_receive {:b, {:editing, _, {:resync, %{document: %{"name" => "Renamed"}}}}}, 2_000
    end

    test "with someone else in it too, it is refused" do
      ctx = setup_session()
      {_pid, _b, _snap} = join_as(ctx.session, ctx.bob, :b)
      {_pid, _a, _snap} = join_as(ctx.session, ctx.ada, :a)

      warnings(fn ->
        assert {:error, error} = save(ctx)
        assert Exception.message(error) =~ "Ada"
      end)

      assert stored_name(ctx) == ctx.pipeline.name
    end
  end
end
