defmodule AlterneraWeb.SurfaceInventoryTest do
  @moduledoc """
  The inventory `mix alternera.surfaces` prints: routes and tools read from
  the declarations, and what reaches an action from the compiled code.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Specs.Spec
  alias AlterneraWeb.SurfaceInventory

  setup_all do
    {actions, started} = count_started(&SurfaceInventory.actions/0)
    %{actions: actions, started: started}
  end

  # What `fun` returns, and how many processes the one that runs it starts
  # itself. A trace session of its own leaves other tests' tracing alone.
  defp count_started(fun) do
    task =
      Task.async(fn ->
        receive do: (:go -> fun.())
      end)

    session = :trace.session_create(:surface_inventory_test, self(), [])
    1 = :trace.process(session, task.pid, true, [:procs])
    send(task.pid, :go)
    result = Task.await(task, :infinity)

    delivered = :trace.delivered(session, task.pid)
    pid = task.pid
    receive do: ({:trace_delivered, ^pid, ^delivered} -> :ok)
    :trace.session_destroy(session)

    {result, count_spawns(pid, 0)}
  end

  defp count_spawns(pid, count) do
    receive do
      {:trace, ^pid, :spawn, _child, _mfa} -> count_spawns(pid, count + 1)
      {:trace, ^pid, _event, _what} -> count_spawns(pid, count)
      {:trace, ^pid, _event, _what, _more} -> count_spawns(pid, count)
    after
      0 -> count
    end
  end

  defp row(actions, resource, action),
    do: Enum.find(actions, &(&1.resource == resource and &1.action == action))

  test "a routed action carries its JSON:API routes and the tools that reach it", ctx do
    row = row(ctx.actions, Pipeline, :destroy)
    assert Enum.any?(row.routes, &String.starts_with?(&1, "DELETE "))
    assert :delete_pipeline in row.tools
  end

  test "an action is listed for every domain that holds records", ctx do
    listed = MapSet.new(ctx.actions, & &1.domain)
    assert MapSet.subset?(listed, MapSet.new(SurfaceInventory.domains()))
    refute Alternera.Mcp in listed
    assert Enum.any?(ctx.actions, &(&1.resource == Spec and &1.tools != []))
  end

  # A task stream starts one process from its caller. The one here reads the
  # modules; another would be one over the call graph, which copies the graph
  # to every task and stalls the node for seconds (`SurfaceInventory.invert/3`).
  test "the call graph is walked in the process that built it", ctx do
    assert ctx.started == 1
  end

  test "every declared tool is listed once, and the plain routes are under /api" do
    names = Enum.map(SurfaceInventory.tools(), & &1.name)
    assert names == Enum.uniq(names)
    assert :list_specs in names

    routes = SurfaceInventory.controller_routes()
    assert Enum.any?(routes, fn {_verb, path, _, _} -> path =~ "/export/selection" end)
    assert Enum.all?(routes, fn {_verb, path, _, _} -> String.starts_with?(path, "/api") end)
  end
end
