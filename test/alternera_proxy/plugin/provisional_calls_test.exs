defmodule AlterneraProxy.Plugin.ProvisionalCallsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.Provisional.Calls

  defp context do
    run = fn {name, _inputs}, count, time_left_ms ->
      send(self(), {:called, name, time_left_ms})
      {{:ok, %{view: %{}, current: name, result: nil}}, count + 1}
    end

    %{call_pipeline: %{run: run, state: 0}}
  end

  test "no handle where the runner offers none" do
    assert Calls.start(%{}) == nil
    assert Calls.start(%{call_pipeline: nil}) == nil
  end

  test "each call goes on from the state the last one left, and finish hands it back" do
    handle = Calls.start(context())

    {{:ok, %{current: "a"}}, handle} = Calls.call(handle, {"a", %{}}, 100)
    {{:ok, %{current: "b"}}, handle} = Calls.call(handle, {"b", %{}}, 50)

    assert_received {:called, "a", 100}
    assert_received {:called, "b", 50}
    assert Calls.finish(%{summary: %{}}, handle) == %{summary: %{}, calls_state: 2}
  end
end
