defmodule AlterneraProxy.Mcp.ContextReport do
  @moduledoc """
  What the assistant makes a model read in a tenant, part by part, with the
  bytes of each as a model API backend sends it: the tenant page's Context
  view (`docs/ASSISTANT_CONTEXT_PLAN.md`, step 3).

  Two kinds of part:

    * **every request** carries the system prompt (with the tenant's notes
      at its end) and the compact profile's tool list
      (`Assistant.Turn.ToolProfile`), and a page's area adds its tools to
      that list;
    * **when read**: the pipeline guide's core, each of its topics, each
      recipe and the conventions line of `get_pipeline_text`'s note reach
      the model only when it calls for them.

  The tool definitions come from `AshAi.exposed_tools/1` over the
  application's domains for the user and tenant, as the MCP endpoint's
  `tools/list` builds them, narrowed as a conversation key is
  (`Assistant.ToolScope.narrow/3`) and flattened and offered as
  `Assistant.Turn.Api` does, so no request is made to measure them.
  `context_budget_test` holds the report to what the first request of a
  conversation carries.

  A token is estimated as four bytes, as `Assistant.ContextBudget` does;
  each part shows its budget there beside it, where it has one.
  """

  alias AlterneraProxy.Assistant.ContextBudget
  alias AlterneraProxy.Assistant.ConversationKey
  alias AlterneraProxy.Assistant.PageContext
  alias AlterneraProxy.Assistant.ToolScope
  alias AlterneraProxy.Assistant.Turn.Api
  alias AlterneraProxy.Assistant.Turn.ToolProfile
  alias AlterneraProxy.Mcp.PipelineGuide
  alias AlterneraProxy.Pipelines.Conventions
  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.RecipeIndex

  @type part :: %{
          id: String.t(),
          label: String.t(),
          bytes: non_neg_integer(),
          budget: pos_integer() | nil,
          text: String.t()
        }

  @type t :: %{
          every_request: [part()],
          areas: [part()],
          guide: [part()],
          recipes: [part()],
          notes: part() | nil,
          totals: %{every_request: non_neg_integer(), first_change: non_neg_integer()},
          full_tools: %{bytes: non_neg_integer(), count: non_neg_integer()}
        }

  # The area each row names, in the order the tenant page's tabs and
  # pages come.
  @areas [
    traffic: "Monitor and search",
    tests: "Tests",
    pipelines: "Pipelines",
    review: "A review item",
    reverse_sites: "Reverse sites",
    certificates: "Certificates",
    authorization: "Authorization",
    variables: "Variables",
    members: "Members",
    tenant_settings: "Tenant settings"
  ]

  @doc """
  The report for `tenant_id` as `actor` would get it. `opts`:

    * `:data_access`: the tenant's assistant data-access level;
    * `:notes`: the tenant's notes;
    * `:user_name`: the name the system prompt's first line names;
    * `:available`: a function that drops the tools the installation has
      turned off (the MCP endpoint's feature gates), identity by default.
  """
  @spec build(String.t(), term(), keyword()) :: t()
  def build(tenant_id, actor, opts \\ []) do
    level = opts[:data_access] || :config_only

    prompt_opts = [
      user_name: opts[:user_name] || "a user",
      data_access: level,
      working_dir: nil
    ]

    # The budget holds the guidance the full profile sends; the compact
    # profile's line about find_tools (`ToolProfile.prompt/2`) is a row of
    # its own, so the two compare like with like.
    system = PageContext.api_system_prompt(prompt_opts)
    compact_line = ToolProfile.prompt(system, "compact") |> String.replace_prefix(system, "")
    notes = PageContext.notes_block(opts[:notes])

    tools = tools(tenant_id, actor, level, Keyword.get(opts, :available, & &1))
    {core, _callable} = ToolProfile.offer(tools, "compact")
    core_json = encode(core)

    every_request = [
      part("system_prompt", "System prompt", byte_size(system), :system_prompt, system),
      part(
        "compact_line",
        "The tool list's note in the system prompt",
        byte_size(compact_line),
        nil,
        String.trim_leading(compact_line)
      ),
      # Measured as sent, shown indented: one line of 20 KB reads as nothing.
      part(
        "compact_tools",
        "Tool list (#{length(core)} tools)",
        byte_size(core_json),
        :compact_tools,
        encode(core, pretty: true)
      )
    ]

    notes_part =
      if notes != "",
        do: part("notes", "Notes", byte_size(notes), nil, String.trim_leading(notes))

    guide = guide_parts(tenant_id)
    recipes = recipe_parts(tenant_id)
    every_bytes = Enum.sum(Enum.map(every_request, & &1.bytes)) + byte_size(notes)

    %{
      every_request: every_request,
      notes: notes_part,
      areas: area_parts(tools, core),
      guide: guide,
      recipes: recipes,
      totals: %{
        every_request: every_bytes,
        first_change: every_bytes + hd(guide).bytes + largest(recipes)
      },
      full_tools: %{bytes: byte_size(encode(tools)), count: length(tools)}
    }
  end

  @doc "About how many tokens `bytes` of this text make: four bytes a token."
  @spec tokens(non_neg_integer()) :: non_neg_integer()
  def tokens(bytes), do: div(bytes + 3, 4)

  @doc """
  The tools a conversation key of `actor` lists in `tenant_id` at `level`,
  flattened as a model API turn offers them (`Assistant.Turn.Api`), by
  name.
  """
  @spec tools(String.t(), term(), atom(), ([atom()] -> [atom()])) :: [map()]
  def tools(tenant_id, actor, level, available \\ & &1) do
    allowed =
      [:alternera_proxy]
      |> all_tool_names()
      |> available.()
      |> ToolScope.narrow(%{conversation_id: "report"}, level)
      |> List.delete(:assistant_permission)

    [
      otp_app: :alternera_proxy,
      tools: allowed,
      actor: as_key(actor, tenant_id),
      tenant: tenant_id
    ]
    |> Keyword.put(:context, %{otp_app: :alternera_proxy})
    |> AshAi.exposed_tools()
    |> Enum.map(fn tool ->
      %{
        name: to_string(tool.name),
        description: AshAi.Tools.description(tool),
        input_schema: AshAi.Tools.parameter_schema(tool, strict: false)
      }
    end)
    |> Enum.sort_by(& &1.name)
    |> Api.flatten_tools()
    |> elem(0)
  end

  # The policies judge an MCP call by the key it came with
  # (`Checks.ApiKeyRole`): a stand-in for the conversation key the user
  # would get here, with its role. A user who could not get one is offered
  # nothing.
  defp as_key(user, tenant_id) do
    case ConversationKey.role(user, tenant_id) do
      {:ok, role} ->
        key = %{role: role, tenant_id: tenant_id, user_id: user.id, conversation_id: "report"}
        Ash.Resource.put_metadata(user, :api_key, key)

      {:error, _reason} ->
        nil
    end
  end

  @doc "`tools` as JSON, as the OpenAI-compatible backend sends them."
  @spec encode([map()], keyword()) :: String.t()
  def encode(tools, opts \\ []) do
    tools
    |> Enum.map(fn tool ->
      %{
        "type" => "function",
        "function" => %{
          "name" => tool.name,
          "description" => tool.description,
          "parameters" => tool.input_schema
        }
      }
    end)
    |> Jason.encode!(opts)
  end

  defp all_tool_names(otp_apps) do
    for app <- otp_apps,
        domain <- Application.get_env(app, :ash_domains, []),
        tool <- domain_tools(domain),
        uniq: true,
        do: tool.name
  end

  defp domain_tools(domain) do
    if Spark.Dsl.is?(domain, Ash.Domain), do: AshAi.Info.tools(domain), else: []
  end

  defp area_parts(tools, core) do
    core_names = MapSet.new(core, & &1.name)

    for {area, label} <- @areas do
      {offered, _callable} = ToolProfile.offer(tools, "compact", area)
      added = Enum.reject(offered, &(&1.name in core_names))
      json = encode(offered)
      names = Enum.map_join(added, ", ", & &1.name)

      part("area:#{area}", label, byte_size(json), :compact_page, names)
    end
  end

  defp guide_parts(tenant_id) do
    topics =
      for({slug, _title, _text} <- PipelineGuide.topics(), slug != "plugins", do: slug) ++
        ["plugins" | Enum.map(PluginRegistry.shipped(), & &1.__plugin__().id)]

    core = guide_part(nil, "Guide core (get_pipeline_guide)", :guide_core)

    conventions =
      case Conventions.hint(tenant_id, Conventions.kinds()) do
        nil ->
          []

        line ->
          [
            part(
              "conventions",
              "Conventions (get_pipeline_text's note)",
              byte_size(line),
              nil,
              line
            )
          ]
      end

    [core | Enum.map(topics, &guide_part(&1, "Topic #{&1}", :guide_topic))] ++ conventions
  end

  # The shipped recipes, then the tenant's own (slug `tenant/<slug>`).
  defp recipe_parts(tenant_id) do
    recipes = guide_part("recipes", "Topic recipes", :recipes_topic, tenant_id)

    entries =
      for entry <- RecipeIndex.entries(tenant_id) do
        label =
          if entry.topic == "tenant", do: "#{entry.title} (this tenant's)", else: entry.title

        guide_part("recipe:#{entry.slug}", label, :guide_topic, tenant_id)
      end

    [recipes | entries]
  end

  # The answer as `get_pipeline_guide` returns it, measured as JSON as the
  # tool result carries it (`context_budget_test` measures the same).
  defp guide_part(topic, label, budget, tenant_id \\ nil) do
    {:ok, text} = PipelineGuide.guide(topic, nil, tenant_id)
    part("guide:#{topic || "core"}", label, byte_size(Jason.encode!(text)), budget, text)
  end

  defp largest(parts), do: parts |> Enum.map(& &1.bytes) |> Enum.max(fn -> 0 end)

  defp part(id, label, bytes, budget, text) when is_integer(bytes) do
    %{id: id, label: label, bytes: bytes, budget: budget(budget), text: text}
  end

  defp budget(nil), do: nil
  defp budget(:compact_tools), do: ContextBudget.get(:compact).tools
  defp budget(:compact_page), do: ContextBudget.get(:compact_page).tools
  defp budget(name), do: ContextBudget.get(name)
end
