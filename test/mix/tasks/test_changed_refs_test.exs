defmodule Mix.Tasks.Test.Changed.RefsTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Test.Changed.Graph
  alias Mix.Tasks.Test.Changed.Refs

  test "the tracer records the modules a file references, under that file" do
    session = Refs.start_tracing()

    recorded =
      try do
        Code.compile_string(
          ~S"""
          defmodule Mix.Tasks.Test.Changed.RefsTest.Traced do
            import Enum, only: [uniq: 1]
            alias Mix.Tasks.Test.Changed.Graph
            def hubs, do: uniq(Graph.hubs(%Graph{}, 1) |> MapSet.to_list())
            def opts, do: %URI{}
          end
          """,
          "test/refs_traced_fixture.exs"
        )

        Refs.stop_tracing(session)
      catch
        kind, reason ->
          Refs.stop_tracing(session)
          :erlang.raise(kind, reason, __STACKTRACE__)
      after
        :code.purge(Mix.Tasks.Test.Changed.RefsTest.Traced)
        :code.delete(Mix.Tasks.Test.Changed.RefsTest.Traced)
      end

    refs = recorded["test/refs_traced_fixture.exs"]
    assert Graph in refs, "alias and remote call"
    assert MapSet in refs, "remote call"
    assert Enum in refs, "import and imported call"
    assert URI in refs, "struct expansion"
  end

  test "sessions nest: the inner one takes the events, the outer continues" do
    # mix test.changed runs this file under a session of its own, so the
    # tracer may already be installed; it must be left as it was found.
    tracers_before = Code.get_compiler_option(:tracers)
    outer = Refs.start_tracing()
    inner = Refs.start_tracing()

    Code.compile_string(
      "defmodule Mix.Tasks.Test.Changed.RefsTest.Inner do def f, do: Enum.count([]) end",
      "test/inner_fixture.exs"
    )

    inner_refs = Refs.stop_tracing(inner)

    Code.compile_string(
      "defmodule Mix.Tasks.Test.Changed.RefsTest.Outer do def f, do: Map.new() end",
      "test/outer_fixture.exs"
    )

    outer_refs = Refs.stop_tracing(outer)

    for mod <- [Mix.Tasks.Test.Changed.RefsTest.Inner, Mix.Tasks.Test.Changed.RefsTest.Outer] do
      :code.purge(mod)
      :code.delete(mod)
    end

    assert Enum in inner_refs["test/inner_fixture.exs"]
    refute Map.has_key?(inner_refs, "test/outer_fixture.exs")
    assert Map in outer_refs["test/outer_fixture.exs"]
    refute Map.has_key?(outer_refs, "test/inner_fixture.exs")
    assert Code.get_compiler_option(:tracers) == tracers_before
  end

  describe "the store" do
    @describetag :tmp_dir

    test "keeps an entry per version of a file, so two checkouts do not evict each other",
         %{tmp_dir: dir} do
      path = Path.join(dir, "refs")
      Refs.merge(%{"test/a_test.exs" => {"one", [Enum]}}, path)
      Refs.merge(%{"test/a_test.exs" => {"two", [Map]}}, path)

      store = Refs.read(path)
      assert Refs.lookup(store, "test/a_test.exs", "one") == {:ok, [Enum]}
      assert Refs.lookup(store, "test/a_test.exs", "two") == {:ok, [Map]}
      assert Refs.lookup(store, "test/a_test.exs", "three") == :error
    end

    test "keeps the newest four versions of a path", %{tmp_dir: dir} do
      path = Path.join(dir, "refs")

      # Written a second apart, so their ages differ.
      File.write!(
        path,
        :erlang.term_to_binary({2, Map.new(1..5, &{{"test/a_test.exs", "v#{&1}"}, {[Enum], &1}})})
      )

      Refs.merge(%{"test/b_test.exs" => {"b", [Map]}}, path)

      store = Refs.read(path)
      assert Refs.lookup(store, "test/a_test.exs", "v1") == :error
      for v <- 2..5, do: assert({:ok, _} = Refs.lookup(store, "test/a_test.exs", "v#{v}"))
      assert Refs.lookup(store, "test/b_test.exs", "b") == {:ok, [Map]}
    end

    test "reads a store from before entries were keyed by digest", %{tmp_dir: dir} do
      path = Path.join(dir, "refs")
      File.write!(path, :erlang.term_to_binary({1, %{"test/a_test.exs" => {"d", [Enum]}}}))

      assert Refs.lookup(Refs.read(path), "test/a_test.exs", "d") == {:ok, [Enum]}
    end
  end
end
