defmodule Alternera.Pipelines.ReadFailuresTest do
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.ReadFailures

  test "watch/1 gives the result and the reads noted during it, oldest first" do
    assert ReadFailures.watch(fn -> :done end) == {:done, []}

    assert ReadFailures.watch(fn ->
             ReadFailures.note("the schemas", :down)
             ReadFailures.note("the releases", :down)
             :done
           end) == {:done, ["the schemas", "the releases"]}
  end

  test "a note outside a watch does nothing, and a watch leaves nothing behind" do
    assert ReadFailures.note("nobody asked", :down) == :ok
    assert ReadFailures.watch(fn -> :done end) == {:done, []}

    ReadFailures.watch(fn -> ReadFailures.note("inside", :down) end)
    assert ReadFailures.watch(fn -> :done end) == {:done, []}
  end

  test "a watch that raises leaves nothing behind" do
    assert_raise RuntimeError, fn ->
      ReadFailures.watch(fn ->
        ReadFailures.note("before the raise", :down)
        raise "the preparation failed"
      end)
    end

    assert ReadFailures.watch(fn -> :done end) == {:done, []}
  end

  test "a read refused for what it asked is not a failed read" do
    refused = Ash.Error.to_error_class(%Ash.Error.Query.InvalidFilterValue{value: "no-uuid"})
    assert %Ash.Error.Invalid{} = refused

    assert {:ok, []} == ReadFailures.watch(fn -> ReadFailures.note("the versions", refused) end)
  end

  test "a watch inside a watch keeps its notes to itself" do
    assert {{:inner, ["inner"]}, ["outer"]} =
             ReadFailures.watch(fn ->
               ReadFailures.note("outer", :down)
               {:inner, elem(ReadFailures.watch(fn -> ReadFailures.note("inner", :down) end), 1)}
             end)
  end

  test "a note in another process is not this watch's" do
    assert {:done, []} =
             ReadFailures.watch(fn ->
               fn -> ReadFailures.note("elsewhere", :down) end |> Task.async() |> Task.await()
               :done
             end)
  end
end
