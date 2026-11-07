defmodule AlterneraProxy.Assistant.Turn.ToolProfile do
  @moduledoc """
  Which of the proxy's tools an API backend offers a model in every
  request (`Assistant.Turn.Api`).

  The full profile offers every tool the key may use: some 150 definitions,
  40,000 tokens and more, which a local model reads before the user's first
  word. The compact profile (the backend config's `tools: "compact"`)
  offers the tools most tasks need (`core/0`) and two of its own:

    * `find_tools` searches every tool by name and description and returns
      the best matches with their input schemas;
    * `call_tool` calls any of them by name.

  A tool found this way arrives as a tool result at the end of the
  history, so the tool list at the front of every request stays the same
  from the first request to the last, and a server's prompt cache keeps
  serving it. A `call_tool` call is turned into a call of the tool it names
  (`unwrap/1`) before anything else reads it: the card, the sidebar, the
  telemetry and the MCP call see the real tool, and the history keeps the
  call as the model made it.

  The page the user sends from adds the tools of its area to the core
  (`area/1`, `area_tools/1`): the traffic tools on the monitor and search,
  a pipeline's tests and releases on the pipelines page, a tab's own tools
  on the tenant's page. They stand after the core, so a server that caches
  the prompt by prefix still reuses the core when the area changes, and the
  whole list stays the same while the user stays in one area.
  """

  alias AlterneraProxy.Assistant.PageContext

  @find "find_tools"
  @call "call_tool"

  # Reading and changing pipelines, mocks (tests) and variables, and the
  # user guide: what the assistant eval's tasks need. Everything else is a
  # find_tools away. A pipeline is read and written as text here:
  # get_pipeline, create_pipeline, update_pipeline and validate_pipeline
  # (14 KB of definitions, the JSON way to do the same) are left to
  # find_tools. The draft tools are too: the system prompt joins a draft
  # only when the user asks for one.
  #
  # The user guide (search_user_docs, get_user_doc) is a find_tools away
  # too: a model building a pipeline read it at some 11 KB a page where the
  # pipeline guide's recipes say the same in a few hundred bytes.
  @core ~w(
    get_pipeline_guide describe_pipelines
    list_pipelines
    get_pipeline_text check_pipeline_text save_pipeline_text
    preview_pipeline
    list_tests get_test get_test_guide create_test update_test
    list_variables create_variable update_variable
  )

  # Each area's tools beyond the core: what a user on that screen most
  # likely asks about. Six or so each, so a page adds a few KB at most.
  @areas %{
    traffic: ~w(
      search_http_proxy_logs get_http_exchange_body get_http_traffic_timeline
      describe_search_fields create_test_from_exchange
    ),
    tests: ~w(list_test_executions create_test_from_exchange delete_test match_test_pipelines),
    pipelines: ~w(
      list_pipeline_tests get_pipeline_test create_pipeline_test run_pipeline_tests
      list_pipeline_executions list_pipeline_releases
    ),
    review: ~w(list_review_items get_review_item join_review_session propose_review_verdict),
    reverse_sites:
      ~w(list_reverse_sites get_reverse_site create_reverse_site update_reverse_site),
    certificates: ~w(
      list_tenant_certificates get_tenant_certificate list_upstream_ca_certs
      list_upstream_client_certs list_proxy_client_certs
    ),
    authorization: ~w(
      list_proxy_users create_proxy_user update_proxy_user list_trusted_issuers
      list_usage_plans list_auth_profiles
    ),
    variables: ~w(get_variable delete_variable list_stores),
    members: ~w(list_tenant_members add_tenant_member update_member_role),
    tenant_settings: ~w(get_tenant_settings list_settings_versions)
  }

  # The tenant page's tabs and the area each belongs to.
  @tenant_tabs %{
    "reverse_sites" => :reverse_sites,
    "certificates" => :certificates,
    "client_certificates" => :certificates,
    "ssl_verification" => :certificates,
    "authorization" => :authorization,
    "variables" => :variables,
    "members" => :members,
    "settings" => :tenant_settings,
    "proxy" => :tenant_settings,
    "storage" => :tenant_settings,
    "api" => :tenant_settings,
    "notifications" => :tenant_settings,
    "history" => :tenant_settings
  }

  @max_matches 6
  @schemas 3

  @doc "The tools the compact profile offers besides `find_tools` and `call_tool`."
  @spec core() :: [String.t()]
  def core, do: @core

  @doc """
  `{offered, callable}` for `profile`: the tools a request carries, and
  the names a call may use. `tools` are the flattened MCP tools.
  """
  @spec offer([map()], String.t() | nil, atom() | nil) :: {[map()], MapSet.t(String.t())}
  def offer(tools, profile, area \\ nil)

  def offer(tools, "compact", area) do
    core = Enum.filter(tools, &(&1.name in @core))
    extra = area_tools(area)
    # In the area's own order, after the core: the core is the fixed prefix.
    by_name = Map.new(tools, &{&1.name, &1})
    page = for name <- extra, name not in @core, tool = by_name[name], do: tool
    names = MapSet.new(tools, & &1.name)
    {core ++ page ++ [find_tool(), call_tool()], MapSet.union(names, MapSet.new([@find, @call]))}
  end

  def offer(tools, _profile, _area), do: {tools, MapSet.new(tools, & &1.name)}

  @doc """
  The area of the page the user sends from, whose tools the compact
  profile adds to the core, or nil: the monitor and search (`:traffic`),
  the tests page, the pipelines page (`:review` with a review item open),
  and the tenant page by tab.
  """
  @spec area(PageContext.t() | nil) :: atom() | nil
  def area(%PageContext{page: page}) when page in [:monitor, :search], do: :traffic
  def area(%PageContext{page: :tests}), do: :tests
  def area(%PageContext{page: :pipelines, review_item: item}) when is_binary(item), do: :review
  def area(%PageContext{page: :pipelines}), do: :pipelines
  def area(%PageContext{page: :tenant_admin, tab: tab}), do: Map.get(@tenant_tabs, to_string(tab))
  def area(_context), do: nil

  @doc "The tools `area` adds to the compact core, in order; none for nil."
  @spec area_tools(atom() | nil) :: [String.t()]
  def area_tools(area), do: Map.get(@areas, area, [])

  @doc """
  The system prompt for `profile`: under the compact one, with a line that
  says the tools offered are not all there are. Without it a model told it
  may read traffic, but offered no traffic tool, answered that it cannot.
  The line is the same in every request, so the prompt prefix stays fixed.
  """
  @spec prompt(String.t() | nil, String.t() | nil) :: String.t() | nil
  def prompt(system_prompt, "compact") do
    note =
      "Your tool list holds the tools most tasks need, not all of them. For anything else " <>
        "(recorded traffic, certificates, reverse-proxy sites, settings, users, stores, " <>
        "releases), call find_tools with a few words of what you need, then call_tool."

    if system_prompt in [nil, ""], do: note, else: system_prompt <> "\n\n" <> note
  end

  def prompt(system_prompt, _profile), do: system_prompt

  @doc """
  A call `profile` answers itself, with this error text, instead of
  running it; nil for one it runs. Under the compact profile,
  `describe_pipelines` without `plugin` or `vocabulary`: the whole
  catalogue is some 87 KB, more than a local model's context keeps, and a
  model that asked for it learned nothing it could use. The error names the
  smaller ways to the same answers.

  And `save_pipeline_text` of a new pipeline (no `pipeline_id`) without
  `tests`: a local model checked its tests until they passed, then saved
  the text alone, and the pipeline landed without the test that proved
  it (every failure of the exchange tasks in the assistant eval). A
  stored pipeline keeps its stored tests, so its save is let through.
  """
  @spec refusal(String.t() | nil, map()) :: String.t() | nil
  def refusal("compact", %{name: "describe_pipelines", input: input}) do
    input = arguments(input)

    if blank?(input["plugin"]) and input["vocabulary"] != true do
      "describe_pipelines without plugin returns every plugin, too much to read here. " <>
        "For a whole pipeline with a passing test, call get_pipeline_guide with topic " <>
        "recipes; for one plugin's settings, call describe_pipelines with plugin (its id, " <>
        "such as set, rewrite, transform or respond), or get_pipeline_guide with topic plugins " <>
        "for the list of ids."
    end
  end

  def refusal("compact", %{name: "save_pipeline_text", input: input}) do
    input = arguments(input)

    if blank?(input["pipeline_id"]) and blank?(input["tests"]) do
      "Nothing was saved: a new pipeline is saved with the tests that prove it. Call " <>
        "save_pipeline_text again with the same text and, as tests, the tests that passed in " <>
        "check_pipeline_text. Only if the user asked for a pipeline without a test, tell them " <>
        "and save it with create_pipeline (find_tools gives its schema)."
    end
  end

  def refusal(_profile, _use), do: nil

  # The arguments as the model gave them: the turn wraps an Ash action's
  # arguments in `"input"` before it runs the tool (`Api.wrap_input/2`).
  defp arguments(%{"input" => inner} = input) when is_map(inner) and map_size(input) == 1,
    do: inner

  defp arguments(input) when is_map(input), do: input
  defp arguments(_input), do: %{}

  defp blank?(value), do: not is_binary(value) or String.trim(value) == ""

  @doc "Whether `name` is `find_tools`, which runs here and reads nothing."
  @spec find?(String.t()) :: boolean()
  def find?(name), do: name == @find

  @doc """
  A `call_tool` use as a use of the tool it names, marked `via_call: true`;
  any other use as it is. Arguments that are not an object leave the input
  nil, which is answered as a call that did not parse.

  A use without a name whose arguments are exactly one of this profile's
  own two shapes is read as that tool: `{"query"}` as `find_tools`,
  `{"name", "arguments"}` (or `{"name", "parameters"}`, the general
  function-call shape) as `call_tool`. A local server's tool-call parser
  can drop the name of a call (Ollama did, in the assistant eval, for
  several calls in a row), and the arguments still say which was meant.
  Any other nameless use stays nameless and is answered as such.
  """
  @spec unwrap(map()) :: map()
  def unwrap(%{name: "", input: %{"query" => query} = input} = use)
      when map_size(input) == 1 and is_binary(query),
      do: %{use | name: @find}

  def unwrap(%{name: "", input: %{"name" => name} = input} = use) when is_binary(name) do
    case Map.delete(input, "name") do
      arguments when arguments == %{} ->
        unwrap(%{use | name: @call})

      %{"arguments" => _} = arguments when map_size(arguments) == 1 ->
        unwrap(%{use | name: @call})

      %{"parameters" => parameters} = arguments when map_size(arguments) == 1 ->
        unwrap(%{use | name: @call, input: %{"name" => name, "arguments" => parameters}})

      _other ->
        use
    end
  end

  def unwrap(%{name: @call, input: %{} = input} = use) do
    name = input["name"]
    arguments = Map.get(input, "arguments", %{})

    %{
      use
      | name: if(is_binary(name), do: name, else: ""),
        input: if(is_map(arguments), do: arguments)
    }
    |> Map.put(:via_call, true)
  end

  def unwrap(use), do: use

  @doc """
  `find_tools`' answer: the tools whose name and description best match
  `query`, the first #{@schemas} with their input schemas. Without a query,
  every tool's name and purpose.
  """
  @spec find([map()], String.t() | nil) :: String.t()
  def find(tools, query) do
    words = words(query)

    if words == [] do
      "Every tool, by name and purpose. Call find_tools with words from a name " <>
        "for its input schema.\n" <> Enum.map_join(tools, "\n", &line/1)
    else
      tools
      |> Enum.map(&{score(&1, words), &1})
      |> Enum.filter(fn {score, _tool} -> score > 0 end)
      |> Enum.sort_by(fn {score, tool} -> {-score, tool.name} end)
      |> Enum.take(@max_matches)
      |> Enum.map(&elem(&1, 1))
      |> answer(query)
    end
  end

  @doc "The input schema of `name` among `tools`, for an error a call made through `call_tool` got."
  @spec schema_hint([map()], String.t()) :: String.t() | nil
  def schema_hint(tools, name) do
    case Enum.find(tools, &(&1.name == name)) do
      nil -> nil
      tool -> "Its input schema: " <> Jason.encode!(tool.input_schema)
    end
  end

  defp answer([], query),
    do: "No tool matches #{inspect(query)}. Try other words, or no query for every tool."

  defp answer(found, _query) do
    {detailed, named} = Enum.split(found, @schemas)

    Enum.map_join(detailed, "\n\n", fn tool ->
      line(tool) <> "\n  input: " <> Jason.encode!(tool.input_schema)
    end) <>
      if(named == [],
        do: "",
        else: "\n\nAlso: " <> Enum.map_join(named, "\n", &line/1)
      ) <>
      "\n\nCall one with call_tool: {\"name\": \"<tool>\", \"arguments\": {...}}."
  end

  defp line(tool), do: "- #{tool.name}: #{purpose(tool.description)}"

  defp purpose(description) do
    description
    |> String.split(~r/(?<=\.)\s|\n\n/, parts: 2)
    |> hd()
    |> String.replace(~r/\s+/, " ")
    |> String.slice(0, 200)
  end

  defp words(nil), do: []

  defp words(query) do
    query
    |> String.downcase()
    |> String.split(~r/[^a-z0-9]+/, trim: true)
    |> Enum.reject(&(String.length(&1) < 3))
    |> Enum.map(&String.replace_suffix(&1, "s", ""))
  end

  # A word in the name counts three times what one in the description does.
  defp score(tool, words) do
    name = String.downcase(tool.name)
    description = String.downcase(tool.description)

    Enum.reduce(words, 0, fn word, score ->
      score + if(String.contains?(name, word), do: 3, else: 0) +
        if(String.contains?(description, word), do: 1, else: 0)
    end)
  end

  defp find_tool do
    %{
      name: @find,
      description:
        "Finds a tool you were not given: searches every tool of the proxy by name and " <>
          "purpose and returns the best matches with their input schemas. Use it before " <>
          "call_tool, with a few words of what you need (\"certificate errors\", " <>
          "\"pipeline test run\").",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "query" => %{"type" => "string", "description" => "Words of what the tool does"}
        }
      }
    }
  end

  defp call_tool do
    %{
      name: @call,
      description:
        "Calls a tool find_tools found, by its name, with its arguments as its input " <>
          "schema shows them.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string", "description" => "The tool's name"},
          "arguments" => %{"type" => "object", "description" => "The tool's arguments"}
        },
        "required" => ["name"]
      }
    }
  end
end
