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

  The budgets are a ratchet (`Assistant.ContextBudget`): today's size and
  a little room. When a change makes something smaller, lower its budget
  in the same change so the saving stays. Raise one only on purpose,
  saying why in the commit.
  """

  # async: false — serves the endpoint on a real port and sets the MCP url
  # in the application env, as `ApiBackendTest` does.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.ContextBudget
  alias AlterneraProxy.Assistant.Conversation
  alias AlterneraProxy.Assistant.Conversations
  alias AlterneraProxy.Assistant.ConversationServer
  alias AlterneraProxy.Assistant.MigrationGuides
  alias AlterneraProxy.Assistant.PageContext
  alias AlterneraProxy.Assistant.TenantConfig
  alias AlterneraProxy.Assistant.Turn.ToolProfile
  alias AlterneraProxy.FakeModelApi
  alias AlterneraProxy.Mcp.ContextReport
  alias AlterneraProxy.Mcp.PipelineGuide
  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.Pipelines.Catalogue
  alias AlterneraProxy.Pipelines.RecipeIndex
  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxy.SystemSettings
  alias AlterneraProxyWeb.Plugs.McpNormalizeInput

  # Bytes of JSON, as sent (`Assistant.ContextBudget`, which the tenant
  # page's Context view shows too).
  @budgets ContextBudget.all()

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
    # The name the system prompt budget is measured with.
    admin = create_user(%{is_super_admin: true, name: ContextBudget.reference_name()})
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

  test "the tenant page's context report measures what the first request carries", ctx do
    set_level(ctx.tenant, :masked)
    request = first_request(ctx, %{tools: "compact"})
    [%{"role" => "system", "content" => system} | _] = request["messages"]

    report =
      ContextReport.build(ctx.tenant.id, ctx.admin,
        data_access: :masked,
        user_name: "Ada",
        available: &McpNormalizeInput.available_tools/1
      )

    [prompt, line, tools] = report.every_request
    assert report.notes == nil
    assert prompt.text <> "\n\n" <> line.text == system
    assert prompt.bytes + line.bytes == byte_size(system)
    assert prompt.bytes <= prompt.budget
    assert prompt.budget == @budgets.system_prompt
    assert tools.bytes == byte_size(Jason.encode!(request["tools"]))

    # A viewer with a longer name is not the prompt's growth: the budget
    # the Context view shows grows by the name's extra bytes.
    long = "Ada Lovelace-Byron, Countess of Lovelace"

    [long_prompt | _] =
      ContextReport.build(ctx.tenant.id, ctx.admin, data_access: :masked, user_name: long).every_request

    assert long_prompt.bytes - prompt.bytes == byte_size(long) - byte_size("Ada")
    assert long_prompt.budget - prompt.budget == byte_size(long) - byte_size("Ada")
    assert long_prompt.bytes <= long_prompt.budget
    assert report.totals.every_request == byte_size(system) + tools.bytes

    page = PageContext.new(tenant_id: ctx.tenant.id, page: :pipelines)
    on_page = first_request(ctx, %{tools: "compact"}, page)["tools"]
    area = Enum.find(report.areas, &(&1.id == "area:pipelines"))
    assert area.bytes == byte_size(Jason.encode!(on_page))

    full = first_request(ctx)["tools"]
    assert report.full_tools.count == length(full)
    assert report.full_tools.bytes == byte_size(Jason.encode!(full))
  end

  test "a migration guide's row measures its text against the limit its editor holds", ctx do
    report = ContextReport.build(ctx.tenant.id, ctx.admin, data_access: :masked)

    entries =
      Map.new(MigrationGuides.entries(ctx.tenant.id), &{&1.slug, &1})

    assert [_ | _] = report.migration_guides

    for row <- report.migration_guides do
      text = entries[row.slug].text
      assert row.budget == @budgets.migration_guide
      assert row.bytes == byte_size(text)
      assert row.bytes <= row.budget
      # Shown as the model reads it.
      assert String.starts_with?(row.text, String.trim_trailing(text))
    end
  end

  test "notes at their cap end the system prompt, within the budget for that case", ctx do
    set_level(ctx.tenant, :masked)
    max = TenantConfig.notes_max_bytes()
    notes = String.duplicate("Name pipelines after the team that owns them. ", 60)
    notes = binary_part(notes, 0, max) |> String.trim()
    {:ok, _settings} = TenantConfig.put(ctx.tenant.id, %{notes: notes}, ctx.admin)

    # The full profile, as the base budget is measured: the compact one
    # adds its line about find_tools.
    request = first_request(ctx)
    [%{"role" => "system", "content" => system} | _] = request["messages"]

    assert system =~ "Notes from the tenant's administrators:\n" <> notes

    assert byte_size(system) <= @budgets.system_prompt_with_notes,
           over(
             "The system prompt with notes",
             byte_size(system),
             @budgets.system_prompt_with_notes
           )

    report =
      ContextReport.build(ctx.tenant.id, ctx.admin,
        data_access: :masked,
        user_name: "Ada",
        notes: notes
      )

    [prompt, line, _tools] = report.every_request
    assert prompt.bytes + report.notes.bytes == byte_size(system)
    compact = first_request(ctx, %{tools: "compact"})["messages"] |> hd() |> Map.fetch!("content")
    assert prompt.bytes + report.notes.bytes + line.bytes == byte_size(compact)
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
      [page: :pipelines, tab: "schemas"],
      [page: :pipelines, tab: "apis"],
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
        ["plugins" | Enum.map(StepKinds.shipped(), &StepKinds.meta(&1).id)]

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
