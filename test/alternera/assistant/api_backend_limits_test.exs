defmodule Alternera.Assistant.ApiBackendLimitsTest do
  @moduledoc """
  Conversations on a model API backend (spec 059): the proxy runs the tool
  loop (`Assistant.Turn.Api`) against a fake provider
  (`Alternera.FakeModelApi`), and calls the proxy's real MCP endpoint,
  served on a test port, with the conversation key. Covers the Anthropic
  and the OpenAI-compatible adapter, the transcript rows, the history kept
  between turns (thinking blocks unchanged), a card for a tool that needs
  one, and a provider error.

  This file holds cut-off streams, a missing key, the result cap and the
  context window, prompt caching, an unwritable history, the model picked
  and the errors that end a turn; split from
  `Alternera.Assistant.ApiBackendTest` so that ExUnit runs the parts side
  by side. The setup and helpers are `Alternera.ApiBackendHelpers`.
  """

  # Async: the endpoint is served on a port of the test's own, whose
  # requests take the test's `$callers` (`Alternera.SandboxedEndpoint`), and
  # the MCP url, the API keys, the assistant folder and the size limits are
  # the test's own (`Alternera.ScopedEnv`), which the conversation's server
  # and turn see through the same chain.
  use Alternera.DataCase, async: true

  import Alternera.ApiBackendHelpers

  alias Alternera.Assistant.Agent.AnthropicApi
  alias Alternera.Assistant.ConversationServer
  alias Alternera.Assistant.Turn.Api
  alias Alternera.FakeModelApi
  alias Alternera.SystemSettings

  setup :setup_api_backend

  for backend <- ["anthropic_api", "openai_api"] do
    test "#{backend}: a stream cut off twice running is an error, not an answer", ctx do
      {_conversation, server, fake} =
        open(ctx, unquote(backend), [{:truncated, "Half an"}, {:truncated, "Half an"}])

      :ok = ConversationServer.send_message(server, "hi", ctx.admin)
      row = await_turn()
      assert row.kind == :error
      assert row.text =~ "ended before it was complete"
      assert length(FakeModelApi.requests(fake)) == 2
    end

    test "#{backend}: a stream cut off once is asked again, with a note not kept", ctx do
      {_conversation, server, fake} =
        open(ctx, unquote(backend), [
          {:truncated, "Half an"},
          {:tool, "list_pipelines", %{}},
          {:text, "Done."}
        ])

      :ok = ConversationServer.send_message(server, "list my pipelines", ctx.admin)
      assert %{outcome: :success} = await_turn()

      [first, retry, after_tool] = FakeModelApi.requests(fake)
      note = List.last(retry["messages"])
      assert note["role"] == "user"
      assert inspect(note["content"]) =~ "broke off before it was complete"
      assert retry["messages"] |> Enum.drop(-1) == first["messages"]
      refute inspect(after_tool["messages"]) =~ "broke off"
    end
  end

  test "the Anthropic adapter refuses a call without a key instead of sending it" do
    assert {:error, :no_key} =
             AnthropicApi.answer(
               %{api_key: nil, model: nil, base_url: "http://127.0.0.1:1"},
               %{system: "", messages: [], tools: []},
               fn _ -> :ok end
             )
  end

  test "a large tool result is cut before it goes to the model", ctx do
    put_env(:assistant_max_result_bytes, 20)

    {conversation, server, fake} =
      open(ctx, "anthropic_api", [{:tool, "list_pipelines", %{}}, {:text, "Done."}])

    :ok = ConversationServer.send_message(server, "list my pipelines", ctx.admin)
    assert %{outcome: :success} = await_turn()

    [_first, second] = FakeModelApi.requests(fake)
    [%{"content" => [result]}] = Enum.take(second["messages"], -1)
    assert result["content"] =~ ~r/^.{1,20}\n\[Result cut at 20 of \d+ bytes/s

    assert [tool] = Enum.filter(rows(conversation), &(&1.kind == :tool_call))
    assert tool.result_preview =~ "Result cut at 20"
  end

  test "a backend's context window sets the result cap and the window the turn reports", ctx do
    {conversation, server, fake} =
      open(
        ctx,
        "openai_api",
        [{:tool, "get_pipeline_guide", %{"topic" => "all"}}, {:text, "Done."}],
        %{context_window: 8_192}
      )

    :ok = ConversationServer.send_message(server, "read the guide", ctx.admin)
    assert %{outcome: :success} = await_turn()

    # A sixteenth of 8,192 tokens is 2,048 bytes, under the floor of 16,000.
    [_first, second] = FakeModelApi.requests(fake)
    %{"content" => result} = List.last(second["messages"])
    assert result =~ ~r/\n\[Result cut at 16000 of \d+ bytes/

    result_row = Enum.find(rows(conversation), &(&1.kind == :result))
    assert %{"context_window" => 8_192} = result_row.stats
  end

  test "Anthropic: prompt caching switched off sends no cache fields", ctx do
    {_conversation, server, fake} =
      open(ctx, "anthropic_api", [{:text, "Hi."}], %{prompt_caching: false})

    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    assert %{outcome: :success} = await_turn()

    [request] = FakeModelApi.requests(fake)
    assert is_binary(request["system"])
    refute Map.has_key?(request, "cache_control")
  end

  test "Anthropic: a Claude model's window keeps clearing off where the default would fire",
       ctx do
    # Five results past the 160,000-byte default with the full tool list,
    # well under 60% of the model's 1,000,000 tokens.
    calls = for _i <- 1..5, do: {:tool, "get_pipeline_guide", %{}}
    {_conversation, server, fake} = open(ctx, "anthropic_api", calls ++ [{:text, "Done."}])

    :ok = ConversationServer.send_message(server, "tell me about pipelines", ctx.admin)
    assert %{outcome: :success} = await_turn()

    last = List.last(FakeModelApi.requests(fake))
    refute Jason.encode!(last["messages"]) =~ "Cleared to make room"
  end

  test "the result cap is a sixteenth of the window, from 16,000 bytes up to 100,000" do
    assert Api.max_result_bytes(nil) == 100_000
    assert Api.max_result_bytes(32_768) == 16_000
    assert Api.max_result_bytes(65_536) == 16_384
    assert Api.max_result_bytes(131_072) == 32_768
    assert Api.max_result_bytes(1_000_000) == 100_000
  end

  test "a history that cannot be written ends the turn with an error that says so", ctx do
    blocker =
      Path.join(System.tmp_dir!(), "assistant_blocker_#{System.unique_integer([:positive])}")

    File.write!(blocker, "a file where the assistant folder should be")
    on_exit(fn -> File.rm(blocker) end)

    put_env(
      :storage_paths,
      Keyword.put(Application.get_env(:alternera, :storage_paths), :assistant_dir, blocker)
    )

    {_conversation, server, _fake} = open(ctx, "anthropic_api", [{:text, "Hello."}])

    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    row = await_turn()
    assert row.kind == :error
    assert row.text =~ "history could not be written"
  end

  test "a model picked for the conversation is the one the request names", ctx do
    SystemSettings.put_test_override(:assistant, %{
      backends: %{"anthropic_api" => %{"enabled" => true, "models" => ["claude-sonnet-5-5"]}},
      anthropic_api_key_set?: true
    })

    {_conversation, server, fake} = open(ctx, "anthropic_api", [{:text, "Hi."}])
    :ok = ConversationServer.set_model(server, ctx.admin, "claude-sonnet-5-5")
    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    await_turn()

    assert [%{"model" => "claude-sonnet-5-5"}] = FakeModelApi.requests(fake)
  end

  test "a provider error ends the turn with its message", ctx do
    {_conversation, server, _fake} =
      open(ctx, "anthropic_api", [
        {:http, 401,
         ~s({"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}})}
      ])

    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    row = await_turn()
    assert row.kind == :error
    assert row.text =~ "invalid x-api-key"
  end

  test "a backend switched off since the conversation started refuses the turn", ctx do
    {_conversation, server, _fake} = open(ctx, "anthropic_api", [])

    SystemSettings.put_test_override(:assistant, %{
      backends: %{"anthropic_api" => %{"enabled" => false}}
    })

    assert {:error, _reason} = ConversationServer.send_message(server, "hi", ctx.admin)
    row = await_turn()
    assert row.text =~ "Anthropic API"
  end
end
