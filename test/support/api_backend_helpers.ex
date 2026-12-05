defmodule Alternera.ApiBackendHelpers do
  @moduledoc """
  The setup and helpers of the model API backend tests
  (`Alternera.Assistant.ApiBackendTest`,
  `Alternera.Assistant.ApiBackendConversationTest` and
  `Alternera.Assistant.ApiBackendLimitsTest`). The tests live in three
  files so that ExUnit runs them side by side: each turn goes to a fake
  provider and to the proxy's MCP endpoint over HTTP, and one module's
  tests run one after another.
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own that is not checked (see `Alternera.MaskingFixtures`).
  use Boundary, top_level?: true, check: [in: false, out: false]

  import ExUnit.Assertions, only: [flunk: 1]
  import ExUnit.Callbacks, only: [on_exit: 1]
  import Alternera.TestHelpers

  alias Alternera.Assistant.Conversation
  alias Alternera.Assistant.Conversations
  alias Alternera.Assistant.ConversationServer
  alias Alternera.Assistant.Message
  alias Alternera.FakeModelApi
  alias Alternera.SystemSettings

  def setup_api_backend(_ctx) do
    port = Alternera.SandboxedEndpoint.start()
    put_env(:assistant_mcp_url, "http://127.0.0.1:#{port}/mcp")
    put_env(:assistant_api_keys, anthropic: "test-anthropic-key", openai: "test-openai-key")

    dir = Path.join(System.tmp_dir!(), "assistant_api_#{System.unique_integer([:positive])}")

    put_env(
      :storage_paths,
      Keyword.put(Application.get_env(:alternera, :storage_paths), :assistant_dir, dir)
    )

    on_exit(fn -> File.rm_rf(dir) end)

    SystemSettings.put_test_override(:assistant, %{
      backends: %{
        "anthropic_api" => %{"enabled" => true},
        "openai_api" => %{"enabled" => true, "model" => "test-model"}
      },
      anthropic_api_key_set?: true,
      openai_api_key_set?: true
    })

    on_exit(fn -> SystemSettings.delete_test_override(:assistant) end)

    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true, name: "Ada"})
    create_membership(admin, tenant, "tenant_admin")

    %{tenant: tenant, admin: admin}
  end

  def put_env(key, value), do: Alternera.ScopedEnv.put_test_override(key, value)

  def open(ctx, backend, script, config \\ %{}, server_opts \\ []) do
    fake = FakeModelApi.start(script)

    {:ok, conversation} =
      Conversation.start(%{tenant_id: ctx.tenant.id, backend: backend}, actor: ctx.admin)

    Phoenix.PubSub.subscribe(Alternera.PubSub, ConversationServer.topic(conversation.id))

    {:ok, server} =
      Conversations.open(
        conversation.id,
        [turn_opts: [batch_ms: 20], api_config: Map.put(config, :base_url, fake.url)] ++
          server_opts
      )

    on_exit(fn ->
      if Process.alive?(server),
        do:
          DynamicSupervisor.terminate_child(
            Alternera.Assistant.ConversationSupervisor,
            server
          )
    end)

    {conversation, server, fake}
  end

  def await_turn(timeout \\ 10_000) do
    receive do
      {:assistant, _, {:turn_finished, _turn, row}} -> row
    after
      timeout -> flunk("the turn did not finish")
    end
  end

  def rows(conversation) do
    {:ok, rows} = Message.for_conversation(conversation.id, authorize?: false)
    rows
  end

  def system(%{"system" => [%{"text" => system}]}), do: system
  def system(%{"system" => system}), do: system
  def system(%{"messages" => [%{"role" => "system", "content" => system} | _]}), do: system

  def user_messages(request), do: Enum.filter(request["messages"], &(&1["role"] == "user"))
end
