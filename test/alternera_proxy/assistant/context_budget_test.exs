defmodule AlterneraProxy.Assistant.ContextBudgetTest do
  @moduledoc """
  What the assistant makes a model read before the user's first word, held
  to a budget (`docs/LOCAL_AI_ASSISTANT_RESEARCH.md`).

  Every request on an API backend opens with the system prompt and the
  tools; a model on a cold cache reads all of it, and a local model reads
  about a thousand tokens a second. The pipeline references the system
  prompt sends the model to (`get_pipeline_guide`, `describe_pipelines`)
  are read next on every pipeline task. Measured here as the
  OpenAI-compatible backend sends them, on the real MCP endpoint, at each
  data-access level.

  The budgets are a ratchet: today's size and a little room. When a change
  makes something smaller, lower its budget in the same change so the
  saving stays. Raise one only on purpose, saying why in the commit.
  """

  # async: false — serves the endpoint on a real port and sets the MCP url
  # in the application env, as `ApiBackendTest` does.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.Conversation
  alias AlterneraProxy.Assistant.Conversations
  alias AlterneraProxy.Assistant.ConversationServer
  alias AlterneraProxy.Assistant.PageContext
  alias AlterneraProxy.Assistant.Turn.ToolProfile
  alias AlterneraProxy.FakeModelApi
  alias AlterneraProxy.Mcp.PipelineGuide
  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.Pipelines.Catalogue
  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.RecipeIndex
  alias AlterneraProxy.SystemSettings

  # Bytes of JSON, as sent; about four bytes make a token of this text.
  @budgets %{
    config_only: %{tools: 143_500, count: 167},
    masked: %{tools: 178_000, count: 204},
    # The compact profile (`Turn.ToolProfile`), at the masked level: 20
    # tools and about 21 KB. A pipeline is read and written as YAML text
    # there; the JSON tools for the same (get, create, update and
    # validate_pipeline, 14 KB) are left to find_tools.
    compact: %{tools: 22_000, count: 20},
    # The core plus the tools of the page's area (`ToolProfile.area/1`).
    compact_page: %{tools: 34_000},
    # It names the small pieces below, so a model reads those and not
    # the whole guide and catalogue.
    system_prompt: 5_300,
    largest_tool: 8_800,
    # get_pipeline_guide without a topic: the core, which step for which
    # change, and an index.
    guide_core: 14_800,
    # Any one topic of it: a section, or a plugin's notes (script's
    # carries the Lua brief).
    guide_topic: 12_500,
    # The recipes topic: the first recipes in full and one index line for
    # each of the rest (`Pipelines.RecipeIndex`), so it keeps its size as
    # recipes are added; a recipe:<slug> topic is any one topic.
    recipes_topic: 6_000,
    # describe_pipelines with one plugin set.
    plugin_entry: 9_500
  }

  setup do
    {:ok, listener} =
      start_supervised(
        {Bandit, plug: AlterneraProxyWeb.Endpoint, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)
    put_env(:assistant_mcp_url, "http://127.0.0.1:#{port}/mcp")
    put_env(:assistant_api_keys, openai: "test-openai-key")

    dir = Path.join(System.tmp_dir!(), "assistant_budget_#{System.unique_integer([:positive])}")

    put_env(
      :storage_paths,
      Keyword.put(Application.get_env(:alternera_proxy, :storage_paths), :assistant_dir, dir)
    )

    on_exit(fn -> File.rm_rf(dir) end)

    SystemSettings.put_test_override(:assistant, %{
      backends: %{"openai_api" => %{"enabled" => true, "model" => "test-model"}},
      openai_api_key_set?: true
    })

    on_exit(fn -> SystemSettings.delete_test_override(:assistant) end)

    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true, name: "Ada"})
    create_membership(admin, tenant, "tenant_admin")

    %{tenant: tenant, admin: admin}
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:alternera_proxy, key)
    Application.put_env(:alternera_proxy, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:alternera_proxy, key, value)
        :error -> Application.delete_env(:alternera_proxy, key)
      end
    end)
  end

  defp set_level(tenant, level) do
    {:ok, tenant} =
      tenant
      |> Ash.Changeset.for_update(:update_masking, %{assistant_data_access: level})
      |> Ash.update(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
  end

  # The first request of a conversation, as the provider receives it.
  defp first_request(ctx, config \\ %{}, page \\ nil, text \\ "hi") do
    fake = FakeModelApi.start([{:text, "Hello."}])

    {:ok, conversation} =
      Conversation.start(%{tenant_id: ctx.tenant.id, backend: "openai_api"}, actor: ctx.admin)

    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, ConversationServer.topic(conversation.id))

    {:ok, server} =
      Conversations.open(conversation.id,
        turn_opts: [batch_ms: 20],
        api_config: Map.put(config, :base_url, fake.url)
      )

    on_exit(fn ->
      if Process.alive?(server),
        do:
          DynamicSupervisor.terminate_child(
            AlterneraProxy.Assistant.ConversationSupervisor,
            server
          )
    end)

    :ok = ConversationServer.send_message(server, text, ctx.admin, page)
    assert_receive {:assistant, _, {:turn_finished, _turn, _row}}, 10_000
    [request] = FakeModelApi.requests(fake)
    request
  end

  defp over(what, size, budget) do
    "#{what} is #{size} bytes, over its budget of #{budget} (~#{div(size, 4)} tokens). " <>
      "A model reads it on every task; see docs/LOCAL_AI_ASSISTANT_RESEARCH.md before raising it."
  end

  for level <- [:config_only, :masked] do
    test "the tools offered at #{level} stay within budget", ctx do
      set_level(ctx.tenant, unquote(level))
      request = first_request(ctx)
      budget = @budgets[unquote(level)]

      tools = request["tools"]
      size = byte_size(Jason.encode!(tools))

      assert length(tools) <= budget.count,
             "#{length(tools)} tools are offered at #{unquote(level)}, over the budget of " <>
               "#{budget.count}: a small model chooses worse with every tool it sees"

      assert size <= budget.tools, over("The tool list at #{unquote(level)}", size, budget.tools)

      {name, largest} =
        tools
        |> Enum.map(&{&1["function"]["name"], byte_size(Jason.encode!(&1))})
        |> Enum.max_by(&elem(&1, 1))

      assert largest <= @budgets.largest_tool,
             over("The definition of #{name}", largest, @budgets.largest_tool)

      [%{"role" => "system", "content" => system} | _] = request["messages"]

      assert byte_size(system) <= @budgets.system_prompt,
             over("The system prompt", byte_size(system), @budgets.system_prompt)
    end
  end

  test "a message about a recipe carries its hint; the system prompt does not change", ctx do
    set_level(ctx.tenant, :masked)
    plain = first_request(ctx)
    hinted = first_request(ctx, %{}, nil, "remove the Server header from the responses")

    system = fn request -> hd(request["messages"])["content"] end
    user = fn request -> List.last(request["messages"])["content"] end

    assert system.(hinted) == system.(plain)
    refute user.(plain) =~ "Recipes that may fit"
    assert user.(hinted) =~ "Recipes that may fit: remove_a_response_header"
  end

  test "the compact profile's tool list stays within budget", ctx do
    set_level(ctx.tenant, :masked)
    tools = first_request(ctx, %{tools: "compact"})["tools"]
    size = byte_size(Jason.encode!(tools))

    assert length(tools) <= @budgets.compact.count

    assert size <= @budgets.compact.tools,
           over("The compact tool list", size, @budgets.compact.tools)
  end

  test "each page's area adds tools the proxy has, within budget", ctx do
    set_level(ctx.tenant, :masked)

    pages = [
      [page: :monitor],
      [page: :tests],
      [page: :pipelines],
      [page: :pipelines, review_item: "item-1"],
      [page: :tenant_admin, tab: "reverse_sites"],
      [page: :tenant_admin, tab: "certificates"],
      [page: :tenant_admin, tab: "authorization"],
      [page: :tenant_admin, tab: "variables"],
      [page: :tenant_admin, tab: "members"],
      [page: :tenant_admin, tab: "settings"],
      [page: :tenant_admin, tab: "assistant"]
    ]

    mcp_tools = for tool <- AshAi.Info.tools(AlterneraProxy.Mcp), do: to_string(tool.name)

    for fields <- pages do
      page = PageContext.new([tenant_id: ctx.tenant.id] ++ fields)
      tools = first_request(ctx, %{tools: "compact"}, page)["tools"]
      names = Enum.map(tools, & &1["function"]["name"])
      size = byte_size(Jason.encode!(tools))

      area_tools = ToolProfile.area_tools(ToolProfile.area(page))
      assert area_tools != [], inspect(fields)

      # A tool the key may not call is not offered; every one must exist.
      for name <- area_tools do
        assert name in mcp_tools, "#{inspect(fields)}: no tool #{name}"
      end

      assert Enum.any?(area_tools, &(&1 in names)), inspect(fields)

      assert size <= @budgets.compact_page.tools,
             over(
               "The compact tool list on #{inspect(fields)}",
               size,
               @budgets.compact_page.tools
             )
    end
  end

  # The whole guide (topic "all", about 72 KB) and the whole catalogue
  # (describe_pipelines with no argument, about 88 KB) are still there for
  # a client that wants them; the system prompt sends a model to these
  # pieces instead.
  test "the guide's core, each of its topics and each plugin's entry stay within budget", ctx do
    actor = member_with_key(ctx.tenant, :tenant_admin)

    answer = fn action, args ->
      {:ok, answer} =
        PipelinesTools
        |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: ctx.tenant.id)
        |> Ash.run_action()

      byte_size(Jason.encode!(answer))
    end

    size = answer.(:get_pipeline_guide, %{})
    assert size <= @budgets.guide_core, over("The guide's core", size, @budgets.guide_core)

    topics =
      for({slug, _title, _text} <- PipelineGuide.topics(), slug != "plugins", do: slug) ++
        ["plugins" | Enum.map(PluginRegistry.shipped(), & &1.__plugin__().id)]

    size = answer.(:get_pipeline_guide, %{topic: "recipes"})
    assert size <= @budgets.recipes_topic, over("The recipes topic", size, @budgets.recipes_topic)

    topics = topics ++ Enum.map(RecipeIndex.entries(), &"recipe:#{&1.slug}")

    for topic <- topics do
      size = answer.(:get_pipeline_guide, %{topic: topic})

      assert size <= @budgets.guide_topic,
             over("The guide topic #{topic}", size, @budgets.guide_topic)
    end

    for %{id: id} <- Catalogue.plugins() do
      size = answer.(:describe_pipelines, %{plugin: id})

      assert size <= @budgets.plugin_entry,
             over("The catalogue entry of #{id}", size, @budgets.plugin_entry)
    end
  end
end
