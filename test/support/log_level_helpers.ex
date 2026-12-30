defmodule Alternera.LogLevelHelpers do
  @moduledoc """
  Raises one module's log level for the length of a test, safely from async
  files.

  The suite logs at `level: :none`, so a test that asserts on a module's
  warning raises that module's level with `Logger.put_module_level/2`. That
  level is global: when two async files raise the same module, the first
  one's `on_exit` deletes it while the other is still logging, and the
  other's `capture_log` comes back empty.

  `raise_module_level/2` keeps a holder per call. The module logs at the most
  verbose level any running test asked for, and its level is deleted only
  when the last holder's test exits. The level is never left raised for the
  whole suite: tests that provoke a module's failures without capturing them
  would print them.

  The holders live in an Agent that `test_helper.exs` starts; the Agent also
  serialises the calls, so a release and a raise never interleave.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc "Starts the holder registry. Called once, from `test_helper.exs`."
  def start do
    {:ok, _pid} = Agent.start(fn -> %{} end, name: __MODULE__)
    :ok
  end

  @doc """
  Lets `module` log at `level` until the calling test exits. Call it from a
  test or a `setup` block.
  """
  def raise_module_level(module, level) do
    ref = make_ref()
    # No timeout of its own: the logger's server is slow on a busy machine, and
    # the test's own timeout bounds the wait.
    Agent.update(__MODULE__, &hold(&1, module, ref, level), :infinity)
    on_exit(fn -> Agent.update(__MODULE__, &release(&1, module, ref), :infinity) end)
  end

  defp hold(holders, module, ref, level) do
    holders
    |> Map.update(module, %{ref => level}, &Map.put(&1, ref, level))
    |> apply_level(module)
  end

  defp release(holders, module, ref) do
    holders
    |> Map.update!(module, &Map.delete(&1, ref))
    |> apply_level(module)
  end

  defp apply_level(holders, module) do
    case Map.fetch!(holders, module) do
      levels when map_size(levels) == 0 ->
        Logger.delete_module_level(module)
        Map.delete(holders, module)

      levels ->
        Logger.put_module_level(module, levels |> Map.values() |> Enum.reduce(&most_verbose/2))
        holders
    end
  end

  defp most_verbose(a, b), do: if(Logger.compare_levels(a, b) == :lt, do: a, else: b)
end
