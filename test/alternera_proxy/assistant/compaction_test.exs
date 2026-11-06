defmodule AlterneraProxy.Assistant.Turn.CompactionTest do
  @moduledoc """
  `Turn.Compaction`: when a history is due, the size by context window,
  and which answers make a note.
  """
  # async: false — the size reads the application env.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Assistant.Turn.Compaction

  setup do
    previous = Application.fetch_env(:alternera_proxy, :assistant_compact_at_bytes)
    Application.delete_env(:alternera_proxy, :assistant_compact_at_bytes)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:alternera_proxy, :assistant_compact_at_bytes, value)
        :error -> Application.delete_env(:alternera_proxy, :assistant_compact_at_bytes)
      end
    end)
  end

  test "the size is 70% of the context window; none without one" do
    assert Compaction.at_bytes(65_536) == 183_500
    assert Compaction.at_bytes(1_000_000) == 2_800_000
    assert Compaction.at_bytes(nil) == nil
    refute Compaction.due?([%{}], [%{}], 1_000_000, nil)

    Application.put_env(:alternera_proxy, :assistant_compact_at_bytes, 10)
    assert Compaction.at_bytes(65_536) == 10
  end

  test "due past the size, never with no history" do
    history = [%{"role" => "user", "content" => String.duplicate("x", 500)}]
    next = history ++ [%{"role" => "user", "content" => "again"}]

    assert Compaction.due?(history, next, 0, 100)
    refute Compaction.due?(history, next, 0, 10_000)
    assert Compaction.due?(history, next, 10_000, 10_000)
    refute Compaction.due?([], next, 10_000, 1)
  end

  test "a note is an answer's text, not a tool call or nothing" do
    assert Compaction.note(%{text: "  Goal: X.\n", tool_uses: []}) =~ ~r/\]\n\nGoal: X\.\z/
    assert Compaction.note(%{text: "Goal", tool_uses: [%{name: "x"}]}) == nil
    assert Compaction.note(%{text: " ", tool_uses: []}) == nil
    assert Compaction.note(%{text: nil, tool_uses: []}) == nil
  end
end
