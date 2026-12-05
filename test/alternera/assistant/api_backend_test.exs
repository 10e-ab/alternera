defmodule Alternera.Assistant.ApiBackendTest do
  @moduledoc """
  Conversations on a model API backend (spec 059): the proxy runs the tool
  loop (`Assistant.Turn.Api`) against a fake provider
  (`Alternera.FakeModelApi`), and calls the proxy's real MCP endpoint,
  served on a test port, with the conversation key. Covers the Anthropic
  and the OpenAI-compatible adapter, the transcript rows, the history kept
  between turns (thinking blocks unchanged), a card for a tool that needs
  one, and a provider error.

  This file holds the tool profiles, the history between turns,
  compaction and cards; `Alternera.Assistant.ApiBackendConversationTest`
  (drafts, suggestions, attachments, telemetry) and
  `Alternera.Assistant.ApiBackendLimitsTest` (cut-off streams, result caps,
  context windows, errors) hold the rest. The three share
  `Alternera.ApiBackendHelpers` and run side by side.
  """

  # Async: the endpoint is served on a port of the test's own, whose
  # requests take the test's `$callers` (`Alternera.SandboxedEndpoint`), and
  # the MCP url, the API keys, the assistant folder and the size limits are
  # the test's own (`Alternera.ScopedEnv`), which the conversation's server
  # and turn see through the same chain.
  use Alternera.DataCase, async: true

  import Alternera.ApiBackendHelpers

  alias Alternera.Assistant.ConversationServer
  alias Alternera.Assistant.PageContext
  alias Alternera.Assistant.Permissions
  alias Alternera.Assistant.Turn.Compaction
  alias Alternera.Assistant.Turn.ToolProfile
  alias Alternera.FakeModelApi
  alias Alternera.SystemSettings

  setup :setup_api_backend

  test "past the size, old large tool results are cleared and the cleared history is kept", ctx do
    put_env(:assistant_clear_at_bytes, 1)
    calls = for _i <- 1..5, do: {:tool, "get_pipeline_guide", %{}}

    {conversation, server, fake} = open(ctx, "openai_api", calls ++ [{:text, "Done."}])

    :ok = ConversationServer.send_message(server, "tell me about pipelines", ctx.admin)
    assert %{outcome: :success} = await_turn()

    requests = FakeModelApi.requests(fake)

    results = fn request ->
      for %{"role" => "tool", "content" => c} <- request["messages"], do: c
    end

    # Five results by the last request; the oldest gave way, the last four stay.
    [first | rest] = results.(List.last(requests))
    assert first =~ "[Cleared to make room: the result of get_pipeline_guide"
    assert length(rest) == 4
    refute Enum.any?(rest, &(&1 =~ "[Cleared"))

    # The sidebar still shows what the tool returned.
    assert [row | _] = Enum.filter(rows(conversation), &(&1.kind == :tool_call))
    refute row.result_preview =~ "[Cleared"
  end

  describe "the compact tool profile" do
    test "offers the core and two tools of its own; call_tool runs the tool it names", ctx do
      {conversation, server, fake} =
        open(
          ctx,
          "openai_api",
          [
            {:tool, "find_tools", %{"query" => "pipeline plugins"}},
            {:tool, "call_tool", %{"name" => "list_pipeline_plugins", "arguments" => %{}}},
            {:text, "Done."}
          ],
          %{tools: "compact"}
        )

      :ok = ConversationServer.send_message(server, "which plugins are there?", ctx.admin)
      assert %{outcome: :success} = await_turn()

      [first, second, third] = FakeModelApi.requests(fake)
      offered = Enum.map(first["tools"], & &1["function"]["name"])
      assert "find_tools" in offered and "call_tool" in offered
      refute "list_pipeline_plugins" in offered
      assert (offered -- ["find_tools", "call_tool"]) -- ToolProfile.core() == []

      # The list stays the same from request to request: the prompt cache
      # keeps serving it.
      assert second["tools"] == first["tools"] and third["tools"] == first["tools"]

      found = List.last(second["messages"])["content"]
      assert found =~ "- list_pipeline_plugins:"
      assert found =~ "input:"

      # The card, the sidebar and the MCP call see the tool call_tool named.
      assert [tool] =
               Enum.filter(
                 rows(conversation),
                 &(&1.kind == :tool_call and &1.tool_name =~ "plugins")
               )

      assert tool.tool_name == "mcp__alternera__list_pipeline_plugins"
      assert tool.is_error == false
      assert List.last(third["messages"])["content"] =~ "rewrite"
    end

    test "a call_tool call that fails gets the tool's schema; an unknown name, a pointer", ctx do
      {_conversation, server, fake} =
        open(
          ctx,
          "openai_api",
          [
            {:tool, "call_tool", %{"name" => "get_pipeline_text", "arguments" => %{}}},
            {:tool, "call_tool", %{"name" => "no_such_tool", "arguments" => %{}}},
            {:text, "Done."}
          ],
          %{tools: "compact"}
        )

      :ok = ConversationServer.send_message(server, "show a pipeline", ctx.admin)
      assert %{outcome: :success} = await_turn()

      [_first, second, third] = FakeModelApi.requests(fake)
      assert List.last(second["messages"])["content"] =~ "Its input schema:"
      assert List.last(third["messages"])["content"] =~ "find_tools lists the tools"
    end

    test "is not offered without the setting", ctx do
      {_conversation, server, fake} = open(ctx, "openai_api", [{:text, "Hi."}])
      :ok = ConversationServer.send_message(server, "hi", ctx.admin)
      assert %{outcome: :success} = await_turn()
      [first] = FakeModelApi.requests(fake)
      refute "find_tools" in Enum.map(first["tools"], & &1["function"]["name"])
    end
  end

  describe "the deferred tool profile (Anthropic)" do
    test "loads the core, defers the rest behind the API's search; a found tool runs",
         ctx do
      {conversation, server, fake} =
        open(
          ctx,
          "anthropic_api",
          [
            {:search, "pipeline plugins", ["list_pipeline_plugins"]},
            {:tool, "list_pipeline_plugins", %{}},
            {:text, "Done."}
          ],
          %{tools: "deferred"}
        )

      :ok = ConversationServer.send_message(server, "which plugins are there?", ctx.admin)
      assert %{outcome: :success} = await_turn()

      [first, second, third] = FakeModelApi.requests(fake)
      {deferred, loaded} = Enum.split_with(first["tools"], &(&1["defer_loading"] == true))
      loaded_names = Enum.map(loaded, & &1["name"])

      assert "tool_search_tool_bm25" in loaded_names
      assert (loaded_names -- ["tool_search_tool_bm25"]) -- ToolProfile.core() == []
      assert "list_pipeline_plugins" in Enum.map(deferred, & &1["name"])
      refute Enum.any?(deferred, &Map.has_key?(&1, "cache_control"))
      assert first["system"] |> hd() |> Map.fetch!("text") =~ "tool_search_tool_bm25"

      # The same list on every request, so the cached prefix holds.
      assert second["tools"] == first["tools"] and third["tools"] == first["tools"]

      # The pause is asked again with the search blocks as they came, the
      # query parsed and no result sent for the server's call.
      assert [_user, %{"role" => "assistant", "content" => [search, found]}] =
               second["messages"]

      assert %{"type" => "server_tool_use", "input" => %{"query" => "pipeline plugins"}} =
               search

      refute Map.has_key?(search, "partial_json")
      assert found["type"] == "tool_search_tool_result"

      assert [tool] = Enum.filter(rows(conversation), &(&1.kind == :tool_call))
      assert tool.tool_name == "mcp__alternera__list_pipeline_plugins"
      assert tool.is_error == false
    end
  end

  test "Anthropic: a tool call runs on the real endpoint, then the answer", ctx do
    {conversation, server, fake} =
      open(ctx, "anthropic_api", [
        {:tool, "list_pipelines", %{}},
        {:text, "You have no pipelines yet."}
      ])

    :ok = ConversationServer.send_message(server, "list my pipelines", ctx.admin)
    assert %{kind: :result, outcome: :success} = await_turn()

    rows = rows(conversation)
    assert [tool] = Enum.filter(rows, &(&1.kind == :tool_call))
    assert tool.tool_name == "mcp__alternera__list_pipelines"
    assert tool.is_error == false
    assert tool.result_preview =~ "pipelines"
    assert Enum.any?(rows, &(&1.kind == :assistant and &1.text == "You have no pipelines yet."))

    [first, second] = FakeModelApi.requests(fake)
    assert first["model"] == "claude-opus-5-5"

    # The last call's usage (10 in, 5 out, from the fake) and the model's window.
    result = Enum.find(rows, &(&1.kind == :result))
    assert %{"context_tokens" => 15, "context_window" => 1_000_000} = result.stats
    assert first["stream"] == true
    assert first["fallbacks"] == "default"
    # The system prompt is one block marked for caching (it caches the
    # tools too); the tool loop's history is cached automatically.
    assert [%{"type" => "text", "text" => system, "cache_control" => %{"type" => "ephemeral"}}] =
             first["system"]

    assert system =~ "assistant"
    assert first["cache_control"] == %{"type" => "ephemeral"}
    names = Enum.map(first["tools"], & &1["name"])
    assert "list_pipelines" in names
    refute "assistant_permission" in names
    assert Enum.all?(first["tools"], &(&1["eager_input_streaming"] == true))

    # The second request carries the call and its result.
    assert [%{"role" => "user"}, %{"role" => "assistant", "content" => [call]}, results] =
             second["messages"]

    assert call["type"] == "tool_use"
    assert [%{"type" => "tool_result", "is_error" => false}] = results["content"]
  end

  test "Anthropic: the next turn resumes the history, thinking blocks unchanged", ctx do
    {_conversation, server, fake} =
      open(ctx, "anthropic_api", [{:text, "Hello."}, {:text, "Still here."}])

    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    await_turn()
    :ok = ConversationServer.send_message(server, "again", ctx.admin)
    assert %{outcome: :success} = await_turn()

    [_first, second] = FakeModelApi.requests(fake)

    assert [
             %{"role" => "user", "content" => "[" <> _ = hi},
             %{"role" => "assistant", "content" => [thinking, text]},
             %{"role" => "user", "content" => again}
           ] = second["messages"]

    assert String.ends_with?(hi, "]\n\nhi")
    assert String.ends_with?(again, "]\n\nagain")

    assert thinking == %{"type" => "thinking", "thinking" => "", "signature" => "sig-1"}
    assert text == %{"type" => "text", "text" => "Hello."}
  end

  for backend <- ["anthropic_api", "openai_api"] do
    test "#{backend}: turns from different pages keep the system prompt and tools identical",
         ctx do
      {_conversation, server, fake} =
        open(ctx, unquote(backend), [{:text, "Hello."}, {:text, "Still here."}])

      on_pipeline =
        PageContext.new(tenant_id: ctx.tenant.id, page: :pipelines, pipeline_id: "p-1")

      on_monitor = PageContext.new(tenant_id: ctx.tenant.id, page: :monitor, tab: "http")

      :ok = ConversationServer.send_message(server, "hi", ctx.admin, on_pipeline)
      await_turn()
      :ok = ConversationServer.send_message(server, "again", ctx.admin, on_monitor)
      assert %{outcome: :success} = await_turn()

      [first, second] = FakeModelApi.requests(fake)
      assert system(first) == system(second)
      refute system(first) =~ "pipeline p-1"
      assert first["tools"] == second["tools"]

      # Where the user was rides on each message, and the history keeps it.
      [hi, again] = second |> user_messages() |> Enum.map(& &1["content"])
      assert hi =~ ~r/\A\[Where the user is in the proxy's web UI: .*pipeline p-1.*\]\n\nhi\z/
      assert again =~ ~r/\A\[.*page monitor, tab http.*\]\n\nagain\z/
      assert [hi] == first |> user_messages() |> Enum.map(& &1["content"])
    end
  end

  describe "compaction" do
    setup do
      put_env(:assistant_compact_at_bytes, 1)
    end

    test "a history past the size gives way to the model's note before the next turn", ctx do
      {conversation, server, fake} =
        open(ctx, "openai_api", [
          {:text, "Hello."},
          {:text, "The user said hi; nothing was changed."},
          {:text, "Still here."}
        ])

      # The first turn has no history: nothing to compact.
      :ok = ConversationServer.send_message(server, "hi", ctx.admin)
      await_turn()
      :ok = ConversationServer.send_message(server, "again", ctx.admin)
      assert %{outcome: :success} = await_turn()

      [first, note, third] = FakeModelApi.requests(fake)

      # The note is asked for with the turn's prompt, tools and history.
      assert system(note) == system(first)
      assert note["tools"] == first["tools"]
      assert List.last(note["messages"])["content"] == Compaction.request()
      assert Enum.any?(note["messages"], &(&1["content"] == "Hello."))

      # The turn goes on from the note and the new message alone.
      assert [from_note, again] = third |> user_messages() |> Enum.map(& &1["content"])

      assert from_note =~
               ~r/\A\[The earlier messages .*\]\n\nThe user said hi; nothing was changed\.\z/s

      assert again =~ ~r/again\z/
      refute Enum.any?(third["messages"], &(&1["content"] == "Hello."))

      # The transcript keeps every message and says what happened.
      rows = rows(conversation)
      assert Enum.any?(rows, &(&1.kind == :assistant and &1.text == "Hello."))
      assert Enum.any?(rows, &(&1.kind == :system and &1.text =~ "summarised them"))
      refute Enum.any?(rows, &(&1.text == "The user said hi; nothing was changed."))
    end

    test "an answer that calls a tool instead keeps the history", ctx do
      {conversation, server, fake} =
        open(ctx, "openai_api", [
          {:text, "Hello."},
          {:tool, "list_pipelines", %{}},
          {:text, "Still here."}
        ])

      :ok = ConversationServer.send_message(server, "hi", ctx.admin)
      await_turn()
      :ok = ConversationServer.send_message(server, "again", ctx.admin)
      assert %{outcome: :success} = await_turn()

      [_first, _note, third] = FakeModelApi.requests(fake)
      assert Enum.any?(third["messages"], &(&1["content"] == "Hello."))
      refute Enum.any?(third["messages"], &(&1["content"] == Compaction.request()))
      refute Enum.any?(rows(conversation), &(&1.kind == :tool_call))
      refute Enum.any?(rows(conversation), &(&1.kind == :system))
    end
  end

  test "a tool that needs a card waits for it; a deny keeps it from running", ctx do
    id = Ecto.UUID.generate()

    {conversation, server, _fake} =
      open(ctx, "anthropic_api", [
        {:tool, "delete_pipeline", %{"input" => %{"id" => id}}},
        {:text, "Not deleted."}
      ])

    :ok = ConversationServer.send_message(server, "delete it", ctx.admin)

    assert_receive {:assistant, _, {:permission_requested, card}}, 10_000
    assert card.tool == "mcp__alternera__delete_pipeline"
    :ok = Permissions.answer(conversation.id, card.req_id, :deny, ctx.admin)
    await_turn()

    assert [tool] = Enum.filter(rows(conversation), &(&1.kind == :tool_call))
    assert tool.is_error
    assert tool.result_preview =~ "Denied"
  end

  test "a tool is offered without its input wrapper, and a flat call runs as before", ctx do
    {conversation, server, fake} =
      open(ctx, "openai_api", [
        {:tool, "list_pipelines", %{"limit" => 1}},
        {:text, "None yet."}
      ])

    :ok = ConversationServer.send_message(server, "list one pipeline", ctx.admin)
    assert %{outcome: :success} = await_turn()

    [first, second] = FakeModelApi.requests(fake)

    params =
      Enum.find_value(first["tools"], fn tool ->
        tool["function"]["name"] == "list_pipelines" && tool["function"]["parameters"]
      end)

    assert %{"type" => "object", "properties" => %{"limit" => _}} = params
    refute Map.has_key?(params["properties"], "input")

    # The history keeps the call as the model made it.
    assert [_system, _user, %{"tool_calls" => [call]}, _result] = second["messages"]
    assert Jason.decode!(call["function"]["arguments"]) == %{"limit" => 1}

    assert [tool] = Enum.filter(rows(conversation), &(&1.kind == :tool_call))
    refute tool.is_error
    assert tool.result_preview =~ "pipelines"
  end

  test "OpenAI-compatible: reasoning_effort only when the backend sets it", ctx do
    {_conversation, server, fake} = open(ctx, "openai_api", [{:text, "Hi."}])
    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    await_turn()
    assert [first] = FakeModelApi.requests(fake)
    refute Map.has_key?(first, "reasoning_effort")

    SystemSettings.put_test_override(:assistant, %{
      backends: %{
        "openai_api" => %{"enabled" => true, "model" => "test-model", "effort" => "none"}
      },
      openai_api_key_set?: true
    })

    {_conversation, server, fake} = open(ctx, "openai_api", [{:text, "Hi."}])
    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    await_turn()
    assert [%{"reasoning_effort" => "none"}] = FakeModelApi.requests(fake)
  end

  test "a conversation's reasoning level overrides the installation's default", ctx do
    SystemSettings.put_test_override(:assistant, %{
      backends: %{
        "openai_api" => %{"enabled" => true, "model" => "test-model", "effort" => "none"}
      },
      openai_api_key_set?: true
    })

    {_conversation, server, fake} = open(ctx, "openai_api", [{:text, "Hi."}])

    assert {:error, :effort_not_offered} = ConversationServer.set_effort(server, ctx.admin, "max")
    assert :ok = ConversationServer.set_effort(server, ctx.admin, "high")
    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    await_turn()
    assert [%{"reasoning_effort" => "high"}] = FakeModelApi.requests(fake)
  end
end
