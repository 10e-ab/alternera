defmodule AlterneraProxy.Assistant.TurnParserTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Assistant.Turn.Parser
  alias AlterneraProxy.FakeAgent

  defp events(fixture), do: Enum.map(FakeAgent.fixture_lines(fixture), &Parser.parse_line/1)

  defp kept(fixture), do: Enum.reject(events(fixture), &match?({:skip, _}, &1))

  test "simple_text: init, text deltas that add up to the assistant text, result" do
    events = kept("simple_text")

    assert [{:init, init} | _] = events
    assert init.session_id == "SESSION_ID"
    assert init.version == "2.1.302"

    streamed = for {:text_delta, text} <- events, into: "", do: text

    assert [{:assistant, %{text: text, tool_uses: []}}] =
             for({:assistant, _} = e <- events, do: e)

    assert streamed == text
    assert String.length(text) > 0

    assert {:result, result} = List.last(events)
    assert result.subtype == "success"
    refute result.is_error
    assert result.session_id == "SESSION_ID"
    assert result.text == text
  end

  test "tool_call: a tool card starts, the assistant line names the call, the result follows" do
    events = kept("tool_call")

    assert [%{name: "mcp__alternera_proxy__list_pipelines", tool_use_id: id}] =
             for({:tool_started, started} <- events, do: started)

    assert [%{id: ^id, name: "mcp__alternera_proxy__list_pipelines", input: %{}}] =
             for({:assistant, %{tool_uses: uses}} <- events, use <- uses, do: use)

    assert [[%{tool_use_id: ^id, is_error: false, content: content}]] =
             for({:tool_results, results} <- events, do: results)

    assert content =~ "Orders API"
  end

  test "permission_roundtrip: the Write call and its result" do
    events = kept("permission_roundtrip")

    assert [%{name: "Write", input: %{"file_path" => "/fake/cwd/note.txt"}}] =
             for({:assistant, %{tool_uses: uses}} <- events, use <- uses, do: use)

    assert [[%{is_error: false}]] = for({:tool_results, results} <- events, do: results)
  end

  test "mcp_failed: init with our server failed" do
    assert {:mcp_failed, "alternera_proxy", "failed"} in events("mcp_failed")
  end

  test "unknown_session: an error result" do
    assert [{:result, %{is_error: true, subtype: "error_during_execution", num_turns: 0}}] =
             events("unknown_session")
  end

  test "input_json_delta, hooks, status and rate-limit lines are ignored" do
    assert {:skip, :ignored} =
             Parser.parse_line(
               ~s({"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\\""}}})
             )

    assert {:skip, :ignored} = Parser.parse_line(~s({"type":"system","subtype":"hook_started"}))
    assert {:skip, :ignored} = Parser.parse_line(~s({"type":"rate_limit_event"}))
  end

  test "an init line without our server is a failure" do
    assert {:mcp_failed, "alternera_proxy", "missing"} =
             Parser.parse_line(~s({"type":"system","subtype":"init","mcp_servers":[]}))
  end

  test "a subagent's lines are skipped" do
    assert {:skip, :subagent} =
             Parser.parse_line(
               ~s({"type":"stream_event","parent_tool_use_id":"toolu_1","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"x"}}})
             )
  end

  test "a tool result given as content blocks becomes text" do
    assert {:tool_results, [%{content: "one\n[image]", is_error: true}]} =
             Parser.parse_line(
               ~s({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t","is_error":true,"content":[{"type":"text","text":"one"},{"type":"image"}]}]}})
             )
  end

  test "a line that is not JSON and an unknown type" do
    assert {:skip, :not_json} = Parser.parse_line("warning: something")
    assert {:skip, :not_json} = Parser.parse_line("[1,2]")
    assert {:skip, :unknown} = Parser.parse_line(~s({"type":"something_new"}))
  end

  test "a stopped turn's result keeps the terminal reason" do
    assert {:result, %{is_error: true, terminal_reason: "aborted_streaming"}} =
             Parser.parse_line(
               ~s({"type":"result","subtype":"error_during_execution","is_error":true,"terminal_reason":"aborted_streaming"})
             )
  end
end
