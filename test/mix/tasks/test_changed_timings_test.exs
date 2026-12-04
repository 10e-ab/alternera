defmodule Mix.Tasks.Test.Changed.TimingsTest do
  # async: false — the formatter hands its times over in a BEAM-global
  # :persistent_term, which `mix test.changed`'s own formatter also writes.
  use ExUnit.Case, async: false

  alias Mix.Tasks.Test.Changed.Timings

  test "the formatter adds each module's time to its file and hands it over at the end" do
    {:ok, state} = Timings.init([])
    file = Path.expand("test/some_test.exs")

    state =
      for name <- [A, B], reduce: state do
        state ->
          {:noreply, state} =
            Timings.handle_cast({:module_started, %ExUnit.TestModule{name: name}}, state)

          Process.sleep(5)

          {:noreply, state} =
            Timings.handle_cast(
              {:module_finished, %ExUnit.TestModule{name: name, file: file}},
              state
            )

          state
      end

    {:noreply, _state} = Timings.handle_cast({:suite_finished, %{}}, state)

    assert %{"test/some_test.exs" => ms} = Timings.take()
    assert ms >= 10
    assert Timings.take() == %{}
  end

  @tag :tmp_dir
  test "the store keeps the newest time of each file", %{tmp_dir: dir} do
    path = Path.join(dir, "timings")
    assert Timings.read(path) == %{}

    Timings.merge(%{"a" => 1, "b" => 2}, path)
    Timings.merge(%{"a" => 3}, path)

    assert Timings.read(path) == %{"a" => 3, "b" => 2}
  end
end
