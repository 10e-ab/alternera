defmodule AlterneraProxy.Assistant.Turn.ContextClearingTest do
  @moduledoc """
  `Turn.ContextClearing`: past the size, the older large tool results give
  way to a note naming the tool, in both message shapes; the last four,
  small ones and ones already cleared stay.
  """
  # async: false — sets the size in the application env.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Assistant.Turn.ContextClearing

  setup do
    previous = Application.get_env(:alternera_proxy, :assistant_clear_at_bytes)
    Application.put_env(:alternera_proxy, :assistant_clear_at_bytes, 1)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :assistant_clear_at_bytes, previous),
        else: Application.delete_env(:alternera_proxy, :assistant_clear_at_bytes)
    end)
  end

  @big String.duplicate("x", 2_000)

  defp openai(n) do
    Enum.flat_map(1..n, fn i ->
      [
        %{
          "role" => "assistant",
          "tool_calls" => [%{"id" => "c#{i}", "function" => %{"name" => "get_pipeline"}}]
        },
        %{"role" => "tool", "tool_call_id" => "c#{i}", "content" => @big}
      ]
    end)
  end

  test "an OpenAI-compatible history keeps its last four results and clears the rest" do
    {messages, 2} = ContextClearing.clear(openai(6), 0)
    contents = for %{"role" => "tool", "content" => c} <- messages, do: c

    assert [first, second | rest] = contents
    assert first =~ "[Cleared to make room: the result of get_pipeline, 2000 bytes."
    assert second =~ "[Cleared"
    assert rest == List.duplicate(@big, 4)

    # Clearing again changes nothing: the prefix stays the same.
    assert {^messages, 0} = ContextClearing.clear(messages, 0)
  end

  test "an Anthropic history clears its result blocks; a small one stays" do
    messages =
      Enum.flat_map(1..5, fn i ->
        [
          %{
            "role" => "assistant",
            "content" => [%{"type" => "tool_use", "id" => "u#{i}", "name" => "get_test"}]
          },
          %{
            "role" => "user",
            "content" => [
              %{"type" => "tool_result", "tool_use_id" => "u#{i}", "content" => @big},
              %{"type" => "text", "text" => "ok"}
            ]
          }
        ]
      end)

    {cleared, 1} = ContextClearing.clear(messages, 0)
    [%{"content" => [first, text]} | _] = Enum.filter(cleared, &(&1["role"] == "user"))
    assert first["content"] =~ "the result of get_test"
    assert text == %{"type" => "text", "text" => "ok"}

    small = put_in(messages, [Access.at(1), "content", Access.at(0), "content"], "short")
    assert {_same, 0} = ContextClearing.clear(small, 0)
  end

  test "under the size nothing is cleared" do
    Application.put_env(:alternera_proxy, :assistant_clear_at_bytes, 1_000_000)
    assert {_messages, 0} = ContextClearing.clear(openai(6), 0)
  end

  test "the size is 60% of a backend's context window, else the default" do
    Application.delete_env(:alternera_proxy, :assistant_clear_at_bytes)

    assert ContextClearing.at_bytes(65_536) == 157_286
    assert ContextClearing.at_bytes(131_072) == 314_572
    assert ContextClearing.at_bytes(1_000_000) == 2_400_000
    assert ContextClearing.at_bytes(nil) == 160_000
  end
end
