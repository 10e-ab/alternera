defmodule Alternera.Editing.RenamePlanWritesTest do
  @moduledoc """
  Renaming a variable or a store where a step writes it
  (`Editing.RenamePlan.write_renames/4`, `Editing.StepRename.write_follow/4`):
  the pipeline's own uses follow at once, and the plan names the other
  pipelines that use the old name, saying what it is not sure of: a reader
  that does not run with the edited pipeline, the values a store keeps
  under its old name.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Editing.RenameApply
  alias Alternera.Editing.RenamePlan
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Editing.StepRename
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SystemActor

  defp set_var(id, name),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|return req.headers["x-region"]|,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => name}}]
      }
    }

  defp respond(body),
    do: %{
      "id" => "answer",
      "plugin" => "respond",
      "settings" => %{"status" => 200, "body" => body}
    }

  defp put(store),
    do: %{
      "id" => "keep",
      "plugin" => "store",
      "settings" => %{"operation" => "put", "store" => store, "key" => "${path}", "value" => "x"}
    }

  defp get(store),
    do: %{
      "id" => "look",
      "plugin" => "store",
      "settings" => %{"operation" => "get", "store" => store, "key" => "${path}"}
    }

  defp lists(before), do: %{"before" => before, "implementation" => [], "after" => []}

  describe "write_renames/4" do
    test "a To row writing a variable under a new name is a rename" do
      before = set_var("region", "region")
      later = set_var("region", "zone")

      assert RenamePlan.write_renames(
               before,
               later,
               lists([before, respond("${var.region}")]),
               lists([later, respond("${var.region}")])
             ) == [{:var, "region", "zone"}]
    end

    test "a To row the editor stores in another shape is still a rename" do
      before = set_var("region", "region")

      later = %{
        before
        | "settings" =>
            before["settings"]
            |> Map.delete("targets")
            |> Map.put("target", %{"in" => "vars", "name" => "zone"})
      }

      assert RenamePlan.write_renames(
               before,
               later,
               lists([before, respond("${var.region}")]),
               lists([later, respond("${var.region}")])
             ) == [{:var, "region", "zone"}]
    end

    test "a store a Store step puts under a new name is a rename; a get is not" do
      assert RenamePlan.write_renames(
               put("orders"),
               put("sales"),
               lists([put("orders")]),
               lists([put("sales")])
             ) == [{:store, "orders", "sales"}]

      assert RenamePlan.write_renames(
               get("orders"),
               get("sales"),
               lists([get("orders")]),
               lists([get("sales")])
             ) == []
    end

    test "a name typed into a cleared field is no rename, nor is clearing it" do
      assert RenamePlan.write_renames(
               put(""),
               put("sales"),
               lists([put("")]),
               lists([put("sales")])
             ) == []

      assert RenamePlan.write_renames(
               put("orders"),
               put(""),
               lists([put("orders")]),
               lists([put("")])
             ) == []
    end

    test "not when another step still writes the old name, or the new one is in use" do
      before = set_var("region", "region")
      later = set_var("region", "zone")
      other = set_var("other", "region")

      assert RenamePlan.write_renames(
               before,
               later,
               lists([before, other]),
               lists([later, other])
             ) ==
               []

      used = respond("${var.zone}")

      assert RenamePlan.write_renames(before, later, lists([before, used]), lists([later, used])) ==
               []
    end

    test "write_follow/4 renames the pipeline's own reads, the step's own text included" do
      step = %{
        set_var("region", "region")
        | "settings" =>
            Map.put(set_var("region", "region")["settings"], "source", "return vars.region")
      }

      doc = %{"before" => [step], "implementation" => [respond("${var.region}")], "after" => []}

      later =
        put_in(step, ["settings", "targets"], [
          %{"output" => "body", "to" => %{"in" => "vars", "name" => "zone"}}
        ])

      {settings, ops} = StepRename.write_follow(doc, step, later["settings"])
      assert settings["source"] == "return vars.zone"

      assert [
               %{
                 "type" => "set_settings",
                 "id" => "answer",
                 "settings" => %{"body" => "${var.zone}"}
               }
             ] =
               ops
    end
  end

  describe "across pipelines" do
    setup do
      tenant = create_tenant(%{name: "Writes #{System.unique_integer([:positive])}"})
      admin = create_user(%{name: "Ada"})
      create_membership(admin, tenant, "tenant_admin")
      ctx = %{tenant: tenant, admin: admin}

      writer =
        create!(ctx, "Keeper", %{
          host_pattern: "keeper-#{tenant.id}.example.com",
          before: [set_var("region", "region"), put("orders")],
          implementation: [respond("${var.region}")]
        })

      reader =
        create!(ctx, "Reader", %{
          host_pattern: "reader-#{tenant.id}.example.com",
          before: [get("orders")],
          implementation: [respond("read")]
        })

      Map.merge(ctx, %{writer: writer, reader: reader})
    end

    defp open(ctx) do
      key = Sessions.key(ctx.tenant.id, :pipeline, ctx.writer.id)
      {:ok, session} = Sessions.open(key, idle_ms: 60_000)

      on_exit(fn ->
        if pid = Sessions.lookup(key),
          do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
      end)

      {:ok, participant, _} = Session.join(session, ctx.admin)
      {session, participant}
    end

    # The step `id`'s settings changed as its editor changes them, with
    # what follows (`StepRename.write_follow/4`).
    defp change_step(session, participant, id, fun) do
      doc = :sys.get_state(session).document
      step = Enum.find(doc["before"], &(&1["id"] == id))
      {settings, ops} = StepRename.write_follow(doc, step, fun.(step["settings"]))

      for op <- [%{"type" => "set_settings", "id" => id, "settings" => settings} | ops],
          do: {:ok, _rev} = Session.apply(session, participant, op)
    end

    test "a variable stays in its pipeline: the save asks about nothing", ctx do
      {session, participant} = open(ctx)

      change_step(session, participant, "region", fn settings ->
        put_in(settings["targets"], [
          %{"output" => "body", "to" => %{"in" => "vars", "name" => "zone"}}
        ])
      end)

      assert [%{"settings" => %{"body" => "${var.zone}"}}] =
               :sys.get_state(session).document["implementation"]

      assert RenamePlan.for_session(session, ctx.tenant.id, ctx.admin) == :none
    end

    test "a store: its users, and what stays under the old name", ctx do
      {session, participant} = open(ctx)
      change_step(session, participant, "keep", &Map.put(&1, "store", "sales"))

      {:ok, edited, changes, [item]} = RenamePlan.for_session(session, ctx.tenant.id, ctx.admin)
      assert changes == [{:store, "orders", "sales"}]
      assert item.id == to_string(ctx.reader.id)
      assert [%{kind: :store, role: :read, name: "orders"}] = item.stored.sites

      assert [note] = RenamePlan.general_notes(edited, changes)
      assert note =~ "values stored under orders stay there"

      writes =
        RenameApply.rename_writes(
          [item],
          %{RenameApply.key(item) => %{update?: true, carry?: true}},
          edited,
          changes,
          ctx.admin
        )

      assert {:ok, _info} = Session.commit(session, participant, with: writes)

      assert [_, %{"settings" => %{"store" => "sales"}}] = reload(ctx, ctx.writer).before
      assert [%{"settings" => %{"store" => "sales"}}] = reload(ctx, ctx.reader).before
    end

    test "a store a script reads: its literal name is renamed", ctx do
      scripted =
        create!(ctx, "Scripted", %{
          host_pattern: "scripted-#{ctx.tenant.id}.example.com",
          before: [
            %{
              "id" => "lua",
              "plugin" => "script",
              "settings" => %{
                "language" => "lua",
                "source" => "local v = store.get(\"orders\", \"k\")\nreturn nil"
              }
            }
          ],
          implementation: [respond("read")]
        })

      {session, participant} = open(ctx)
      change_step(session, participant, "keep", &Map.put(&1, "store", "sales"))

      {:ok, edited, changes, items} = RenamePlan.for_session(session, ctx.tenant.id, ctx.admin)
      item = Enum.find(items, &(&1.id == to_string(scripted.id)))
      assert [%{kind: :store, form: :lua, name: "orders"}] = item.stored.sites

      writes =
        RenameApply.rename_writes(
          [item],
          %{RenameApply.key(item) => %{update?: true, carry?: false}},
          edited,
          changes,
          ctx.admin
        )

      assert {:ok, _info} = Session.commit(session, participant, with: writes)
      [%{"settings" => %{"source" => source}}] = reload(ctx, scripted).before
      assert source =~ ~s|store.get("sales", "k")|
    end
  end

  defp create!(ctx, name, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{tenant_id: ctx.tenant.id, name: "#{name} #{System.unique_integer([:positive])}"},
        attrs
      )
    )
    |> Ash.create!(actor: ctx.admin)
  end

  defp reload(ctx, pipeline),
    do: Ash.get!(Pipeline, pipeline.id, actor: SystemActor.new(), tenant: ctx.tenant.id)
end
