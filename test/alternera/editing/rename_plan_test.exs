defmodule Alternera.Editing.RenamePlanTest do
  @moduledoc """
  Renaming a pipeline's input parameters across the pipelines that call it
  (`Editing.RenamePlan`, `Editing.RenameApply`): which parameters a save
  renames, the plan of the callers' Call steps, a save that updates the
  callers in the same transaction or none of them, and a caller's open
  draft that takes the rename along.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Editing.Draft
  alias Alternera.Editing.RenameApply
  alias Alternera.Editing.RenamePlan
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Editing.StepRename
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SystemActor

  defp param(name, type \\ "text"),
    do: %{"name" => name, "type" => type, "kind" => "input", "required" => false}

  describe "parameter_renames/2" do
    test "an entry renamed in its place is a rename" do
      assert RenamePlan.parameter_renames([param("a"), param("b")], [param("a"), param("c")]) ==
               [{"b", "c"}]
    end

    test "a removed, added, retyped or swapped entry is not" do
      assert RenamePlan.parameter_renames([param("a"), param("b")], [param("b")]) == []
      assert RenamePlan.parameter_renames([param("a")], [param("a"), param("b")]) == []
      assert RenamePlan.parameter_renames([param("a")], [param("b", "number")]) == []

      assert RenamePlan.parameter_renames([param("a"), param("b")], [param("b"), param("a")]) ==
               []
    end

    test "an invalid new name and a name given to a new entry are not" do
      assert RenamePlan.parameter_renames([param("a")], [param("1x")]) == []
      assert RenamePlan.parameter_renames([param("")], [param("region")]) == []
    end

    test "each kind by itself: an inner parameter is no input" do
      inner = &Map.put(param(&1), "kind", "inner")
      assert RenamePlan.parameter_renames([inner.("a")], [inner.("b")]) == []
      assert RenamePlan.parameter_renames([inner.("a")], [inner.("b")], "inner") == [{"a", "b"}]

      assert RenamePlan.own_renames([param("a"), inner.("b")], [param("x"), inner.("y")]) ==
               [{"a", "x"}, {"b", "y"}]
    end
  end

  setup do
    tenant = create_tenant(%{name: "Rename #{System.unique_integer([:positive])}"})
    admin = create_user(%{name: "Ada"})
    create_membership(admin, tenant, "tenant_admin")

    callee =
      create_pipeline!(admin, tenant, "Lookup", %{
        parameters: [param("part_no")],
        before: [
          %{
            "id" => "seen",
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [%{"type" => "headers", "set" => %{"x-part" => "${input.part_no}"}}]
            }
          }
        ]
      })

    caller =
      create_pipeline!(admin, tenant, "Orders", %{
        before: [
          %{
            "id" => "lookup",
            "plugin" => "call",
            "settings" => %{
              "pipeline_id" => to_string(callee.id),
              "inputs" => [%{"name" => "part_no", "value" => "42"}]
            }
          }
        ]
      })

    %{tenant: tenant, admin: admin, callee: callee, caller: caller}
  end

  defp create_pipeline!(actor, tenant, name, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "#{name} #{System.unique_integer([:positive])}",
          host_pattern: "#{String.downcase(name)}.example.com"
        },
        attrs
      )
    )
    |> Ash.create!(actor: actor)
  end

  defp reload(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, actor: SystemActor.new(), tenant: tenant.id)

  defp passed(pipeline) do
    [%{"settings" => %{"inputs" => inputs}}] = pipeline.before
    Enum.map(inputs, & &1["name"])
  end

  defp open(pipeline, tenant) do
    key = Sessions.key(tenant.id, :pipeline, pipeline.id)
    {:ok, session} = Sessions.open(key, idle_ms: 60_000)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {key, session}
  end

  # The parameter renamed as the editors rename it: the list, then the
  # pipeline's own reads (`StepRename.input_ops/3`).
  defp rename_part(session, participant) do
    {:ok, _rev} =
      Session.apply(session, participant, %{
        "type" => "set_parameters",
        "parameters" => [param("part")]
      })

    doc = :sys.get_state(session).document

    for op <- StepRename.input_ops(doc, "part_no", "part"),
        do: {:ok, _rev} = Session.apply(session, participant, op)
  end

  describe "plan/3" do
    test "names each caller with its Call steps renamed", ctx do
      assert {:ok, [item]} = RenamePlan.plan(ctx.callee, [{:input, "part_no", "part"}])
      assert item.id == to_string(ctx.caller.id)
      assert item.draft == nil
      assert [%{form: :call_input, node: "lookup"}] = item.stored.sites

      assert [%{"settings" => %{"inputs" => [%{"name" => "part", "value" => "42"}]}}] =
               item.stored.renamed.before
    end

    test "a caller calling it by name and a Script caller", ctx do
      create_pipeline!(ctx.admin, ctx.tenant, "Script", %{
        before: [
          %{
            "id" => "lua",
            "plugin" => "script",
            "settings" => %{
              "language" => "lua",
              "source" => "pipeline.call(#{inspect(ctx.callee.name)}, {part_no = 1})\nreturn nil"
            }
          }
        ]
      })

      assert {:ok, items} = RenamePlan.plan(ctx.callee, [{:input, "part_no", "part"}])
      script = Enum.find(items, &(&1.stored == nil))
      assert [note] = script.notes
      assert note =~ "Step lua calls this pipeline from its script"
    end

    test "no renames, no plan; a pipeline nobody calls, no items", ctx do
      assert {:ok, []} = RenamePlan.plan(ctx.callee, [])
      assert {:ok, []} = RenamePlan.plan(ctx.caller, [{:input, "part_no", "part"}])
    end
  end

  describe "a save with the callers' writes" do
    test "renames the callee's own reads and its callers in one save", ctx do
      {_key, session} = open(ctx.callee, ctx.tenant)
      {:ok, participant, _} = Session.join(session, ctx.admin)

      rename_part(session, participant)

      {:ok, items} = RenamePlan.plan(ctx.callee, [{:input, "part_no", "part"}])

      writes =
        RenameApply.writes(
          items,
          %{to_string(ctx.caller.id) => %{update?: true, carry?: true}},
          ctx.tenant.id,
          actor: ctx.admin,
          by: "Ada"
        )

      assert {:ok, _info} = Session.commit(session, participant, with: writes)
      assert passed(reload(ctx.caller, ctx.tenant)) == ["part"]
      assert [%{"name" => "part"}] = reload(ctx.callee, ctx.tenant).parameters
    end

    test "a caller that moved since the plan rolls the whole save back", ctx do
      {_key, session} = open(ctx.callee, ctx.tenant)
      {:ok, participant, _} = Session.join(session, ctx.admin)
      rename_part(session, participant)

      {:ok, items} = RenamePlan.plan(ctx.callee, [{:input, "part_no", "part"}])

      # Someone saves the caller in between.
      ctx.caller
      |> Ash.Changeset.for_update(:update, %{description: "moved"})
      |> Ash.update!(actor: ctx.admin)

      writes =
        RenameApply.writes(
          items,
          %{to_string(ctx.caller.id) => %{update?: true, carry?: false}},
          ctx.tenant.id,
          actor: ctx.admin,
          by: "Ada"
        )

      assert {:error, {:with, 0, {:pipeline, _id, _error}}} =
               Session.commit(session, participant, with: writes)

      assert [%{"name" => "part_no"}] = reload(ctx.callee, ctx.tenant).parameters
      assert passed(reload(ctx.caller, ctx.tenant)) == ["part_no"]
    end

    test "a No leaves the caller as it was", ctx do
      {_key, session} = open(ctx.callee, ctx.tenant)
      {:ok, participant, _} = Session.join(session, ctx.admin)
      rename_part(session, participant)
      {:ok, items} = RenamePlan.plan(ctx.callee, [{:input, "part_no", "part"}])

      writes =
        RenameApply.writes(
          items,
          %{to_string(ctx.caller.id) => %{update?: false, carry?: false}},
          ctx.tenant.id,
          actor: ctx.admin,
          by: "Ada"
        )

      assert writes == []
      assert {:ok, _info} = Session.commit(session, participant, with: writes)
      assert passed(reload(ctx.caller, ctx.tenant)) == ["part_no"]
    end
  end

  describe "a caller's open draft" do
    test "takes the rename along, moves onto the saved version and keeps its edits", ctx do
      {client_ref, caller_session} = open(ctx.caller, ctx.tenant)
      {:ok, caller_participant, _} = Session.join(caller_session, ctx.admin)

      Session.apply(caller_session, caller_participant, %{
        "type" => "set_meta",
        "field" => "description",
        "value" => "unsaved"
      })

      {_key, session} = open(ctx.callee, ctx.tenant)
      {:ok, participant, _} = Session.join(session, ctx.admin)
      rename_part(session, participant)

      {:ok, [item]} = RenamePlan.plan(ctx.callee, [{:input, "part_no", "part"}])
      assert item.draft.document_id == to_string(ctx.caller.id)

      writes =
        RenameApply.writes(
          [item],
          %{to_string(ctx.caller.id) => %{update?: true, carry?: true}},
          ctx.tenant.id,
          actor: ctx.admin,
          by: "Ada",
          callee: ctx.callee.name,
          changes: [{:input, "part_no", "part"}]
        )

      assert {:ok, _info} = Session.commit(session, participant, with: writes)

      {:ok, row} = Sessions.draft(client_ref)
      stored = reload(ctx.caller, ctx.tenant)
      assert DateTime.compare(row.base_updated_at, stored.updated_at) == :eq
      assert row.dirty
      assert row.diverged_at == nil
      assert %{"description" => "unsaved"} = row.document
      assert [%{"settings" => %{"inputs" => [%{"name" => "part"}]}}] = row.document["before"]
      assert %{"type" => "rename_input", "by" => "Ada"} = List.last(row.log)

      # The caller's session takes the row when it hears of the save.
      snapshot =
        Enum.find_value(1..50, fn _ ->
          Process.sleep(20)
          snap = :sys.get_state(caller_session)
          if snap.rev == row.rev, do: snap
        end)

      assert snapshot, "the caller's session did not take the carried draft"
      assert snapshot.diverged == nil
      assert [%{"settings" => %{"inputs" => [%{"name" => "part"}]}}] = snapshot.document["before"]
    end

    test "is carried only for one who may write the pipeline it drafts", ctx do
      # A pipeline that calls the callee in its draft alone: the draft is
      # the only write the rename makes to it.
      other = create_pipeline!(ctx.admin, ctx.tenant, "Other", %{})
      {other_key, other_session} = open(other, ctx.tenant)
      {:ok, other_participant, _} = Session.join(other_session, ctx.admin)

      {:ok, _rev} =
        Session.apply(other_session, other_participant, %{
          "type" => "insert_node",
          "list" => "before",
          "node" => hd(ctx.caller.before)
        })

      viewer = create_user(%{name: "Vic"})
      create_membership(viewer, ctx.tenant, "log_viewer")

      {_key, session} = open(ctx.callee, ctx.tenant)
      {:ok, participant, _} = Session.join(session, ctx.admin)
      rename_part(session, participant)

      {:ok, items} = RenamePlan.plan(ctx.callee, [{:input, "part_no", "part"}])
      item = Enum.find(items, &(&1.id == to_string(other.id)))
      assert item.stored == nil

      writes =
        RenameApply.writes(
          [item],
          %{to_string(other.id) => %{update?: true, carry?: true}},
          ctx.tenant.id,
          actor: viewer,
          by: "Vic"
        )

      assert {:error, {:with, 0, {:draft, _id, :forbidden}}} =
               Session.commit(session, participant, with: writes)

      {:ok, row} = Sessions.draft(other_key)
      assert [%{"settings" => %{"inputs" => [%{"name" => "part_no"}]}}] = row.document["before"]
    end

    test "a pipeline not created yet: carried for one who may create it", ctx do
      document_id = "new:#{Ecto.UUID.generate()}"
      new_key = Sessions.key(ctx.tenant.id, :pipeline, document_id)
      {:ok, new_session} = Sessions.open(new_key, idle_ms: 60_000)

      on_exit(fn ->
        if pid = Sessions.lookup(new_key),
          do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
      end)

      {:ok, new_participant, _} = Session.join(new_session, ctx.admin)

      {:ok, _rev} =
        Session.apply(new_session, new_participant, %{
          "type" => "insert_node",
          "list" => "before",
          "node" => hd(ctx.caller.before)
        })

      viewer = create_user(%{name: "Vic"})
      create_membership(viewer, ctx.tenant, "log_viewer")

      {_key, session} = open(ctx.callee, ctx.tenant)
      {:ok, participant, _} = Session.join(session, ctx.admin)
      rename_part(session, participant)

      {:ok, items} = RenamePlan.plan(ctx.callee, [{:input, "part_no", "part"}])
      item = Enum.find(items, &(RenameApply.key(&1) == document_id))
      choices = %{document_id => %{update?: true, carry?: true}}

      as = fn actor, by ->
        RenameApply.writes([item], choices, ctx.tenant.id, actor: actor, by: by)
      end

      assert {:error, {:with, 0, {:draft, ^document_id, :forbidden}}} =
               Session.commit(session, participant, with: as.(viewer, "Vic"))

      assert {:ok, _info} = Session.commit(session, participant, with: as.(ctx.admin, "Ada"))
      {:ok, row} = Sessions.draft(new_key)
      assert [%{"settings" => %{"inputs" => [%{"name" => "part"}]}}] = row.document["before"]
    end

    test "unticked, the draft is left and diverges as after any outside save", ctx do
      {client_ref, caller_session} = open(ctx.caller, ctx.tenant)
      {:ok, caller_participant, _} = Session.join(caller_session, ctx.admin)

      Session.apply(caller_session, caller_participant, %{
        "type" => "set_meta",
        "field" => "description",
        "value" => "unsaved"
      })

      {_key, session} = open(ctx.callee, ctx.tenant)
      {:ok, participant, _} = Session.join(session, ctx.admin)
      rename_part(session, participant)
      {:ok, [item]} = RenamePlan.plan(ctx.callee, [{:input, "part_no", "part"}])

      writes =
        RenameApply.writes(
          [item],
          %{to_string(ctx.caller.id) => %{update?: true, carry?: false}},
          ctx.tenant.id,
          actor: ctx.admin,
          by: "Ada"
        )

      assert {:ok, _info} = Session.commit(session, participant, with: writes)

      {:ok, %Draft{} = row} = Sessions.draft(client_ref)
      assert [%{"settings" => %{"inputs" => [%{"name" => "part_no"}]}}] = row.document["before"]
    end
  end
end
