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
  """

  @find "find_tools"
  @call "call_tool"

  # Reading and changing pipelines, mocks (tests) and variables, and the
  # user guide: what the assistant eval's tasks need. Everything else is a
  # find_tools away. A pipeline is read and written as text here:
  # get_pipeline, create_pipeline, update_pipeline and validate_pipeline
  # (14 KB of definitions, the JSON way to do the same) are left to
  # find_tools. list_editing_sessions is here because the system prompt
  # asks for it before every save.
  @core ~w(
    search_user_docs get_user_doc
    get_pipeline_guide describe_pipelines
    list_pipelines
    get_pipeline_text check_pipeline_text save_pipeline_text
    preview_pipeline list_editing_sessions
    list_tests get_test get_test_guide create_test update_test
    list_variables create_variable update_variable
  )

  @max_matches 6
  @schemas 3

  @doc "The tools the compact profile offers besides `find_tools` and `call_tool`."
  @spec core() :: [String.t()]
  def core, do: @core

  @doc """
  `{offered, callable}` for `profile`: the tools a request carries, and
  the names a call may use. `tools` are the flattened MCP tools.
  """
  @spec offer([map()], String.t() | nil) :: {[map()], MapSet.t(String.t())}
  def offer(tools, "compact") do
    core = Enum.filter(tools, &(&1.name in @core))
    names = MapSet.new(tools, & &1.name)
    {core ++ [find_tool(), call_tool()], MapSet.union(names, MapSet.new([@find, @call]))}
  end

  def offer(tools, _profile), do: {tools, MapSet.new(tools, & &1.name)}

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
