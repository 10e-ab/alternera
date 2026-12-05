defmodule Alternera.Mcp.EditingToolsRenameTest do
  @moduledoc """
  `commit_editing_session` on a draft that renames an input parameter other
  pipelines pass: the agent is shown the affected pipelines first, then
  saves with the ones it names, in one transaction (`Editing.RenamePlan`,
  `Editing.RenameApply`).
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Editing.Sessions
  alias Alternera.Mcp.EditingTools
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SystemActor

  setup do
    tenant = create_tenant(%{name: "Rename MCP #{System.unique_integer([:positive])}"})
    bob = create_user(%{name: "Bob"})
    create_membership(bob, tenant, "tenant_admin")

    callee =
      create!(bob, tenant, "Lookup", %{
        parameters: [%{"name" => "part_no", "type" => "text", "kind" => "input"}]
      })

    caller =
      create!(bob, tenant, "Orders", %{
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

    on_exit(fn ->
      if pid = Sessions.lookup(Sessions.key(tenant.id, :pipeline, to_string(callee.id))),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    agent = %{
      bob
      | __metadata__:
          Map.put(bob.__metadata__ || %{}, :api_key, %{role: :tenant_admin, name: "agent"})
    }

    {:ok, %{"token" => token}} =
      call(:join_editing_session, %{document_id: callee.id}, agent, tenant)

    {:ok, _} =
      call(
        :apply_editing_ops,
        %{
          token: token,
          ops: [
            %{
              "type" => "set_parameters",
              "parameters" => [%{"name" => "part", "type" => "text", "kind" => "input"}]
            }
          ],
          base_rev: 0
        },
        agent,
        tenant
      )

    %{tenant: tenant, agent: agent, token: token, callee: callee, caller: caller}
  end

  defp create!(actor, tenant, name, attrs) do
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

  defp call(action, args, actor, tenant) do
    EditingTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
    |> case do
      {:ok, result} -> {:ok, result}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  defp passed(ctx) do
    [%{"settings" => %{"inputs" => inputs}}] =
      Ash.get!(Pipeline, ctx.caller.id, actor: SystemActor.new(), tenant: ctx.tenant.id).before

    Enum.map(inputs, & &1["name"])
  end

  defp parameters(ctx) do
    Ash.get!(Pipeline, ctx.callee.id, actor: SystemActor.new(), tenant: ctx.tenant.id).parameters
    |> Enum.map(& &1["name"])
  end

  test "without update, the save shows the callers and saves nothing", ctx do
    assert {:ok, %{"committed" => false, "renamed" => renamed, "affected" => [caller]}} =
             call(:commit_editing_session, %{token: ctx.token}, ctx.agent, ctx.tenant)

    assert renamed == [%{"kind" => "input", "from" => "part_no", "to" => "part"}]
    assert caller["id"] == to_string(ctx.caller.id)

    assert [
             %{
               "in" => "saved",
               "step" => "lookup",
               "kind" => "input",
               "name" => "part_no",
               "becomes" => "part"
             }
           ] = caller["places"]

    assert parameters(ctx) == ["part_no"]
  end

  test "update: all saves the callers with it", ctx do
    assert {:ok, %{"committed" => true} = info} =
             call(
               :commit_editing_session,
               %{token: ctx.token, update: "all"},
               ctx.agent,
               ctx.tenant
             )

    assert parameters(ctx) == ["part"]
    assert passed(ctx) == ["part"]
    refute Enum.any?(info["warnings"] || [], &(&1 =~ "passes part_no"))
  end

  test "update: none saves the pipeline alone", ctx do
    assert {:ok, %{"committed" => true}} =
             call(
               :commit_editing_session,
               %{token: ctx.token, update: "none"},
               ctx.agent,
               ctx.tenant
             )

    assert parameters(ctx) == ["part"]
    assert passed(ctx) == ["part_no"]
  end

  test "an id the rename does not reach is refused", ctx do
    assert {:error, message} =
             call(
               :commit_editing_session,
               %{token: ctx.token, update: "nope"},
               ctx.agent,
               ctx.tenant
             )

    assert message =~ "Not affected by this rename: nope"
    assert parameters(ctx) == ["part_no"]
  end
end
