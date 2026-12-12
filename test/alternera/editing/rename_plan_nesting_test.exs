defmodule Alternera.Editing.RenamePlanNestingTest do
  @moduledoc """
  Renaming a wrapper's context name or inner parameter across the
  pipelines that run inside it (`Editing.RenamePlan`, `Editing.RenameApply`):
  the wrapper's own reads and writes follow at once, the plan names the
  pipelines inside (and those they call, for context) with what it is not
  sure of, and the save updates the ones said Yes to in one transaction.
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

  @continue %{"id" => "next", "type" => "continue"}

  setup do
    tenant = create_tenant(%{name: "Nesting #{System.unique_integer([:positive])}"})
    admin = create_user(%{name: "Ada"})
    create_membership(admin, tenant, "tenant_admin")
    %{tenant: tenant, admin: admin}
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

  defp path(pattern), do: %{"type" => "path", "operator" => "equals", "pattern" => pattern}

  defp respond(body),
    do: %{
      "id" => "answer",
      "plugin" => "respond",
      "settings" => %{"status" => 200, "body" => body}
    }

  defp script_to(id, place, name),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|return req.headers["x-id"]|,
        "targets" => [%{"output" => "body", "to" => %{"in" => place, "name" => name}}]
      }
    }

  defp open(ctx, pipeline) do
    key = Sessions.key(ctx.tenant.id, :pipeline, pipeline.id)
    {:ok, session} = Sessions.open(key, idle_ms: 60_000)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok, participant, _} = Session.join(session, ctx.admin)
    {session, participant}
  end

  defp apply_all(session, participant, ops),
    do: for(op <- ops, do: {:ok, _rev} = Session.apply(session, participant, op))

  defp yes_to_all(items),
    do: Map.new(items, &{RenameApply.key(&1), %{update?: true, carry?: true}})

  describe "a context name" do
    setup ctx do
      host = "ctx-#{ctx.tenant.id}.example.com"

      wrapper =
        create!(ctx, "Request context", %{
          host_pattern: host,
          priority: 10,
          context: [%{"name" => "request_id", "type" => "text"}],
          before: [script_to("write-id", "context", "request_id")],
          implementation: [@continue]
        })

      # Called by the endpoint, on a host of its own: it reads the context
      # only through its caller.
      callee =
        create!(ctx, "Audit", %{
          host_pattern: "audit-#{ctx.tenant.id}.example.com",
          implementation: [respond("audit ${context.request_id}")]
        })

      endpoint =
        create!(ctx, "Orders", %{
          host_pattern: host,
          conditions: [path("/orders")],
          implementation: [
            %{"id" => "audit", "plugin" => "call", "settings" => %{"pipeline_id" => callee.id}},
            respond("id=${context.request_id}")
          ]
        })

      # Below a suffix the wrapper's host may or may not be.
      overlapping =
        create!(ctx, "Anything", %{
          host_pattern: "*.example.com",
          implementation: [respond("any ${context.request_id}")]
        })

      %{wrapper: wrapper, callee: callee, endpoint: endpoint, overlapping: overlapping}
    end

    test "the wrapper's own reads and writes follow at once", ctx do
      {session, participant} = open(ctx, ctx.wrapper)
      doc = :sys.get_state(session).document

      assert [%{"type" => "set_settings", "id" => "write-id"}] =
               ops = StepRename.context_ops(doc, "request_id", "trace")

      apply_all(session, participant, ops)

      [%{"settings" => %{"targets" => [target]}}] = :sys.get_state(session).document["before"]
      assert target["to"] == %{"in" => "context", "name" => "trace"}
    end

    test "the plan names the pipelines inside and the ones they call, saying what is unsure",
         ctx do
      renamed = [%{"name" => "trace", "type" => "text"}]
      assert RenamePlan.context_renames(ctx.wrapper.context, renamed) == [{"request_id", "trace"}]
      # Retyped at once, it is another name.
      assert RenamePlan.context_renames(ctx.wrapper.context, [
               %{"name" => "trace", "type" => "json"}
             ]) ==
               []

      {:ok, items} = RenamePlan.plan(ctx.wrapper, [{:context, "request_id", "trace"}])
      by_id = Map.new(items, &{&1.id, &1})

      endpoint = by_id[to_string(ctx.endpoint.id)]
      assert [%{kind: :context, role: :read, name: "request_id"}] = endpoint.stored.sites
      assert endpoint.notes == []

      overlapping = by_id[to_string(ctx.overlapping.id)]
      assert [note] = overlapping.notes
      assert note =~ "May run inside #{ctx.wrapper.name}"

      callee = by_id[to_string(ctx.callee.id)]
      assert [note] = callee.notes
      assert note =~ "because #{ctx.endpoint.name} calls it"
    end

    test "a save renames the declaration, the wrapper's write and every Yes together", ctx do
      {session, participant} = open(ctx, ctx.wrapper)
      doc = :sys.get_state(session).document

      apply_all(session, participant, [
        %{"type" => "set_context", "context" => [%{"name" => "trace", "type" => "text"}]}
        | StepRename.context_ops(doc, "request_id", "trace")
      ])

      {:ok, edited, changes, items} = RenamePlan.for_session(session, ctx.tenant.id, ctx.admin)
      assert changes == [{:context, "request_id", "trace"}]

      writes = RenameApply.rename_writes(items, yes_to_all(items), edited, changes, ctx.admin)
      assert {:ok, _info} = Session.commit(session, participant, with: writes)

      assert [%{"name" => "trace"}] = reload(ctx, ctx.wrapper).context

      assert [_call, %{"settings" => %{"body" => "id=${context.trace}"}}] =
               reload(ctx, ctx.endpoint).implementation

      assert [%{"settings" => %{"body" => "audit ${context.trace}"}}] =
               reload(ctx, ctx.callee).implementation
    end
  end

  describe "an inner parameter" do
    setup ctx do
      host = "inner-#{ctx.tenant.id}.example.com"

      wrapper =
        create!(ctx, "Tiering", %{
          host_pattern: host,
          priority: 10,
          parameters: [%{"name" => "tier", "type" => "text", "kind" => "inner"}],
          implementation: [@continue],
          after: [
            %{
              "id" => "tag",
              "plugin" => "rewrite",
              "settings" => %{
                "rewrites" => [%{"type" => "headers", "set" => %{"x-tier" => "${input.tier}"}}]
              }
            }
          ]
        })

      endpoint =
        create!(ctx, "Plans", %{
          host_pattern: host,
          conditions: [path("/plans")],
          before: [script_to("fill", "outer", "tier")],
          implementation: [respond("plans")]
        })

      %{wrapper: wrapper, endpoint: endpoint}
    end

    test "the wrapper's own reads follow at once, its endpoints at save", ctx do
      {session, participant} = open(ctx, ctx.wrapper)
      doc = :sys.get_state(session).document
      renamed = [%{"name" => "level", "type" => "text", "kind" => "inner"}]

      assert RenamePlan.own_renames(doc["parameters"], renamed) == [{"tier", "level"}]

      apply_all(session, participant, [
        %{"type" => "set_parameters", "parameters" => renamed}
        | StepRename.input_ops(doc, "tier", "level")
      ])

      {:ok, edited, changes, [item]} = RenamePlan.for_session(session, ctx.tenant.id, ctx.admin)
      assert changes == [{:inner, "tier", "level"}]
      assert item.id == to_string(ctx.endpoint.id)
      assert [%{kind: :inner, role: :write, name: "tier"}] = item.stored.sites

      writes = RenameApply.rename_writes([item], yes_to_all([item]), edited, changes, ctx.admin)
      assert {:ok, _info} = Session.commit(session, participant, with: writes)

      [%{"settings" => %{"rewrites" => [%{"set" => set}]}}] = reload(ctx, ctx.wrapper).after
      assert set == %{"x-tier" => "${input.level}"}

      [%{"settings" => %{"targets" => [target]}}] = reload(ctx, ctx.endpoint).before
      assert target["to"] == %{"in" => "outer", "name" => "level"}
    end
  end
end
