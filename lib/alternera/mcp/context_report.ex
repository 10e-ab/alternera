defmodule Alternera.Mcp.ContextReport do
  @moduledoc """
  What the assistant makes a model read in a tenant, part by part, with the
  bytes of each as a model API backend sends it: the tenant page's Context
  view.

  Two kinds of part:

    * **every request** carries the system prompt (with the tenant's notes
      at its end) and the compact profile's tool list
      (`Assistant.Turn.ToolProfile`), and a page's area adds its tools to
      that list;
    * **when read**: the pipeline guide's core, each of its topics, the
      recipes topic, the migration guides and the conventions line of
      `get_pipeline_text`'s note reach the model only when it calls for
      them. The specs a pipeline serves (`Assistant.SpecContext`) are the
      last row there: they come as `specs` in `get_pipeline_text`'s answer
      and, once per conversation, before the first message from the
      pipeline's page. The row is the largest such block among the
      tenant's pipelines that serve a spec (the first 25 by the order
      of the specs' names), named in its label; there is no row while no
      pipeline serves a spec the viewer may read. It has no switch.

  A migration guide (`migration_guides`) is a row per guide in the
  tenant (`Assistant.MigrationGuides.entries/1`): its text measured
  against the `migration_guide` budget, the limit an edit is held to (the
  answer `get_pipeline_guide` serves around it fits the guide topic's
  budget by construction), shown as served, with its `source` (`:shipped`,
  `:plugin`, `:tenant`), `platform`, `description` and `slug`; a shipped
  or plugin guide is editable and switchable as a part
  (`migrate:<slug>`), and a tenant's carries its row's `guide_id` and its
  own `enabled?`.

  Every part is measured as the tenant reads it: with the tenant's own
  text where one exists (`Assistant.ContextOverrides`). A part a tenant
  may edit (the system prompt, the guide's core and each topic, each
  tool's description) carries its `part` key, the `shipped` text the
  tenant's is compared against and its `status` (`:shipped`, `:modified`,
  or `:stale` when the shipped text changed since the edit); the others
  carry nil. The tools are listed one by one (`tools`), each the bytes of
  its whole definition against the one-tool budget.

  A plugin's topic is measured with the tenant's note on the plugin
  (`Assistant.PluginNote`), which shares its budget, and carries the
  `plugin` id, the `note` (nil for none) and the `note_room`, the bytes
  the topic leaves for a note (`Mcp.PipelineGuide.note_room/2`); the other
  parts carry nil.

  A part the tenant may turn off (`Assistant.ContextSwitch`: each tool,
  each page area, each guide topic but the core, the conventions line)
  carries its `item` and `enabled?`; the others carry nil and true. The
  tool list and the totals count only the tools that are on; a part that
  is off is still measured as it reads when on, so turning it back on
  shows what it adds.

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

  alias Alternera.Assistant.ContextBudget
  alias Alternera.Assistant.ContextOverrides
  alias Alternera.Assistant.ContextSwitch
  alias Alternera.Assistant.ConversationKey
  alias Alternera.Assistant.MigrationGuides
  alias Alternera.Assistant.PageContext
  alias Alternera.Assistant.SpecContext
  alias Alternera.Assistant.ToolScope
  alias Alternera.Assistant.Turn.Api
  alias Alternera.Assistant.Turn.ToolProfile
  alias Alternera.Mcp.PipelineGuide
  alias Alternera.Pipelines.Conventions
  alias Alternera.Pipelines.RecipeIndex
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Specs.Library

  @typedoc """
  A part: `text` is what the model reads in the tenant (the system prompt
  filled in for the viewing user), `shipped` the shipped text (the
  prompt's template) and `edited` the tenant's own text as stored, nil
  without an override.
  """
  @type part :: %{
          id: String.t(),
          label: String.t(),
          bytes: non_neg_integer(),
          budget: pos_integer() | nil,
          text: String.t(),
          part: String.t() | nil,
          shipped: String.t() | nil,
          edited: String.t() | nil,
          status: ContextOverrides.status() | nil,
          item: String.t() | nil,
          enabled?: boolean(),
          plugin: String.t() | nil,
          note: String.t() | nil,
          note_room: non_neg_integer() | nil
        }

  @type t :: %{
          every_request: [part()],
          tools: [part()],
          areas: [part()],
          guide: [part()],
          recipes: %{
            topic: part(),
            shipped: non_neg_integer(),
            plugin: non_neg_integer(),
            tenant: non_neg_integer()
          },
          migration_guides: [part()],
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
    specs: "Specs",
    reverse_sites: "Reverse sites",
    certificates: "Certificates",
    authorization: "Authorization",
    variables: "Variables",
    members: "Members",
    tenant_settings: "Tenant settings"
  ]

  # How many pipelines the specs row measures at most.
  @spec_pipelines 25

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
    # its own, so the two compare like with like. The prompt is the
    # tenant's where it edited one, filled in for the viewing user; the
    # shipped side of the comparison is the template, as the tenant edits
    # it (`PageContext.api_system_prompt_template/0`).
    system = ContextOverrides.system_prompt(tenant_id, prompt_opts)
    compact_line = ToolProfile.prompt(system, "compact") |> String.replace_prefix(system, "")
    notes = PageContext.notes_block(opts[:notes])

    shipped_tools = shipped_tools(tenant_id, actor, level, Keyword.get(opts, :available, & &1))
    # The tools the tenant turned off leave the list the model reads (the
    # MCP endpoint's allowlist); the Tools table still lists them.
    off = ContextOverrides.disabled_names(tenant_id, "tool:")
    tools = with_overrides(tenant_id, Enum.reject(shipped_tools, &MapSet.member?(off, &1.name)))
    {core, _callable} = ToolProfile.offer(tools, "compact")
    core_json = encode(core)

    prompt_part =
      part("system_prompt", "System prompt", byte_size(system), nil, system)
      |> Map.put(:budget, ContextBudget.system_prompt_for(prompt_opts[:user_name]))
      |> editable(
        tenant_id,
        ContextOverrides.system_prompt_part(),
        PageContext.api_system_prompt_template()
      )

    every_request = [
      prompt_part,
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

    guide = guide_parts(tenant_id) ++ spec_parts(tenant_id, actor)
    recipes = recipe_report(tenant_id)
    every_bytes = Enum.sum(Enum.map(every_request, & &1.bytes)) + byte_size(notes)

    %{
      every_request: every_request,
      tools: tool_parts(tenant_id, shipped_tools, with_overrides(tenant_id, shipped_tools)),
      notes: notes_part,
      areas: area_parts(tools, core, tenant_id),
      guide: guide,
      recipes: recipes,
      migration_guides: migration_guide_parts(tenant_id),
      totals: %{
        every_request: every_bytes,
        first_change: every_bytes + hd(guide).bytes + largest_recipe(tenant_id)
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
  name, each description as the tenant edited it.
  """
  @spec tools(String.t(), term(), atom(), ([atom()] -> [atom()])) :: [map()]
  def tools(tenant_id, actor, level, available \\ & &1),
    do: with_overrides(tenant_id, shipped_tools(tenant_id, actor, level, available))

  defp with_overrides(tenant_id, tools) do
    Enum.map(tools, fn tool ->
      %{
        tool
        | description: ContextOverrides.tool_description(tenant_id, tool.name, tool.description)
      }
    end)
  end

  defp shipped_tools(tenant_id, actor, level, available) do
    allowed =
      [:alternera]
      |> all_tool_names()
      |> available.()
      |> ToolScope.narrow(%{conversation_id: "report"}, level)
      |> List.delete(:assistant_permission)

    [
      otp_app: :alternera,
      tools: allowed,
      actor: as_key(actor, tenant_id),
      tenant: tenant_id
    ]
    |> Keyword.put(:context, %{otp_app: :alternera})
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
  # nothing. The stand-in carries the user's enabled memberships, read once
  # here, so that every tool's policies answer from them
  # (`Checks.ActorRoles.memberships/1`) instead of reading the membership
  # row twice per tool.
  defp as_key(user, tenant_id) do
    case ConversationKey.role_and_memberships(user, tenant_id) do
      {:ok, role, memberships} ->
        key = %{role: role, tenant_id: tenant_id, user_id: user.id, conversation_id: "report"}

        user
        |> Ash.Resource.put_metadata(:api_key, key)
        |> Ash.Resource.put_metadata(:memberships, memberships)

      # Logged by `ConversationKey.role_and_memberships/2` when the read failed.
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

  # One part per tool the key may use: the bytes of its whole definition
  # (what a request carries) against the one-tool budget, its text the
  # description, which is what a tenant edits.
  defp tool_parts(tenant_id, shipped_tools, tools) do
    shipped = Map.new(shipped_tools, &{&1.name, &1.description})

    for tool <- tools do
      part(
        "tool:#{tool.name}",
        tool.name,
        byte_size(encode([tool])),
        :largest_tool,
        tool.description
      )
      |> editable(
        tenant_id,
        ContextOverrides.tool_part(tool.name),
        Map.fetch!(shipped, tool.name)
      )
      |> switchable(tenant_id, switch_item("tool:#{tool.name}"))
    end
  end

  # An area the tenant turned off is measured as it would be when on.
  defp area_parts(tools, core, tenant_id) do
    core_names = MapSet.new(core, & &1.name)

    for {area, label} <- @areas do
      {offered, _callable} = ToolProfile.offer(tools, "compact", area)
      added = Enum.reject(offered, &(&1.name in core_names))
      json = encode(offered)
      names = Enum.map_join(added, ", ", & &1.name)

      "area:#{area}"
      |> part(label, byte_size(json), :compact_page, names)
      |> switchable(tenant_id, "area:#{area}")
    end
  end

  defp guide_parts(tenant_id) do
    topics =
      for({slug, _title, _text} <- PipelineGuide.topics(), slug != "plugins", do: slug) ++
        ["plugins" | Enum.map(StepKinds.shipped(), &StepKinds.meta(&1).id)] ++
        ["large-bodies"]

    core = guide_part(nil, "Guide core (get_pipeline_guide)", :guide_core, tenant_id)

    conventions =
      case Conventions.hint(tenant_id, Conventions.kinds()) do
        nil ->
          []

        line ->
          [
            "conventions"
            |> part("Conventions (get_pipeline_text's note)", byte_size(line), nil, line)
            |> switchable(tenant_id, "conventions")
          ]
      end

    plugin_ids = MapSet.new(StepKinds.shipped(), &StepKinds.meta(&1).id)
    shipped = PipelineGuide.shipped_topics(topics)

    [
      core
      | Enum.map(topics, fn topic ->
          topic
          |> topic_part("Topic #{topic}", Map.fetch!(shipped, topic), tenant_id)
          |> noted(tenant_id, topic, MapSet.member?(plugin_ids, topic))
        end)
    ] ++
      conventions
  end

  # The specs block of the pipeline that is handed the most
  # (`SpecContext.for_pipeline/3`), read as the viewer. `Specs.Library`
  # logs a read that fails; the report then has no row.
  defp spec_parts(tenant_id, actor) do
    with {:ok, specs} <- Library.list(tenant_id, actor),
         [_ | _] = blocks <- spec_blocks(tenant_id, actor, specs) do
      {name, block} = Enum.max_by(blocks, fn {_name, block} -> byte_size(block.full) end)

      [
        part(
          "specs",
          "Specs a pipeline serves (get_pipeline_text's specs; largest: #{name})",
          byte_size(block.full),
          nil,
          block.full
        )
      ]
    else
      _none -> []
    end
  end

  defp spec_blocks(tenant_id, actor, specs) do
    for %{id: id, name: name, exists?: true} <-
          specs
          |> Enum.flat_map(& &1.pipelines)
          |> Enum.uniq_by(& &1.id)
          |> Enum.take(@spec_pipelines),
        block = SpecContext.for_pipeline(tenant_id, actor, id),
        do: {name, block}
  end

  # The recipes topic, read whole, and how many recipes each source holds;
  # the recipes themselves are the Recipes page's.
  defp recipe_report(tenant_id) do
    entries = RecipeIndex.entries(tenant_id)

    %{
      topic: guide_part("recipes", "Topic recipes", :recipes_topic, tenant_id),
      shipped: Enum.count(entries, &(&1.source == :shipped)),
      plugin: Enum.count(entries, &(&1.source == :plugin)),
      tenant: Enum.count(entries, &(&1.source == :tenant))
    }
  end

  # The answer as `get_pipeline_guide` returns it in the tenant, measured
  # as JSON as the tool result carries it (`context_budget_test` measures
  # the same); the shipped answer beside it where the tenant may edit it.
  # A topic the tenant turned off is measured as it would read when on:
  # its text, the tenant's where it edited one. The shipped text (what an
  # edit is compared against) is the guide's without the tenant, so the
  # core's whole index, whatever is off. A plugin's topic is measured with
  # the tenant's note on it, which shares its budget.
  defp guide_part(topic, label, budget, tenant_id) do
    key = PipelineGuide.part(topic, nil)
    {:ok, shipped} = PipelineGuide.guide(topic, nil, nil)

    text =
      case PipelineGuide.guide(topic, nil, tenant_id) do
        {:ok, text} ->
          text

        {:error, _off} ->
          ContextOverrides.text(tenant_id, key, shipped) <>
            PipelineGuide.note_block(tenant_id, key)
      end

    "guide:#{topic || "core"}"
    |> part(label, byte_size(Jason.encode!(text)), budget, text)
    |> editable(tenant_id, key, shipped)
    |> switchable(tenant_id, if(topic, do: key))
  end

  # A topic of the guide but the core and the recipes, from its shipped
  # text (`PipelineGuide.shipped_topics/1`, one format for every topic):
  # `get_pipeline_guide` answers it in the tenant as the tenant's text for
  # its part (its edit, or the shipped text) followed by the tenant's note
  # on a plugin (`PipelineGuide.guide/3`), and a topic turned off is
  # measured as it would read when on, which is the same text.
  defp topic_part(topic, label, shipped, tenant_id) when is_binary(shipped) do
    key = PipelineGuide.part(topic, nil)

    text =
      ContextOverrides.text(tenant_id, key, shipped) <> PipelineGuide.note_block(tenant_id, key)

    "guide:#{topic}"
    |> part(label, byte_size(Jason.encode!(text)), :guide_topic, text)
    |> editable(tenant_id, key, shipped)
    |> switchable(tenant_id, key)
  end

  # A plugin's topic carries the tenant's note on it and the room the
  # topic leaves for one (`PipelineGuide.note_room/2`).
  defp noted(row, _tenant_id, _topic, false), do: row

  defp noted(row, tenant_id, plugin_id, true) do
    %{
      row
      | plugin: plugin_id,
        note: ContextOverrides.plugin_note(tenant_id, plugin_id),
        note_room: PipelineGuide.note_room(tenant_id, plugin_id)
    }
  end

  # A row per migration guide: its text against the limit its editor
  # holds it to (`migration_guide`), shown as served; a shipped or plugin
  # guide may be edited and turned off as a part, a tenant's own on its row.
  defp migration_guide_parts(tenant_id) do
    for entry <- MigrationGuides.entries(tenant_id) do
      served = MigrationGuides.serve(entry)
      key = MigrationGuides.part(entry)

      row =
        "migrate:#{entry.slug}"
        |> part(entry.title, byte_size(entry.text), :migration_guide, served)
        |> Map.merge(%{
          source: entry.source,
          plugin: entry.plugin,
          platform: entry.platform,
          description: entry.description,
          slug: entry.slug,
          guide_id: entry.id
        })

      if key,
        do: row |> editable(tenant_id, key, entry.shipped) |> switchable(tenant_id, key),
        else: %{row | enabled?: entry.enabled?}
    end
  end

  defp largest_recipe(tenant_id) do
    tenant_id
    |> RecipeIndex.entries()
    |> Enum.map(&byte_size(Jason.encode!(RecipeIndex.text(&1))))
    |> Enum.max(fn -> 0 end)
  end

  defp part(id, label, bytes, budget, text) when is_integer(bytes) do
    %{
      id: id,
      label: label,
      bytes: bytes,
      budget: budget(budget),
      text: text,
      part: nil,
      shipped: nil,
      edited: nil,
      status: nil,
      item: nil,
      enabled?: true,
      plugin: nil,
      note: nil,
      note_room: nil
    }
  end

  # A part the tenant may turn off carries its `item` and whether it is on.
  # A tool that is always on (`ContextSwitch.Item`) has no switch.
  defp switch_item(item), do: if(ContextSwitch.Item.valid?(item), do: item)

  defp switchable(row, _tenant_id, nil), do: row

  defp switchable(row, tenant_id, item),
    do: %{row | item: item, enabled?: ContextOverrides.enabled?(tenant_id, item)}

  defp editable(row, tenant_id, key, shipped) do
    override = ContextOverrides.get(tenant_id, key)

    %{
      row
      | part: key,
        shipped: shipped,
        edited: override && override.text,
        status: ContextOverrides.status(tenant_id, key, shipped)
    }
  end

  defp budget(nil), do: nil
  defp budget(:compact_tools), do: ContextBudget.get(:compact).tools
  defp budget(:compact_page), do: ContextBudget.get(:compact_page).tools
  defp budget(name), do: ContextBudget.get(name)
end
